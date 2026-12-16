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
        #expect(step.reason.contains("Moves the pointer."))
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

    @Test(arguments: [ControlExecutionMode.background, .dryRun, .guide, .drive])
    func unapprovedOrNonDriveDragPostsNothing(mode: ControlExecutionMode) async {
        var posts = 0
        await #expect(throws: SaysoError.self) {
            try await ControlActionEvents.reviewedDrag(
                from: .zero, through: .init(x: 10, y: 10), to: .init(x: 20, y: 20),
                mode: mode, approved: mode != .drive,
                beforeDown: { Issue.record("Disallowed route reached target validation") }, validateHeld: {},
                cursor: { .zero }, post: { _, _ in posts += 1 }, pause: {}
            )
        }
        #expect(posts == 0)
    }

    @Test func AXFallbackRequiresDefiniteUnsupportedBeforeFirstAction() async throws {
        #expect(try await ControlActionEvents.performAXSteps(2, revalidate: { _ in }) { .actionUnsupported } == .unsupported)
        #expect(try await ControlActionEvents.performAXSteps(2, revalidate: { _ in }) { .cannotComplete } == .uncertain)
        var steps = 0
        #expect(try await ControlActionEvents.performAXSteps(3, revalidate: { _ in }, pause: {}) {
            steps += 1
            return steps == 1 ? .success : .actionUnsupported
        } == .uncertain)
        #expect(steps == 2)
    }

    @Test func AXTakeoverDuringPauseStopsBeforeSecondWrite() async throws {
        var interrupted = false
        var writes = 0
        let delivery = try await ControlActionEvents.performAXSteps(3, revalidate: { _ in
            if interrupted { throw ControlRunEngine.DispatchInterrupted() }
        }, pause: { interrupted = true }) {
            writes += 1
            return .success
        }
        #expect(delivery == .uncertain)
        #expect(writes == 1)
    }

    @Test func keyPairTakeoverBeforeFirstSendPreservesInterrupt() async throws {
        let pairs = [try ControlActionEvents.key(0, text: "fixture")]
        var posted = 0
        await #expect(throws: ControlRunEngine.DispatchInterrupted.self) {
            try await ControlActionEvents.performKeyPairs(
                pairs, to: .process(42, window: nil),
                revalidate: { _ in throw ControlRunEngine.DispatchInterrupted() },
                post: { _, _ in posted += 1 }, pause: {}
            )
        }
        #expect(posted == 0)
    }

    @Test(arguments: [false, true])
    func keyPairInterruptionStopsWithOneBalancedPair(cancelled: Bool) async throws {
        let pairs = try ["first", "second"].map { try ControlActionEvents.key(0, text: $0) }
        var interrupted = false
        var posted: [CGEventType] = []
        let route: ControlActionEvents.Destination = .process(42, window: nil)
        let delivery = try await ControlActionEvents.performKeyPairs(
            pairs, to: route, revalidate: { _ in
                if interrupted { throw ControlRunEngine.DispatchInterrupted() }
            }, post: { event, destination in
                #expect(destination == route)
                posted.append(event.type)
            }, pause: {
                if cancelled { throw CancellationError() }
                interrupted = true
            }
        )
        #expect(delivery == .uncertain)
        #expect(posted == [.keyDown, .keyUp])
    }

    @Test func invalidTargetOrLostMonitorBeforeDownPostsNothing() async {
        var posts = 0
        await #expect(throws: SaysoError.staleTarget) {
            try await ControlActionEvents.reviewedDrag(
                from: .zero, through: .init(x: 10, y: 10), to: .init(x: 20, y: 20),
                mode: .drive, approved: true,
                beforeDown: { throw SaysoError.staleTarget }, validateHeld: {},
                cursor: { .zero }, post: { _, _ in posts += 1 }, pause: {}
            )
        }
        #expect(posts == 0)
    }

    @Test(arguments: [false, true])
    func reviewedDragVerifiesEachHeldEventAndReleasesOnce(takeover: Bool) async throws {
        let source = CGPoint(x: 10, y: 10)
        let midpoint = CGPoint(x: 15, y: 10)
        let destination = CGPoint(x: 20, y: 10)
        let userPosition = CGPoint(x: 75, y: 90)
        var cursor = CGPoint.zero
        var trace: [String] = []
        var routes: [ControlActionEvents.Destination] = []
        var positions: [CGPoint] = []
        var checks = 0
        let finished = try await ControlActionEvents.reviewedDrag(
            from: source, through: midpoint, to: destination,
            mode: .drive, approved: true,
            beforeDown: { trace.append("verify down") },
            validateHeld: {
                trace.append("verify held")
                checks += 1
                if takeover && checks == 2 {
                    cursor = userPosition
                    throw CancellationError()
                }
            },
            cursor: { cursor },
            post: { event, route in
                routes.append(route)
                cursor = event.location
                positions.append(cursor)
                switch event.type {
                case .leftMouseDown: trace.append("down")
                case .leftMouseDragged: trace.append(cursor == midpoint ? "lift" : "drop")
                case .leftMouseUp: trace.append("up")
                default: Issue.record("Unexpected event")
                }
            }, pause: { trace.append("pause") }
        )
        #expect(finished != takeover)
        #expect(routes == Array(repeating: .hid, count: takeover ? 3 : 4))
        if takeover {
            #expect(trace == ["verify down", "down", "pause", "verify held", "lift", "pause", "verify held", "up"])
            #expect(positions == [source, midpoint, userPosition])
        } else {
            #expect(trace == ["verify down", "down", "pause", "verify held", "lift", "pause", "verify held",
                              "drop", "pause", "verify held", "up"])
            #expect(positions == [source, midpoint, destination, destination])
        }
    }

    @Test func unreportedCursorMovementAbortsWithoutRepositioning() async throws {
        let moved = CGPoint(x: 90, y: 90)
        var cursor = CGPoint.zero
        var posted: [(CGEventType, CGPoint)] = []
        let finished = try await ControlActionEvents.reviewedDrag(
            from: .zero, through: .init(x: 10, y: 10), to: .init(x: 20, y: 20),
            mode: .drive, approved: true, beforeDown: {}, validateHeld: {},
            cursor: { cursor }, post: { event, _ in posted.append((event.type, event.location)) },
            pause: { cursor = moved }
        )
        #expect(!finished)
        #expect(posted.map(\.0) == [.leftMouseDown, .leftMouseUp])
        #expect(posted.last?.1 == moved)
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

    @Test(arguments: [ControlExecutionMethod.accessibilityUnconfirmed, .pidEventUnconfirmed, .pointerDragUnconfirmed])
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

        guard case let .review(offered) = await run.run() else {
            Issue.record("Expected a reviewed key after the accepted press")
            return
        }
        #expect(offered.action == key.action)
        #expect(desktop.dispatched == [press.action])
        #expect(await run.run(approving: offered.id) == .finished(.completed, message: "Control completed"))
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
            before: "original", requested: "fixture insertion", selection: NSRange(location: 0, length: 8),
            read: { fields["unfocused target"] }, pause: {}
        )
        #expect(unchanged == .notObserved)
        let change = await ControlActionEvents.observeTextField(
            before: "original", requested: "fixture insertion", selection: NSRange(location: 0, length: 8),
            read: { fields["unfocused target"] }, pause: { fields["unfocused target"] = "fixture insertion" }
        )
        #expect(change == .observed)
    }

    @Test func textObservationRequiresTheCompleteRequestedInsertion() async {
        let cases: [(String?, NSRange?, ControlEffect)] = [
            ("left TEST right", NSRange(location: 5, length: 3), .observed),
            ("left TE right", NSRange(location: 5, length: 3), .unknown),
            ("left WRONG right", NSRange(location: 5, length: 3), .unknown),
            ("left TESTold right", nil, .observed),
            ("left TESTbad right", nil, .unknown),
            ("left old right", nil, .notObserved),
            (nil, nil, .unknown)
        ]
        for (after, selection, expected) in cases {
            #expect(await ControlActionEvents.observeTextField(
                before: "left old right", requested: "TEST", selection: selection,
                read: { after }, pause: {}
            ) == expected)
        }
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
                execute: { step, _, checkDispatch in
                    try checkDispatch()
                    self.dispatched.append(step.action)
                    let method: ControlExecutionMethod = switch step.action {
                    case .press: .accessibility
                    default: .pidEvent
                    }
                    return .init(step: step, effect: self.effect, executionMethod: self.method ?? method, result: "Fixture")
                }
            )
        }
    }
}
