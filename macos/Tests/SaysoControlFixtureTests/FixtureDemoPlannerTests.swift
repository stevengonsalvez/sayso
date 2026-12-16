import SaysoCore
import Testing
@testable import SaysoControlDemo

@Suite struct FixtureDemoPlannerTests {
    func snapshot(_ result: String, window: String = "Control Fixture") -> DesktopSnapshot {
        DesktopSnapshot(processIdentifier: 1, applicationName: "Fixture", windowTitle: window,
                        focusedRole: "", focusedValue: "", isProtected: false,
                        observations: [result],
                        elements: [DesktopElement(id: "fixture", role: "AXButton", title: "Complete fixture task")])
    }

    @Test func clickRequiresReview() throws {
        guard case let .execute(step, finishes) = try FixtureDemoPlanner.plan(snapshot: snapshot("Result: ready")) else {
            Issue.record("Expected fixture click")
            return
        }
        #expect(ControlPolicy.requiresConfirmation(step))
        #expect(!finishes)
    }

    @Test func completionRequiresObservedResult() throws {
        #expect(try FixtureDemoPlanner.plan(snapshot: snapshot("Result: completed")) == .done)
        #expect(try FixtureDemoPlanner.plan(snapshot: snapshot("Unknown")) == .blocked)
        #expect(try FixtureDemoPlanner.plan(snapshot: snapshot("Result: ready", window: "Other")) == .blocked)
    }
}
