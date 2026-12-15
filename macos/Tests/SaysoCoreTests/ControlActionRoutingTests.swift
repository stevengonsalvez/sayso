import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import SaysoCore

@MainActor
@Suite
struct ControlActionRoutingTests {
    @Test func dragUsesTwoDistinctVisibleIDsAndRequiresReview() async throws {
        let desktop = Fixture()
        let run = try desktop.engine(goal: "drag Sample A to Sample B")
        guard case let .review(step) = await run.run() else {
            Issue.record("Expected a drag review")
            return
        }
        let action = DesktopAction.drag(
            sourceElementID: "fixture-a", destinationElementID: "fixture-b",
            expectedFingerprint: desktop.snapshot.fingerprint
        )
        #expect(step.action == action)
        #expect(ControlPolicy.requiresConfirmation(step))
        #expect(ControlPolicy.requiresConfirmation(.init(action: action, confidence: 1, reason: "Fixture")))
        #expect(desktop.dispatched.isEmpty)
        #expect(await run.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.dispatched == [action])
        #expect(desktop.plannerCalls == 0)
    }

    @Test(arguments: ["drag Sample A to Sample A", "drag Sample A to Missing", "drag Sample A to Sample B to Sample C"])
    func dragRejectsInvalidEndpoints(command: String) {
        #expect(throws: SaysoError.self) {
            try ControlPlanner.plan(command: command, snapshot: Fixture().snapshot)
        }
    }

    @Test func dragRejectsAmbiguousEndpoint() {
        let desktop = Fixture(extra: [.init(id: "duplicate", role: "AXRow", title: "Sample A", supportsPointerClick: true)])
        #expect(throws: SaysoError.self) {
            try ControlPlanner.plan(command: "drag Sample A to Sample B", snapshot: desktop.snapshot)
        }
    }

    @Test func targetedRouteOnlyAllowsHIDWhenExplicitlyEligible() throws {
        #expect(try ControlActionEvents.destination(pid: 42, window: 7, allowsHID: true) == .process(42, window: 7))
        #expect(try ControlActionEvents.destination(pid: 42, window: nil, allowsHID: true) == .hid)
        #expect(throws: SaysoError.staleTarget) {
            try ControlActionEvents.destination(pid: 42, window: nil, allowsHID: false)
        }
    }

    @Test func AXFallbackRequiresDefiniteUnsupportedBeforeFirstAction() throws {
        #expect(try ControlActionEvents.performAXSteps(2) { .actionUnsupported } == .unsupported)
        #expect(try ControlActionEvents.performAXSteps(2) { .cannotComplete } == .uncertain)
        var steps = 0
        #expect(try ControlActionEvents.performAXSteps(3) {
            steps += 1
            return steps == 1 ? .success : .actionUnsupported
        } == .uncertain)
        #expect(steps == 2)
    }

    @Test func gestureReleasesAtSourceWhenRevalidationFailsAfterDown() async throws {
        let point = CGPoint(x: 10, y: 10)
        let down = try ControlActionEvents.mouse(.leftMouseDown, at: point)
        let release = try ControlActionEvents.mouse(.leftMouseUp, at: point)
        var posted: [(CGEventType, CGPoint)] = []
        do {
            try await ControlActionEvents.gesture(
                down: down, release: release, to: .process(42, window: 7),
                post: { event, _ in posted.append((event.type, event.location)) }
            ) {
                await Task.yield()
                throw CancellationError()
            }
            Issue.record("Expected cancellation after mouse-down")
        } catch is CancellationError {
            #expect(posted.map(\.0) == [.leftMouseDown, .leftMouseUp])
            #expect(posted.map(\.1) == [point, point])
        }
    }

    @Test(arguments: [ControlEffect.unknown, .notObserved])
    func uncertainDispatchStopsBeforeAnyPlannerRetry(effect: ControlEffect) async throws {
        let desktop = Fixture(effect: effect)
        let run = try desktop.engine(goal: "Scroll the fixture")
        #expect(await run.run() == .finished(.failed, message: "Action sent. Effect unconfirmed."))
        #expect(desktop.dispatched.count == 1)
        #expect(desktop.plannerCalls == 1)
    }

    @MainActor
    private final class Fixture {
        let snapshot: DesktopSnapshot
        let effect: ControlEffect
        var dispatched: [DesktopAction] = []
        var plannerCalls = 0

        init(extra: [DesktopElement] = [], effect: ControlEffect = .observed) {
            self.effect = effect
            snapshot = .init(
                processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture",
                focusedRole: "", focusedValue: "", isProtected: false,
                elements: [
                    .init(id: "fixture-a", role: "AXRow", title: "Sample A", supportsPointerClick: true),
                    .init(id: "fixture-b", role: "AXRow", title: "Sample B", supportsPointerClick: true)
                ] + extra
            )
        }

        func engine(goal: String) throws -> ControlRunEngine {
            try .init(
                cycle: .init(goal: goal), mode: .drive,
                plan: { _ in
                    self.plannerCalls += 1
                    let step = try ControlPlanner.plan(command: "scroll down", snapshot: self.snapshot)
                    return (.execute(step, finishes: false), [])
                },
                capture: { (self.snapshot, "test.fixture") },
                execute: { step, _ in
                    self.dispatched.append(step.action)
                    return .init(step: step, beforeFingerprint: self.snapshot.fingerprint,
                                 afterFingerprint: nil, effect: self.effect, executionMethod: .pidEvent, result: "Fixture")
                }
            )
        }
    }
}
