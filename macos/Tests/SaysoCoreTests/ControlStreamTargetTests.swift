import Foundation
import Testing
@testable import SaysoCore

@MainActor
struct ControlStreamTargetTests {
    @Test(arguments: [#"{"done":true}"#, #"{"command":"click Continue","confidence":0.95}"#],
          [true, false])
    func activationDiscardsPreviousAppsBufferedOutput(oldLine: String, changesPID: Bool) async throws {
        let desktop = Desktop()
        desktop.onExecute = { [unowned desktop] step in
            if case .activateApplication = step.action {
                if changesPID { desktop.pid = 502 }
                desktop.bundleIdentifier = "ai.sayso.fixture.b"
            }
        }
        var requests: [DesktopSnapshot] = []
        let run = try desktop.engine { request in
            requests.append(request.snapshot)
            if requests.count == 1 {
                return Self.lines(#"{"command":"open Fixture B","confidence":0.95}"#, oldLine)
            }
            return Self.lines(Self.scrollUp, Self.done)
        }
        guard case let .review(activation) = await run.run() else {
            Issue.record("Opening the fixture should require review.")
            return
        }
        #expect(await run.run(approving: activation.id) == .finished(.completed, message: "Control completed"))
        #expect(requests.count == 2)
        #expect(requests.last == desktop.snapshot)
        #expect(desktop.actions.count == 2)
        #expect(desktop.actions.last == .scroll(lines: 6, expectedFingerprint: desktop.snapshot.fingerprint))
    }

    @Test func terminalLineArrivingAfterRetargetStartsFreshProvider() async throws {
        let desktop = Desktop()
        let pending = AsyncThrowingStream<String, Error>.makeStream()
        let opened = AsyncStream<Bool>.makeStream()
        let watchdog = Task {
            try await Task.sleep(for: .seconds(2))
            opened.continuation.yield(false)
            pending.continuation.finish()
        }
        defer {
            watchdog.cancel()
            opened.continuation.finish()
            pending.continuation.finish()
        }
        var requests: [Int32] = []
        let run = try desktop.engine { request in
            requests.append(request.snapshot.processIdentifier)
            if requests.count == 1 {
                opened.continuation.yield(true)
                return pending.stream
            }
            return Self.lines(Self.scrollUp, Self.done)
        }
        let task = Task {
            await run.run() == .finished(.completed, message: "Control completed")
        }
        defer { task.cancel() }
        for await started in opened.stream {
            #expect(started)
            break
        }
        desktop.pid = 502
        desktop.bundleIdentifier = "ai.sayso.fixture.b"
        pending.continuation.yield(Self.done)
        pending.continuation.finish()
        #expect(await task.value)
        #expect(requests == [501, 502])
        #expect(desktop.actions == [.scroll(lines: 6, expectedFingerprint: desktop.snapshot.fingerprint)])
    }

    @Test(arguments: [true, false])
    func sameAppChangeDiscardsBufferedAutoAction(changesWindow: Bool) async throws {
        let desktop = Desktop()
        let old = desktop.snapshot
        desktop.onExecute = { [unowned desktop] _ in
            if changesWindow { desktop.windowTitle = "New Window" }
            else { desktop.focusedRole = "AXTextField" }
        }
        var requests: [ControlRunEngine.PlanRequest] = []
        let run = try desktop.engine { request in
            requests.append(request)
            return requests.count == 1 ? Self.lines(Self.scrollDown, Self.scrollDown, Self.done) : Self.lines(Self.scrollUp, Self.done)
        }
        #expect(await run.run() == .finished(.completed, message: "Control completed"))
        #expect(requests.map(\.snapshot) == [old, desktop.snapshot])
        #expect(requests.last?.recentActions.count == 1)
        #expect(desktop.actions == [
            .scroll(lines: -6, expectedFingerprint: old.fingerprint),
            .scroll(lines: 6, expectedFingerprint: desktop.snapshot.fingerprint)
        ])
    }

    @Test func secondRetargetFailsWithReadableStaleTarget() async throws {
        let desktop = Desktop()
        var requests: [Int32] = []
        let run = try desktop.engine { request in
            requests.append(request.snapshot.processIdentifier)
            desktop.pid += 1
            return Self.lines(Self.scrollUp, Self.done)
        }
        #expect(await run.run() == .finished(.failed, message: "Target changed. Sayso did not act."))
        #expect(requests == [501, 502])
        #expect(desktop.actions.isEmpty)
    }

    private static let scrollDown = #"{"command":"scroll down","confidence":0.95}"#
    private static let scrollUp = #"{"command":"scroll up","confidence":0.95}"#
    private static let done = #"{"done":true}"#

    private static func lines(_ values: String...) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for value in values { continuation.yield(value) }
            continuation.finish()
        }
    }

    @MainActor
    private final class Desktop {
        var pid: Int32 = 501
        var bundleIdentifier = "ai.sayso.fixture.a"
        var windowTitle = "Same Title"
        var focusedRole = "AXWindow"
        var onExecute: ((ControlPlanStep) -> Void)?
        var actions: [DesktopAction] = []

        var snapshot: DesktopSnapshot {
            .init(
                processIdentifier: pid, applicationName: "Same Fixture Name", windowTitle: windowTitle,
                focusedRole: focusedRole, focusedValue: "", isProtected: false,
                elements: [.init(id: "continue", role: "AXButton", title: "Continue")]
            )
        }

        func engine(streamPlan: @escaping ControlRunEngine.StreamPlanner) throws -> ControlRunEngine {
            try ControlRunEngine(
                cycle: .init(goal: "Use the fixture"),
                installedApplications: [.init(
                    name: "Fixture B", bundleIdentifier: "ai.sayso.fixture.b",
                    applicationURL: URL(fileURLWithPath: "/Fixture/Fixture B.app")
                )],
                plan: { _ in
                    Issue.record("External run fell back to typed Jev.")
                    return (.blocked, [])
                },
                streamPlan: streamPlan,
                capture: { (self.snapshot, self.bundleIdentifier) },
                execute: { step, _ in
                    self.actions.append(step.action)
                    self.onExecute?(step)
                    return .init(
                        action: step.action, beforeFingerprint: self.snapshot.fingerprint,
                        afterFingerprint: self.snapshot.fingerprint, effect: .observed,
                        planningSource: step.planningSource, result: "Fixture action"
                    )
                }
            )
        }
    }
}
