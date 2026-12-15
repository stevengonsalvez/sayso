import Foundation
import Testing
@testable import SaysoCore

@MainActor
@Suite
struct ControlRunEngineTests {
    private let refused = ControlRunEngine.Outcome.finished(.failed, message: "Jev was not confident enough to act.")
    private let choices = ["1: Calculator", "2: Fixture"]

    @Test(arguments: [ControlEffect.unknown, .notObserved, .alreadySatisfied, .observed])
    func explicitFolderNeverInvokesPlannerAndRetainsAuditSource(effect: ControlEffect) async throws {
        let folder = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let desktop = Desktop()
        desktop.effect = effect
        let run = try desktop.engine(goal: "open folder \(folder.path)")

        #expect(await run.run() == .finished(.completed, message: "Control completed"))
        #expect(desktop.requests.isEmpty)
        let executed = try #require(desktop.executed.first)
        #expect(desktop.executed.count == 1)
        guard case let .openFolder(url) = executed.step.action else {
            Issue.record("Expected an exact folder action")
            return
        }
        #expect(url.path == folder.resolvingSymlinksInPath().path)
        #expect(executed.approved == false)
        #expect(executed.step.planningSource == .deterministic)
        let entry = try #require(desktop.audit.first)
        let decoded = try JSONDecoder().decode(ControlAuditEntry.self, from: JSONEncoder().encode(entry))
        #expect(decoded.planningSource == .deterministic)
    }

    @Test func answeredClarificationStillBelowFloorFailsWithoutReviewOrExecution() async throws {
        let desktop = Desktop()
        desktop.decide = { _ in (.execute(self.click(confidence: 0.3), finishes: true), self.choices) }
        let run = try desktop.engine(goal: "Select a fixture")

        let first = await run.run()
        guard case let .clarification(question) = first else {
            Issue.record("Expected clarification, got \(first)")
            return
        }
        #expect(question.choices == choices)
        #expect(try run.answerClarification("first"))
        #expect(await run.run() == refused)
        #expect(desktop.requests.map(\.goal) == ["Select a fixture", "Select a fixture. User clarification: first"])
        #expect(desktop.requests.last?.previous == question.question)
        #expect(desktop.executed.isEmpty)
    }

    @Test func answeredClarificationCoversOnlyTheNextAction() async throws {
        let desktop = Desktop()
        let scroll = ControlPlanStep(
            action: .scroll(lines: 2, expectedFingerprint: "fixture"),
            confidence: 0.9, reason: "Scroll fixture", planningSource: .jev
        )
        desktop.decide = { [unowned desktop] _ in
            desktop.requests.count == 2
                ? (.execute(scroll, finishes: false), [])
                : (.execute(self.click(confidence: 0.3), finishes: true), self.choices)
        }
        let run = try desktop.engine(goal: "Select a fixture")

        guard case .clarification = await run.run() else {
            Issue.record("Expected first clarification")
            return
        }
        #expect(try run.answerClarification("first"))
        guard case .clarification = await run.run() else {
            Issue.record("Expected a fresh clarification after the intervening action")
            return
        }
        #expect(desktop.executed.map { $0.step } == [scroll])
        #expect(desktop.requests.last?.recentActions.last?.action == scroll.reason)
    }

    @Test func tryNowStillAsksWhichOneAfterAnswer() async throws {
        let desktop = Desktop()
        desktop.decide = { _ in (.execute(self.click(confidence: 0.3), finishes: true), self.choices) }
        let run = try desktop.engine(goal: "open calculator", isTryNow: true)

        let first = await run.run()
        guard case .clarification = first else {
            Issue.record("Expected first clarification, got \(first)")
            return
        }
        #expect(try run.answerClarification("first"))
        let second = await run.run()
        guard case let .clarification(question) = second else {
            Issue.record("Expected second clarification, got \(second)")
            return
        }
        #expect(question.question == "Which one: 1: Calculator, 2: Fixture?")
        #expect(desktop.requests.count == 2)
        #expect(desktop.executed.isEmpty)
    }

