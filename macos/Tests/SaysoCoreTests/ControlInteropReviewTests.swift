import Foundation
import Testing
@testable import SaysoCore

@MainActor
@Suite("Control interop socket and review")
struct ControlInteropReviewTests {
    @Test(arguments: [false, true])
    func socketRequestRequiresExactLocalApproval(approve: Bool) async throws {
        let snapshot = DesktopSnapshot(processIdentifier: 12, applicationName: "Fixture", windowTitle: "Fixture", focusedRole: "AXWindow", focusedValue: "", isProtected: false, elements: [.init(id: "button", role: "AXButton", title: "Button")])
        var run: ControlRunEngine?
        var executions = 0
        let adapter = ControlInteropAdapter(isAllowed: { true }, authorizationContext: { "Fixture" }, requestAuthorization: { _, respond in respond(true) }, capture: { snapshot }, act: { element, _, captured, _ in
            let step = ControlPlanStep(action: .press(elementID: element.id, expectedFingerprint: captured.fingerprint), confidence: 1, reason: "Press Button", candidateTitle: element.title, requiresConfirmation: false)
            run = try ControlRunEngine(cycle: .init(goal: "Local selected control"), mode: .drive, requiresLocalReview: true, plan: { _ in (.execute(step, finishes: true), []) }, capture: { (snapshot, nil) }, execute: { step, approved, checkDispatch in
                try checkDispatch()
                #expect(approved)
                executions += 1
                return ControlAuditEntry(step: step, effect: .observed, result: "Fixture completed")
            })
        }, runTask: { _, _ in })
        let path = "/tmp/sayso-interop-\(UUID().uuidString.prefix(8))/control.sock"
        let server = SaysoModuleSocketServer(path: path) { data in await adapter.handle(data) }
        try server.start()
        let client = ControlInteropClient(socketPath: path)
        func locallyApproved(_ request: Data) async throws -> [String: Any] {
            let pendingData = try await Task.detached { try client.send(request) }.value
            let pending = try #require(JSONSerialization.jsonObject(with: pendingData) as? [String: Any])
            let token = try #require(pending["approval"] as? String)
            var object = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
            object["approval"] = token
            let approvedRequest = try JSONSerialization.data(withJSONObject: object)
            let response = try await Task.detached { try client.send(approvedRequest) }.value
            return try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
        }
        let observed = try await locallyApproved(Data(#"{"v":1,"op":"observe"}"#.utf8))
        let id = try #require(observed["snapshot"] as? String)
        let elements = try #require(observed["elements"] as? [[String: Any]])
        let elementID = try #require(elements.first?["id"] as? String)
        #expect(elementID != "button")
        let request = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "act", "snapshot": id, "element": elementID, "action": "press"])
        let response = try await locallyApproved(request)
        #expect(response["status"] as? String == "accepted")
        let engine = try #require(run)
        guard case let .review(step) = await engine.run() else { Issue.record("Expected local review"); return }
        #expect(executions == 0)
        if approve {
            #expect(await engine.run(approving: UUID()) == .unchanged)
            #expect(executions == 0)
            guard case .finished(.completed, _) = await engine.run(approving: step.id) else { Issue.record("Expected completion after exact approval"); return }
            #expect(executions == 1)
        } else {
            guard case .finished(.cancelled, _) = await engine.cancel() else { Issue.record("Expected denial cancellation"); return }
            #expect(executions == 0)
        }
        withExtendedLifetime(server) {}
    }
    @Test func hardDenialPrecedesExternalReview() async throws {
        let snapshot = DesktopSnapshot(processIdentifier: 12, applicationName: "Fixture", windowTitle: "Fixture", focusedRole: "AXTextField", focusedValue: "", isProtected: false)
        let step = ControlPlanStep(action: .type(text: "sudo", expectedFingerprint: snapshot.fingerprint), confidence: 1, reason: "Fixture text")
        var executions = 0
        let engine = try ControlRunEngine(cycle: .init(goal: "Fixture request"), mode: .drive, requiresLocalReview: true,
            plan: { _ in (.execute(step, finishes: true), []) }, capture: { (snapshot, nil) }, execute: { _, _, _ in
                executions += 1
                throw SaysoError.invalidAction("Unexpected execution")
            })
        guard case .finished(.failed, _) = await engine.run() else { Issue.record("Expected safety denial"); return }
        #expect(executions == 0)
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide, .background, .drive])
    func instantCommandsKeepModeAndTakeoverSafety(mode: ControlExecutionMode) async throws {
        let snapshot = DesktopSnapshot(processIdentifier: 12, applicationName: "Fixture", windowTitle: "Fixture", focusedRole: "AXWindow", focusedValue: "", isProtected: false)
        var executions = 0
        let engine = try ControlRunEngine(cycle: .init(goal: "scroll down"), mode: mode, requiresLocalReview: true,
            plan: { _ in Issue.record("Instant command reached planner"); return (.done, []) },
            capture: { (snapshot, nil) }, execute: { step, approved, checkDispatch in
                try checkDispatch()
                #expect(approved)
                executions += 1
                return .init(step: step, effect: .observed, result: "Fixture action")
            })
        let result = await engine.run()
        if mode == .dryRun || mode == .guide {
            guard case .finished(.completed, _) = result else { Issue.record("Expected preview"); return }
            #expect(executions == 0)
            return
        }
        guard case let .review(first) = result else { Issue.record("Expected review"); return }
        #expect(engine.pauseForUserTakeover())
        #expect(await engine.run(approving: first.id) == .paused)
        #expect(engine.resumeAfterUserTakeover())
        guard case let .review(fresh) = await engine.run() else { Issue.record("Expected fresh review"); return }
        #expect(fresh.id != first.id)
        #expect(await engine.run(approving: first.id) == .unchanged)
        #expect(executions == 0)
        guard case .finished(.completed, _) = await engine.run(approving: fresh.id) else { Issue.record("Expected completion"); return }
        #expect(executions == 1)
    }

}
