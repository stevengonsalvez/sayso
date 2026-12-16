import Foundation
import SaysoControlDemo
import SaysoCore
import Testing

@Suite @MainActor struct FixtureEngineTests {
    @MainActor final class Fixture {
        var completed = false
        var executions = 0

        var snapshot: DesktopSnapshot {
            DesktopSnapshot(processIdentifier: 42, applicationName: "Fixture", windowTitle: "Control Fixture",
                            focusedRole: "", focusedValue: "", isProtected: false,
                            observations: [completed ? "Result: completed" : "Result: ready"],
                            elements: [DesktopElement(id: "fixture", role: "AXButton", title: "Complete fixture task")])
        }

        func engine() throws -> ControlRunEngine {
            try ControlRunEngine(
                cycle: JevControlRunState(goal: "Complete fixture task"),
                mode: .drive,
                plan: { (try FixtureDemoPlanner.plan(snapshot: $0.snapshot), []) },
                capture: { (self.snapshot, nil) },
                execute: { step, approved, checkDispatch in
                    #expect(approved)
                    try checkDispatch()
                    self.executions += 1
                    self.completed = true
                    return ControlAuditEntry(step: step, effect: .observed, result: "Result: completed")
                }
            )
        }
    }

    @Test func denialDoesNotExecute() async throws {
        let fixture = Fixture()
        let engine = try fixture.engine()
        guard case .review = await engine.run() else { Issue.record("Expected review"); return }
        guard case .finished(.cancelled, _) = await engine.cancel() else { Issue.record("Expected cancellation"); return }
        #expect(fixture.executions == 0)
        #expect(!fixture.completed)
    }

    @Test func cancellationWhilePausedKeepsFixtureReady() async throws {
        let fixture = Fixture()
        let engine = try fixture.engine()
        guard case let .review(step) = await engine.run() else { Issue.record("Expected review"); return }
        #expect(engine.pauseForUserTakeover())
        #expect(await engine.run(approving: step.id) == .paused)
        guard case .finished(.cancelled, _) = await engine.cancel() else { Issue.record("Expected cancellation"); return }
        #expect(!engine.resumeAfterUserTakeover())
        #expect(fixture.executions == 0)
        #expect(fixture.snapshot.observations.contains("Result: ready"))
    }

    @Test func approvalExecutesOnceAndObservesResult() async throws {
        let fixture = Fixture()
        let engine = try fixture.engine()
        guard case let .review(step) = await engine.run() else { Issue.record("Expected review"); return }
        #expect(await engine.run(approving: UUID()) == .unchanged)
        #expect(fixture.executions == 0)
        guard case .finished(.completed, _) = await engine.run(approving: step.id) else {
            Issue.record("Expected completion")
            return
        }
        #expect(fixture.executions == 1)
        #expect(fixture.snapshot.observations.contains("Result: completed"))
    }
}