    @Test func lowConfidenceWithoutAlternativesRefuses() async throws {
        let desktop = Desktop()
        desktop.decide = { _ in (.execute(self.click(confidence: 0.3), finishes: true), []) }
        let run = try desktop.engine(goal: "Select a fixture")

        #expect(await run.run() == refused)
        #expect(desktop.requests.count == 1)
        #expect(desktop.executed.isEmpty)
    }

    @Test func calculatorColdLaunchWaitsForControlsThenVerifiesResult() async throws {
        let desktop = Desktop()
        let launch = ControlPlanStep(
            action: .activate(bundleIdentifier: ControlTryNowPolicy.calculatorBundleIdentifier),
            confidence: 0.9, reason: "Open Calculator", planningSource: .jev
        )
        desktop.decide = { _ in (.execute(launch, finishes: true), []) }
        let titles = ["Clear", "2", "Multiply", "3", "Equals"]
        desktop.read = { [unowned desktop] in
            let clicks = desktop.executed.count - 1
            guard clicks >= 0 else { return (Desktop.snapshot(), nil) }
            let elements = desktop.pauses.count < 3 ? [] : titles.map {
                DesktopElement(id: $0, role: "AXButton", title: $0)
            }
            return (Desktop.snapshot(elements: elements, observations: clicks == 5 ? ["6"] : []),
                    ControlTryNowPolicy.calculatorBundleIdentifier)
        }
        let run = try desktop.engine(goal: "open calculator and calculate 2 times 3")

        #expect(await run.run() == .finished(.completed, message: "Control completed: 6"))
        #expect(desktop.requests.count == 1)
        #expect(desktop.pauses == Array(repeating: .milliseconds(400), count: 3))
        #expect(desktop.executed.first?.step == launch)
        let clicks = Array(desktop.executed.dropFirst())
        #expect(clicks.map { $0.step.candidateTitle } == titles.map(Optional.some))
        #expect(clicks.allSatisfy { $0.approved })
    }

    @Test func pointerClickRequiresExactApprovalAndExecutesOnce() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Select a fixture")

