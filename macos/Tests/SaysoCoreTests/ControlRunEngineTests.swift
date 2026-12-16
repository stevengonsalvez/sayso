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

        guard case let .review(clear) = await run.run() else {
            Issue.record("Expected review before clearing Calculator")
            return
        }
        #expect(clear.candidateTitle == "Clear")
        #expect(desktop.executed.count == 1)
        #expect(await run.run(approving: clear.id) == .finished(.completed, message: "Control completed: 6"))
        #expect(desktop.requests.count == 1)
        #expect(desktop.pauses == Array(repeating: .milliseconds(400), count: 3))
        #expect(desktop.executed.first?.step == launch)
        let clicks = Array(desktop.executed.dropFirst())
        #expect(clicks.map { $0.step.candidateTitle } == titles.map(Optional.some))
        #expect(clicks.filter(\.approved).map { $0.step.candidateTitle } == ["Clear"])
    }

    @Test func repeatedPlannerStepRequiresTwoDifferentApprovals() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { [unowned desktop] _ in
            (.execute(step, finishes: !desktop.executed.isEmpty), [])
        }
        let run = try desktop.engine(goal: "Select a fixture twice")

        guard case let .review(first) = await run.run(),
              case let .review(second) = await run.run(approving: first.id) else {
            Issue.record("Expected two reviews")
            return
        }

        #expect(first.id != second.id)
        #expect(first.action == second.action)
        #expect(await run.run(approving: first.id) == .unchanged)
        #expect(desktop.executed.count == 1)
        #expect(await run.run(approving: second.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.map { $0.step.id } == [first.id, second.id])
    }

    @Test func pointerClickRequiresExactApprovalAndExecutesOnce() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Select a fixture")

        let offered = try #require(await offerReview(run))
        #expect(offered.action == step.action)
        #expect(await run.run() == .unchanged)
        #expect(await run.run(approving: UUID()) == .unchanged)
        #expect(desktop.executed.isEmpty)
        #expect(await run.run(approving: offered.id) == .finished(.completed, message: "Control completed"))
        #expect(await run.run(approving: offered.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.count == 1)
        #expect(desktop.executed.first?.step == offered)
        #expect(desktop.executed.first?.approved == true)
    }

    @Test func cancelClearsReviewWithoutExecuting() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Select a fixture")

        let offered = try #require(await offerReview(run))
        #expect(offered.action == step.action)
        let cancelled = await run.cancel(message: "Action discarded")
        #expect(cancelled == .finished(.cancelled, message: "Action discarded"))
        #expect(await run.run(approving: offered.id) == cancelled)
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

    @Test func cancellationDuringExecutionCannotReportCompletionOrReplan() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Select a fixture")
        desktop.afterExecute = { [weak run] in _ = await run?.cancel() }

        let offered = try #require(await offerReview(run))
        #expect(offered.action == step.action)
        #expect(await run.run(approving: offered.id) == .finished(.cancelled, message: "Control command cancelled."))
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

    @Test func ambiguousAXWriteStopsWithoutRetryOrReplan() async throws {
        let desktop = Desktop()
        let snapshot = Desktop.snapshot(elements: [.init(id: "fixture", role: "AXButton", title: "Send")])
        desktop.read = { (snapshot, nil) }
        let press = ControlPlanStep(action: .press(elementID: "fixture", expectedFingerprint: snapshot.fingerprint),
                                    confidence: 0.9, reason: "Press fixture", candidateTitle: "Continue")
        desktop.decide = { _ in (.execute(press, finishes: false), []) }
        var writes = 0
        desktop.afterExecute = {
            try ControlAXMessaging.write(settingTimeout: true, rejection: "Visible control rejected click") {
                writes += 1
                return .cannotComplete
            }
        }
        let run = try desktop.engine(goal: "Press the fixture")

        let review = try #require(await offerReview(run))
        #expect(writes == 0)
        let message = ControlAXMessaging.WriteError.unconfirmed.localizedDescription
        #expect(await run.run(approving: review.id) == .finished(.failed, message: message))
        #expect(await run.run() == .finished(.failed, message: message))
        #expect(desktop.requests.count == 1)
        #expect(writes == 1)
        #expect(await run.sessionState().actionCount == 1)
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

    @Test func riskyActualNameRequiresReviewDespitePlannerLabel() async throws {
        let desktop = Desktop()
        let snapshot = Desktop.snapshot(elements: [.init(id: "row", role: "AXButton", title: "Send")])
        desktop.read = { (snapshot, nil) }
        let step = ControlPlanStep(action: .press(elementID: "row", expectedFingerprint: snapshot.fingerprint),
                                   confidence: 1, reason: "Fixture", candidateTitle: "Next")
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Use fixture")

        let offered = try #require(await offerReview(run))
        #expect(offered.action == step.action)
        #expect(desktop.executed.isEmpty)
        #expect(await run.run(approving: offered.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.count == 1)
    }

    @Test func dispatchDenialOverridesExactReviewApproval() async throws {
        let desktop = Desktop()
        let step = ControlPlanStep(action: .key(.return, expectedFingerprint: "fixture"),
                                   confidence: 0.9, reason: "Fixture")
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let store = ControlAuditStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let run = try desktop.engine(goal: "Use fixture", audit: store)
        let offered = try #require(await offerReview(run))
        #expect(offered.action == step.action)

        desktop.read = { (Desktop.snapshot(), "com.apple.Terminal") }
        #expect(await run.run(approving: offered.id) == .finished(
            .failed, message: SaysoError.invalidAction("Control safety policy denied this action").localizedDescription
        ))
        #expect(desktop.executed.isEmpty)
        #expect(await store.entries().compactMap { $0.decision?.verdict } == [.deny, .confirm])
    }

    @Test func changedTargetInvalidatesReviewBeforeDispatch() async throws {
        let desktop = Desktop()
        let original = Desktop.snapshot(elements: [.init(id: "row", role: "AXButton", title: "Send")])
        desktop.read = { (original, nil) }
        let step = ControlPlanStep(action: .press(elementID: "row", expectedFingerprint: original.fingerprint),
                                   confidence: 0.9, reason: "Fixture", candidateTitle: "Send")
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let run = try desktop.engine(goal: "Use fixture")
        let offered = try #require(await offerReview(run))
        #expect(offered.action == step.action)

        desktop.read = { (Desktop.snapshot(elements: [.init(id: "row", role: "AXButton", title: "Pay")]), nil) }
        #expect(await run.run(approving: offered.id) == .finished(.failed, message: SaysoError.staleTarget.localizedDescription))
        #expect(desktop.executed.isEmpty)
    }

    @Test func invalidConfidenceNeverPromptsOrDispatches() async throws {
        for confidence in [Double.nan, .infinity, -0.1, 1.01] {
            let desktop = Desktop()
            desktop.decide = { _ in (.execute(self.click(confidence: confidence), finishes: true), self.choices) }
            let run = try desktop.engine(goal: "Use fixture")
            guard case .finished(.failed, _) = await run.run() else {
                Issue.record("Invalid confidence should terminate the run")
                continue
            }
            #expect(desktop.executed.isEmpty)
        }
    }

    private func offerReview(_ run: ControlRunEngine) async -> ControlPlanStep? {
        guard case let .review(step) = await run.run() else { return nil }
        return step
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

    func engine(goal: String, isTryNow: Bool = false, audit store: ControlAuditStore? = nil) throws -> ControlRunEngine {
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
                    step: step,
                    effect: self.effect, result: "Fixture action"
                )
                self.audit.append(entry)
                return entry
            },
            pause: { self.pauses.append($0) },
            audit: store
        )
    }
}
