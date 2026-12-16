import Foundation
import Testing
@testable import SaysoCore

private final class InteropPolicyBundleToken: NSObject {}

@MainActor
@Suite("Control MCP policy path")
struct ControlInteropStdioPolicyTests {
    private nonisolated static func invoke(socket: String, request: Data) throws -> Data {
        var location = Bundle(for: InteropPolicyBundleToken.self).bundleURL.standardizedFileURL.deletingLastPathComponent()
        var executable: URL?
        for _ in 0..<6 {
            let candidate = location.appendingPathComponent("sayso-mcp")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { executable = candidate; break }
            location.deleteLastPathComponent()
        }
        guard let executable else { throw SaysoError.unavailable("MCP fixture executable") }
        let process = Process()
        process.executableURL = executable
        var environment = ProcessInfo.processInfo.environment
        environment["SAYSO_MCP_TEST_SOCKET"] = socket
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 10)
        watchdog.setEventHandler { if process.isRunning { process.terminate() } }
        watchdog.resume()
        defer { watchdog.cancel() }
        input.fileHandleForWriting.write(request + Data([10]))
        try input.fileHandleForWriting.close()
        let response = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SaysoError.unavailable("MCP fixture process") }
        return response
    }

    @Test func stdioSocketRequiresLocalConsentAndExactReview() async throws {
        var allowed = false
        var consent = false
        var context = "Fixture A"
        var protected = false
        var executions = 0
        var engine: ControlRunEngine?
        func snapshot() -> DesktopSnapshot {
            DesktopSnapshot(processIdentifier: 12, applicationName: "Fixture", windowTitle: "Fixture", focusedRole: "AXWindow", focusedValue: "", isProtected: protected, elements: [.init(id: "button", role: "AXButton", title: "Button")])
        }
        let adapter = ControlInteropAdapter(isAllowed: { allowed }, authorizationContext: { context }, requestAuthorization: { _, respond in respond(consent) }, capture: { snapshot() }, act: { element, _, captured, _ in
            let step = ControlPlanStep(action: .press(elementID: element.id, expectedFingerprint: captured.fingerprint), confidence: 1, reason: "Press Button", candidateTitle: element.title, requiresConfirmation: true)
            engine = try ControlRunEngine(cycle: .init(goal: "Local selected control"), mode: .drive, requiresLocalReview: true, plan: { _ in (.execute(step, finishes: true), []) }, capture: { (snapshot(), nil) }, execute: { step, approved, checkDispatch in
                try checkDispatch()
                #expect(approved)
                executions += 1
                return ControlAuditEntry(step: step, effect: .observed, result: "Fixture completed")
            })
        }, runTask: { _, _ in })
        let path = "/tmp/sayso-interop-\(UUID().uuidString.prefix(8))/control.sock"
        let server = SaysoModuleSocketServer(path: path) { data in await adapter.handle(data) }
        try server.start()
        func call(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
            let request = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]])
            let response = try await Task.detached { try Self.invoke(socket: path, request: request) }.value
            let outer = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
            let result = try #require(outer["result"] as? [String: Any])
            return try #require(result["structuredContent"] as? [String: Any])
        }
        #expect(try await call("observe", [:])["error"] as? String == "unavailable")
        allowed = true
        let denied = try await call("observe", [:])
        let deniedToken = try #require(denied["approval"] as? String)
        #expect(try await call("observe", ["approval": deniedToken])["error"] as? String == "denied")
        consent = true
        let changed = try await call("observe", [:])
        let changedToken = try #require(changed["approval"] as? String)
        context = "Fixture B"
        #expect(try await call("observe", ["approval": changedToken])["error"] as? String == "stale_target")
        let pending = try await call("observe", [:])
        let token = try #require(pending["approval"] as? String)
        let observed = try await call("observe", ["approval": token])
        let snapshotID = try #require(observed["snapshot"] as? String)
        let elements = try #require(observed["elements"] as? [[String: Any]])
        let elementID = try #require(elements.first?["id"] as? String)
        let action: [String: Any] = ["snapshot": snapshotID, "element": elementID, "action": "press"]
        let actionPending = try await call("act", action)
        let actionToken = try #require(actionPending["approval"] as? String)
        protected = true
        var retry = action; retry["approval"] = actionToken
        #expect(try await call("act", retry)["error"] as? String == "stale_target")
        #expect(executions == 0)
        protected = false
        let newPending = try await call("observe", [:])
        let newToken = try #require(newPending["approval"] as? String)
        let newObserved = try await call("observe", ["approval": newToken])
        let newSnapshot = try #require(newObserved["snapshot"] as? String)
        let newElements = try #require(newObserved["elements"] as? [[String: Any]])
        let newElement = try #require(newElements.first?["id"] as? String)
        let freshAction: [String: Any] = ["snapshot": newSnapshot, "element": newElement, "action": "press"]
        let freshPending = try await call("act", freshAction)
        let freshToken = try #require(freshPending["approval"] as? String)
        var freshRetry = freshAction; freshRetry["approval"] = freshToken
        #expect(try await call("act", freshRetry)["status"] as? String == "accepted")
        let run = try #require(engine)
        guard case let .review(step) = await run.run() else { Issue.record("Expected in-app review"); return }
        #expect(await run.run(approving: UUID()) == .unchanged)
        #expect(executions == 0)
        guard case .finished(.completed, _) = await run.run(approving: step.id) else { Issue.record("Expected exact approval"); return }
        #expect(executions == 1)
        withExtendedLifetime(server) {}
    }
}