        #expect(await run.run() == .review(step))
        #expect(await run.run() == .unchanged)
        #expect(await run.run(approving: UUID()) == .unchanged)
        #expect(desktop.executed.isEmpty)
        #expect(await run.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(await run.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.count == 1)
        #expect(desktop.executed.first?.step == step)
        #expect(desktop.executed.first?.approved == true)
    }

    @Test func cancelClearsReviewWithoutExecuting() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Select a fixture")

        #expect(await run.run() == .review(step))
        let cancelled = await run.cancel(message: "Action discarded")
        #expect(cancelled == .finished(.cancelled, message: "Action discarded"))
        #expect(await run.run(approving: step.id) == cancelled)
        #expect(await run.sessionState().result == .cancelled)
        #expect(desktop.executed.isEmpty)
    }

    @Test func cancellationDuringPlanningDiscardsLateClick() async throws {
        let desktop = Desktop()
        let step = click()
        let run = try desktop.engine(goal: "Select a fixture")
        desktop.decide = { [weak run] _ in
            _ = await run?.cancel()
            return (.execute(step, finishes: true), [])
        }

        #expect(await run.run() == .finished(.cancelled, message: "Control command cancelled."))
        #expect(desktop.executed.isEmpty)
        #expect(await run.sessionState().result == .cancelled)
    }

    @Test func emergencyCancelStopsAnInFlightPlannerAndRejectsItsLateAction() async throws {
        let desktop = Desktop()
        let planner = SuspendedPlanner()
        desktop.decide = { _ in await planner.waitForOutput() }
        let run = try desktop.engine(goal: "Click the fixture")
        let running = Task { await run.run() }
        await planner.waitUntilStarted()

        #expect(run.pauseForUserTakeover())
        let cancelled = await run.cancel(message: "Control cancelled by Esc Esc.")
        #expect(cancelled == .finished(.cancelled, message: "Control cancelled by Esc Esc."))
        #expect(await run.sessionState().result == .cancelled)
        #expect(!run.resumeAfterUserTakeover())
        planner.send(.execute(click(), finishes: true))

        #expect(await running.value == cancelled)
        #expect(planner.wasCancelled)
        #expect(desktop.executed.isEmpty)
    }

    @Test func resumeDropsBufferedOutputAndCapturesAgainBeforeReview() async throws {
        let desktop = Desktop()
        let planner = SuspendedPlanner()
        let stale = ControlPlanStep(action: .scroll(lines: 2, expectedFingerprint: "old"),
                                    confidence: 0.9, reason: "Stale buffered scroll", planningSource: .jev)
        let fresh = click()
        var captures = 0
        desktop.read = {
            captures += 1
            return (Desktop.snapshot(observations: ["Capture \(captures)"]), nil)
        }
        desktop.decide = { request in
            if request.snapshot.observations == ["Capture 1"] { return await planner.waitForOutput() }
            return (.execute(fresh, finishes: true), [])
        }
        let run = try desktop.engine(goal: "Click the fixture")
        let running = Task { await run.run() }
        await planner.waitUntilStarted()

        #expect(run.pauseForUserTakeover())
        #expect(await run.run() == .paused)
        #expect(run.resumeAfterUserTakeover())
        planner.send(.execute(stale, finishes: true))

        guard case let .review(reviewed) = await running.value else {
            Issue.record("Expected fresh review after discarding buffered output")
            return
        }
        #expect(reviewed.action == fresh.action)
        #expect(captures == 2)
        #expect(planner.wasCancelled)
        #expect(desktop.executed.isEmpty)
        #expect(await run.run() == .unchanged)
    }

    @Test func takeoverInvalidatesReviewAndResumeRequiresFreshApproval() async throws {
        let desktop = Desktop()
        let repeatedClick = click()
        desktop.decide = { _ in (.execute(repeatedClick, finishes: true), []) }
        let run = try desktop.engine(goal: "Click the fixture")
        #expect(await run.run() == .review(repeatedClick))

        #expect(run.pauseForUserTakeover())
        #expect(await run.run(approving: repeatedClick.id) == .paused)
        #expect(run.resumeAfterUserTakeover())
        #expect(await run.run(approving: repeatedClick.id) == .unchanged)
        guard case let .review(fresh) = await run.run() else {
            Issue.record("Expected another click review")
            return
        }
        #expect(fresh.id != repeatedClick.id)
        #expect(await run.run(approving: repeatedClick.id) == .unchanged)
        #expect(desktop.executed.isEmpty)
        #expect(await run.run(approving: fresh.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.map { $0.step } == [fresh])
        #expect(desktop.executed.map { $0.approved } == [true])
    }

    @Test func cancelFromPausedReviewNeverDispatches() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Click the fixture")
        #expect(await run.run() == .review(step))

        #expect(run.pauseForUserTakeover())
        let cancelled = await run.cancel()
        #expect(!run.resumeAfterUserTakeover())
        #expect(await run.run(approving: step.id) == cancelled)
        #expect(desktop.executed.isEmpty)
    }

    @Test func cancellationDuringExecutionCannotReportCompletionOrReplan() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Select a fixture")
        desktop.afterExecute = { [weak run] in _ = await run?.cancel() }

        #expect(await run.run() == .review(step))
        #expect(await run.run(approving: step.id) == .finished(.cancelled, message: "Control command cancelled."))
        #expect(desktop.executed.count == 1)
        #expect(desktop.audit.count == 1)
        #expect(desktop.requests.count == 1)
        #expect(await run.sessionState().result == .cancelled)
    }

    @Test func duplicateOpenSkipsDispatchAndChargesBothBudgets() async throws {
        let desktop = Desktop()
        let step = ControlPlanStep(
            action: .open(url: try #require(URL(string: "https://example.test"))),
            confidence: 0.9, reason: "Open fixture", planningSource: .jev
        )
        desktop.effect = .unknown
        desktop.decide = { _ in (.execute(step, finishes: false), []) }
        let run = try desktop.engine(goal: "Open fixture")

        #expect(await run.run() == .finished(.failed, message: "no observed navigation, noEffectBudgetExhausted"))
        #expect(desktop.executed.count == 1)
        #expect(desktop.requests.count == 3)
        #expect(desktop.requests.last?.recentActions.last?.result == "Skipped duplicate open")
        let state = await run.sessionState()
        #expect(state.actionCount == 3)
        #expect(state.consecutiveNoEffectCount == 2)
    }

    @Test func captureAndExecutionErrorsStopTheRun() async throws {
        let desktop = Desktop()
        let error = SaysoError.unavailable("Accessibility messaging timeout")
        desktop.read = { throw error }
        let failed = ControlRunEngine.Outcome.finished(.failed, message: error.localizedDescription)
        let captureFailure = try desktop.engine(goal: "Select a fixture")

        #expect(await captureFailure.run() == failed)
        #expect(desktop.requests.isEmpty)
        #expect(await captureFailure.sessionState().actionCount == 0)

        desktop.read = { (Desktop.snapshot(), nil) }
        desktop.decide = { _ in (.execute(self.click(), finishes: true), []) }
        desktop.afterExecute = { throw error }
        let executeFailure = try desktop.engine(goal: "Select a fixture")
        guard case let .review(step) = await executeFailure.run() else {
            Issue.record("Expected review before the injected execution error")
            return
        }
        #expect(await executeFailure.run(approving: step.id) == failed)
        #expect(desktop.requests.count == 1)
        #expect(await executeFailure.sessionState().actionCount == 1)
    }

    private func click(confidence: Double = 0.9) -> ControlPlanStep {
        .init(action: .clickAt(elementID: "fixture-row", expectedFingerprint: "fixture"),
              confidence: confidence, reason: "Click fixture row", planningSource: .jev)
    }
}

