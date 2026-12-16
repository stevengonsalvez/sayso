import Foundation
import Testing
@testable import SaysoCore

@MainActor
struct ControlRunEngineStreamTests {
    @Test func backgroundRejectsDisallowedStreamStepBeforeReviewOrDispatch() async throws {
        let desktop = Desktop()
        desktop.extraElements = [
            .init(id: "source", role: "AXRow", title: "Sample A", supportsPointerClick: true),
            .init(id: "destination", role: "AXRow", title: "Sample B", supportsPointerClick: true)
        ]
        let engine = try desktop.engine(mode: .background) { request in
            #expect(request.mode == .background)
            return Self.lines(#"{"command":"drag Sample A to Sample B","confidence":0.95}"#, Self.done)
        }
        let error = SaysoError.invalidAction("The Control planner proposed an unsupported action.")
        #expect(await engine.run() == .finished(.failed, message: error.localizedDescription))
        #expect(desktop.steps.isEmpty)
        #expect(desktop.typedPlans == 0)
    }

    @Test func dispatchesFirstActionBeforeProducerFinishes() async throws {
        let (lines, producer) = AsyncThrowingStream<String, Error>.makeStream()
        producer.yield(#"{"command":"scroll down","confidence":0.95}"#)
        let desktop = Desktop()
        desktop.onExecute = {
            producer.yield(#"{"done":true}"#)
            producer.finish()
        }
        let watchdog = Task {
            try await Task.sleep(for: ControlStreamTestTiming.deadlockBackstop)
            Issue.record("The first action did not dispatch while the producer was open.")
            producer.finish()
        }
        defer {
            watchdog.cancel()
            producer.finish()
        }
        var starts = 0
        let engine = try desktop.engine { _ in
            starts += 1
            return lines
        }
        #expect(await engine.run() == .finished(.completed, message: "Control completed"))
        #expect(starts == 1)
        #expect(desktop.steps.map(\.approved) == [false])
    }

    @Test func reobservesWithRecentActionsAfterCleanProviderTurn() async throws {
        let desktop = Desktop()
        var requests: [ControlRunEngine.PlanRequest] = []
        let engine = try desktop.engine { request in
            requests.append(request)
            return requests.count == 1 ? Self.lines(Self.scroll) : Self.lines(Self.done)
        }

        #expect(await engine.run() == .finished(.completed, message: "Control completed"))
        #expect(requests.count == 2)
        #expect(requests.first?.snapshot.elements.first?.id == "fixture-1")
        #expect(requests.last?.snapshot == requests.first?.snapshot)
        #expect(requests.last?.recentActions.last?.result == "Fixture action")
        #expect(desktop.steps.count == 1)
    }

    @Test func transportErrorNeverReopensPlanner() async throws {
        let desktop = Desktop()
        var starts = 0
        let engine = try desktop.engine { _ in
            starts += 1
            return AsyncThrowingStream { continuation in
                continuation.yield(Self.scroll)
                continuation.finish(throwing: SaysoError.unavailable("Fixture transport failed."))
            }
        }

        #expect(await engine.run() == .finished(.failed, message: "Unavailable: Fixture transport failed."))
        #expect(starts == 1)
        #expect(desktop.steps.count == 1)
    }

    @Test func regroundsAndReviewsEveryClick() async throws {
        let desktop = Desktop()
        let old = desktop.snapshot
        desktop.onExecute = { [unowned desktop] in desktop.elementID = "fixture-2" }
        var requests: [DesktopSnapshot] = []
        let engine = try desktop.engine { request in
            requests.append(request.snapshot)
            return requests.count == 1 ? Self.lines(Self.click, Self.scroll, Self.done) : Self.lines(Self.click, Self.done)
        }
        let first = try #require(await Self.review(engine))
        #expect(desktop.steps.isEmpty)
        #expect(first.action == .press(elementID: "fixture-1", expectedFingerprint: old.fingerprint))
        let second = try #require(await Self.review(engine, approving: first.id))
        #expect(desktop.steps.map(\.approved) == [true])
        #expect(second.action == .press(elementID: "fixture-2", expectedFingerprint: desktop.snapshot.fingerprint))
        #expect(await engine.run(approving: second.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.steps.map(\.approved) == [true, true])
        #expect(requests == [old, desktop.snapshot])
    }

    @Test func targetChangedWhileWaitingDiscardsTheStaleLine() async throws {
        let desktop = Desktop()
        var requests: [DesktopSnapshot] = []
        let old = desktop.snapshot
        let engine = try desktop.engine { request in
            requests.append(request.snapshot)
            guard requests.count == 1 else { return Self.lines(Self.done) }
            desktop.elementID = "fixture-2"
            return Self.lines(Self.scroll, Self.done)
        }
        #expect(await engine.run() == .finished(.completed, message: "Control completed"))
        #expect(requests == [old, desktop.snapshot])
        #expect(desktop.steps.isEmpty)
    }

    @Test func modelTypingRequiresReview() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine { _ in
            Self.lines(#"{"command":"type fixture text","confidence":0.95}"#, Self.done)
        }
        let step = try #require(await Self.review(engine))
        #expect(step.action == .type(text: "fixture text", expectedFingerprint: desktop.snapshot.fingerprint))
        #expect(desktop.steps.isEmpty)
        #expect(await engine.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.steps.map(\.approved) == [true])
    }

    @Test func staleReviewCannotDispatchOrConsumeBufferedAction() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine { _ in Self.lines(Self.click, Self.scroll, Self.done) }
        let step = try #require(await Self.review(engine))
        desktop.elementID = "fixture-2"
        guard case .finished(.failed, _) = await engine.run(approving: step.id) else {
            Issue.record("Stale review should fail the run.")
            return
        }
        #expect(desktop.steps.isEmpty)
    }

    @Test func denialDiscardsBufferedActions() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine { _ in Self.lines(Self.click, Self.scroll, Self.done) }
        let step = try #require(await Self.review(engine))
        let outcome = await engine.cancel(message: "Denied")
        #expect(outcome == .finished(.cancelled, message: "Denied"))
        #expect(await engine.run(approving: step.id) == outcome)
        #expect(desktop.steps.isEmpty)
    }

    @Test func cancellationReleasesEngineWaitingForNextLine() async throws {
        let desktop = Desktop()
        let (lines, producer) = AsyncThrowingStream<String, Error>.makeStream()
        let started = AsyncStream<Bool>.makeStream()
        var watchdogFired = false
        let watchdog = Task {
            try await Task.sleep(for: ControlStreamTestTiming.deadlockBackstop)
            watchdogFired = true
            started.continuation.yield(false)
            producer.finish()
        }
        defer {
            watchdog.cancel()
            started.continuation.finish()
            producer.finish()
        }
        let engine = try desktop.engine { _ in
            started.continuation.yield(true)
            return lines
        }
        let run = Task {
            await engine.run() == .finished(.cancelled, message: "Control command cancelled.")
        }
        defer { run.cancel() }
        for await didStart in started.stream {
            #expect(didStart)
            break
        }
        #expect(await engine.cancel() == .finished(.cancelled, message: "Control command cancelled."))
        #expect(await run.value)
        #expect(!watchdogFired)
        #expect(desktop.steps.isEmpty)
    }

    @Test func malformedAndUnsafeLinesStopBeforeTailDispatch() async throws {
        for bad in [#"{"command":"scroll down","confidence":0.95,"approved":true}"#,
                    #"{"command":"open https://example.invalid","confidence":0.95}"#] {
            let desktop = Desktop()
            let engine = try desktop.engine { _ in Self.lines(bad, Self.scroll, Self.done) }
            guard case .finished(.failed, _) = await engine.run() else {
                Issue.record("Invalid stream must fail.")
                continue
            }
            #expect(desktop.steps.isEmpty)
        }
    }

    @Test func streamCannotExceedEngineActionBudget() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine(limits: .init(maxActions: 2)) { _ in
            Self.lines(Self.scroll, Self.scroll, Self.scroll, Self.done)
        }
        guard case .finished(.failed, _) = await engine.run() else {
            Issue.record("Exceeded action budget must fail.")
            return
        }
        #expect(desktop.steps.count == 2)
        #expect(await engine.sessionState().result == .actionBudgetExhausted)
    }

