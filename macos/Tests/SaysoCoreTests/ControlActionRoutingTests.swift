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
        #expect(step.reason.contains("interruption may select the source"))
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

    @Test(arguments: [false, true])
    func pacedDragRevalidatesEachMoveAndRelease(abort: Bool) async throws {
        let source = CGPoint(x: 10, y: 10)
        let midpoint = CGPoint(x: 15, y: 10)
        let destination = CGPoint(x: 20, y: 10)
        let down = try ControlActionEvents.mouse(.leftMouseDown, at: source)
        let release = try ControlActionEvents.mouse(.leftMouseUp, at: source)
        let lift = try ControlActionEvents.mouse(.leftMouseDragged, at: midpoint)
        let drop = try ControlActionEvents.mouse(.leftMouseDragged, at: destination)
        var trace: [String] = []
        var releasePoint: CGPoint?
        var checks = 0
        do {
            try await ControlActionEvents.gesture(
                down: down, release: release, to: .process(42, window: 7),
                post: { event, _ in
                    if event.type == .leftMouseDown {
                        trace.append("down")
                    } else {
                        trace.append("up")
                        releasePoint = event.location
                    }
                }
            ) {
                try await ControlActionEvents.sendDragSteps(
                    [lift, drop], pause: { trace.append("pause") },
                    revalidate: {
                        trace.append("verify")
                        checks += 1
                        if abort && checks == 2 { throw SaysoError.staleTarget }
                    },
                    send: { event in trace.append(event.location == midpoint ? "lift" : "drop") }
                )
                release.location = destination
            }
            #expect(!abort)
        } catch SaysoError.staleTarget {
            #expect(abort)
        }
        if abort {
            #expect(trace == ["down", "pause", "verify", "lift", "pause", "verify", "up"])
            #expect(releasePoint == source)
        } else {
            #expect(trace == ["down", "pause", "verify", "lift", "pause", "verify", "drop", "pause", "verify", "up"])
            #expect(releasePoint == destination)
        }
    }

    @Test func textTargetAXLocatorMustBelongToPinnedProcess() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let fixture = AXUIElementCreateApplication(pid)
        #expect(ControlActionEvents.ownsAXElement(fixture, pid: pid))
        #expect(!ControlActionEvents.ownsAXElement(fixture, pid: pid &+ 1))
    }

    @Test(arguments: [ControlEffect.unknown, .notObserved])
    func unobservedDragStopsWithoutOfferingAnotherReview(effect: ControlEffect) async throws {
        let desktop = Fixture(effect: effect)
        let run = try desktop.engine(goal: "drag Sample A to Sample B")
        guard case let .review(step) = await run.run() else {
            Issue.record("Expected a drag review")
            return
        }
        let outcome = ControlRunEngine.Outcome.finished(.failed, message: "Drag sent. Effect unconfirmed.")
        #expect(await run.run(approving: step.id) == outcome)
        #expect(await run.run(approving: step.id) == outcome)
        #expect(desktop.dispatched == [step.action])
        #expect(desktop.plannerCalls == 0)
    }

    @Test(arguments: [ControlExecutionMethod.accessibilityUnconfirmed, .pidEventUnconfirmed])
    func uncertainDispatchStopsBeforeAnyPlannerRetry(method: ControlExecutionMethod) async throws {
        let desktop = Fixture(effect: .unknown, method: method)
        let run = try desktop.engine(goal: "Scroll the fixture")
        #expect(await run.run() == .finished(.failed, message: "Action delivery unconfirmed."))
        #expect(desktop.dispatched.count == 1)
        #expect(desktop.plannerCalls == 1)
    }

    @Test func acceptedPressAndKeyContinueWhenEffectsAreUnobservable() async throws {
        let desktop = Fixture(effect: .unknown)
        let fingerprint = desktop.snapshot.fingerprint
        let press = ControlPlanStep(action: .press(elementID: "fixture-a", expectedFingerprint: fingerprint),
                                    confidence: 0.9, reason: "Press Apply", candidateTitle: "Apply")
        let key = ControlPlanStep(action: .key(.down, expectedFingerprint: fingerprint),
                                  confidence: 0.9, reason: "Move caret")
        desktop.plans = [.execute(press, finishes: false), .execute(key, finishes: false), .done]
        let run = try desktop.engine(goal: "Apply and move the caret")

        #expect(await run.run() == .review(key))
        #expect(desktop.dispatched == [press.action])
        #expect(await run.run(approving: key.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.dispatched == [press.action, key.action])
        #expect(desktop.plannerCalls == 3)
    }

    @Test func naturalLanguageDragCanReachThePlanner() async throws {
        let desktop = Fixture()
        desktop.plans = [.done]
        let run = try desktop.engine(goal: "drag Sample A to Sample B then close the window")
        #expect(await run.run() == .finished(.completed, message: "Control completed"))
        #expect(desktop.plannerCalls == 1)
        #expect(desktop.dispatched.isEmpty)
    }

    @Test func driveTextFallbackFocusesOnlyWhenTheRequestedFieldCanBeVerified() throws {
        var focusedField = "unrelated"
        var verified = false
        func focus(mayChange: Bool, destination: String) throws {
            try ControlActionEvents.ensureTextFocus(
                mayChange: mayChange, isFocused: { focusedField == "target" },
                requestFocus: { focusedField = destination }, verifyChange: { verified = true }
            )
        }
        #expect(throws: SaysoError.staleTarget) { try focus(mayChange: false, destination: "target") }
        #expect(focusedField == "unrelated")
        #expect(!verified)
        #expect(throws: SaysoError.staleTarget) { try focus(mayChange: true, destination: "different") }
        try focus(mayChange: true, destination: "target")
        #expect(verified && focusedField == "target")
    }

    @Test func typeIntoMeasuresTheRequestedFieldEvenWithoutFocus() async {
        var fields = ["unfocused target": "original", "focus": "modified"]
        let unchanged = await ControlActionEvents.observeTextField(
            before: "original", read: { fields["unfocused target"] }, pause: {}
        )
        #expect(unchanged == .notObserved)
        let change = await ControlActionEvents.observeTextField(
            before: "original", read: { fields["unfocused target"] },
            pause: { fields["unfocused target"] = "fixture insertion" }
        )
        #expect(change == .observed)
    }

    @Test func dragCanContinueAfterMouseDownMovesFocusWithinTheSameSurface() throws {
        let fixture = Fixture().snapshot
        let before = DesktopSnapshot(
            processIdentifier: fixture.processIdentifier, applicationName: fixture.applicationName,
            windowTitle: fixture.windowTitle, focusedRole: "AXTextField", focusedValue: "Fixture",
            isProtected: false, elements: fixture.elements
        )
        let after = DesktopSnapshot(
            processIdentifier: before.processIdentifier, applicationName: before.applicationName,
            windowTitle: before.windowTitle, focusedRole: "AXTable", focusedValue: "",
            isProtected: false, elements: before.elements
        )
        #expect(after.fingerprint != before.fingerprint)
        try after.verifySameInteractionSurface(as: before)
        let differentSurface = Fixture(extra: [.init(id: "replacement", role: "AXRow", title: "Other row")]).snapshot
        #expect(throws: SaysoError.staleTarget) { try differentSurface.verifySameInteractionSurface(as: before) }
        let protected = DesktopSnapshot(
            processIdentifier: before.processIdentifier, applicationName: before.applicationName,
            windowTitle: before.windowTitle, focusedRole: "AXSecureTextField", focusedValue: "",
            isProtected: true, elements: before.elements
        )
        #expect(throws: SaysoError.protectedTarget) { try protected.verifySameInteractionSurface(as: before) }
    }

    @Test(arguments: ControlExecutionMode.allCases)
    func keyActivationIsExclusiveToDrive(mode: ControlExecutionMode) {
        let key = DesktopAction.key(.down, expectedFingerprint: "fixture")
        #expect(key.activationFingerprint(in: mode) == (mode == .drive ? "fixture" : nil))
    }

    @MainActor
    private final class Fixture {
        let snapshot: DesktopSnapshot
        let effect: ControlEffect
        let method: ControlExecutionMethod?
        var plans: [JevCyclePlan] = []
        var dispatched: [DesktopAction] = []
        var plannerCalls = 0

        init(extra: [DesktopElement] = [], effect: ControlEffect = .observed, method: ControlExecutionMethod? = nil) {
            self.effect = effect
            self.method = method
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
                    if !self.plans.isEmpty { return (self.plans.removeFirst(), []) }
                    let step = try ControlPlanner.plan(command: "scroll down", snapshot: self.snapshot)
                    return (.execute(step, finishes: false), [])
                },
                capture: { (self.snapshot, "test.fixture") },
                execute: { step, _ in
                    self.dispatched.append(step.action)
                    let method: ControlExecutionMethod = switch step.action {
                    case .press: .accessibility
                    default: .pidEvent
                    }
                    return .init(step: step, beforeFingerprint: self.snapshot.fingerprint,
                                 afterFingerprint: nil, effect: self.effect, executionMethod: self.method ?? method, result: "Fixture")
                }
            )
        }
    }
}