@MainActor
private final class Desktop {
    var requests: [ControlRunEngine.PlanRequest] = []
    var executed: [(step: ControlPlanStep, approved: Bool)] = []
    var audit: [ControlAuditEntry] = []
    var pauses: [Duration] = []
    var effect: ControlEffect = .observed
    var decide: ControlRunEngine.Planner = { _ in (.done, []) }
    var read: ControlRunEngine.Capture = { (Desktop.snapshot(), nil) }
    var afterExecute: () async throws -> Void = {}

    static func snapshot(elements: [DesktopElement] = [], observations: [String] = []) -> DesktopSnapshot {
        .init(processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture window",
              focusedRole: "", focusedValue: "", isProtected: false, observations: observations, elements: elements)
    }

    func engine(goal: String, isTryNow: Bool = false) throws -> ControlRunEngine {
        try .init(
            cycle: .init(goal: goal), isTryNow: isTryNow,
            plan: { request in
                self.requests.append(request)
                return try await self.decide(request)
            },
            capture: { try self.read() },
            execute: { step, approved in
                self.executed.append((step, approved))
                try await self.afterExecute()
                let entry = ControlAuditEntry(
                    step: step, beforeFingerprint: "fixture", afterFingerprint: nil,
                    effect: self.effect, result: "Fixture action"
                )
                self.audit.append(entry)
                return entry
            },
            pause: { self.pauses.append($0) }
        )
    }
}

/// A planner whose already-buffered output is released by the test even after cancellation.
@MainActor
private final class SuspendedPlanner {
    private var started: CheckedContinuation<Void, Never>?
    private var output: CheckedContinuation<ControlRunEngine.PlanResult, Never>?
    private(set) var wasCancelled = false

    func waitUntilStarted() async {
        if output == nil { await withCheckedContinuation { started = $0 } }
    }

    func waitForOutput() async -> ControlRunEngine.PlanResult {
        let result: ControlRunEngine.PlanResult = await withCheckedContinuation { continuation in
            output = continuation
            started?.resume()
            started = nil
        }
        wasCancelled = Task.isCancelled
        return result
    }

    func send(_ plan: JevCyclePlan) {
        output?.resume(returning: (plan, []))
        output = nil
    }
}