    @Test func tryNowUsesOnlyTypedPlanner() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine(isTryNow: true) { _ in
            Issue.record("Try Now opened an external model stream.")
            return Self.lines(Self.click)
        }
        #expect(await engine.run() == .finished(.completed, message: "Control completed"))
        #expect(desktop.typedPlans == 1)
        #expect(desktop.steps.isEmpty)
    }

    private static let scroll = #"{"command":"scroll down","confidence":0.95}"#
    private static let click = #"{"command":"click Continue","confidence":0.95}"#
    private static let done = #"{"done":true}"#

    private static func lines(_ values: String...) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for value in values { continuation.yield(value) }
            continuation.finish()
        }
    }

    private static func review(_ engine: ControlRunEngine, approving id: UUID? = nil) async -> ControlPlanStep? {
        guard case let .review(step) = await engine.run(approving: id) else { return nil }
        return step
    }

    @MainActor
    private final class Desktop {
        var elementID = "fixture-1"
        var extraElements: [DesktopElement] = []
        var onExecute: (() -> Void)?
        var steps: [(step: ControlPlanStep, approved: Bool)] = []
        var typedPlans = 0

        var snapshot: DesktopSnapshot {
            .init(
                processIdentifier: 157, applicationName: "Stream Fixture", windowTitle: "Demo",
                focusedRole: "AXWindow", focusedValue: "", isProtected: false,
                elements: [.init(id: elementID, role: "AXButton", title: "Continue")] + extraElements
            )
        }

        func engine(
            isTryNow: Bool = false, mode: ControlExecutionMode = .drive, limits: ControlSessionLimits = .init(),
            streamPlan: @escaping ControlRunEngine.StreamPlanner
        ) throws -> ControlRunEngine {
            try ControlRunEngine(
                cycle: .init(goal: isTryNow ? "open calculator" : "Review the fixture"),
                isTryNow: isTryNow, mode: mode, limits: limits,
                plan: { _ in
                    self.typedPlans += 1
                    return (.done, [])
                },
                streamPlan: streamPlan,
                capture: { (self.snapshot, nil) },
                execute: { step, approved, checkDispatch in
                    try checkDispatch()
                    self.steps.append((step, approved))
                    self.onExecute?()
                    return ControlAuditEntry(
                        step: step, effect: .observed, result: "Fixture action"
                    )
                }
            )
        }
    }
}
