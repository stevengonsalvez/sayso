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

    @Test(arguments: ["scroll up", "scroll down", "scroll up a bit", "scroll down a bit", "scroll up 3 lines", "scroll down 100 lines", "next tab", "Scroll down.", "Next tab!"])
    func instantCommandsBypassModelAndComplete(command: String) async throws {
        let desktop = Desktop()
        desktop.effect = .observed
        let run = try desktop.engine(goal: command)
        let first = await run.run()
        if command.lowercased().hasPrefix("next tab") {
            guard case let .review(step) = first else { Issue.record("Expected tab review"); return }
            #expect(await run.run(approving: step.id) == .finished(.completed, message: "Control completed"))
            #expect(desktop.executed.first?.approved == true)
        } else {
            #expect(first == .finished(.completed, message: "Control completed"))
        }
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.count == 1)
        #expect(desktop.audit.count == 1)
    }

    @Test func instantAppRequiresApprovalAndCompletes() async throws {
        let desktop = Desktop()
        desktop.applications = [.init(name: "Safari", bundleIdentifier: "test.safari", applicationURL: URL(fileURLWithPath: "/Applications/Safari.app"))]
        let run = try desktop.engine(goal: "Open Safari.")
        guard case let .review(step) = await run.run() else { Issue.record("Expected app review"); return }
        #expect(desktop.executed.isEmpty)
        #expect(await run.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.first?.approved == true)
        #expect(desktop.requests.isEmpty)
        #expect(desktop.audit.count == 1)
    }

    private let systemCalculator = InstalledDesktopApplication(
        name: "Calculator", bundleIdentifier: "com.apple.calculator",
        applicationURL: URL(fileURLWithPath: "/System/Applications/Calculator.app")
    )

    @Test(arguments: ["Open Calculator", "open calculator."])
    func trustedInstantCalculatorLaunchesOnceWithoutReview(command: String) async throws {
        let desktop = Desktop()
        desktop.applications = [systemCalculator]
        let run = try desktop.engine(goal: command, useStream: true)

        #expect(await run.run() == .finished(.completed, message: "Control completed"))
        #expect(run.pendingReviewID == nil)
        #expect(desktop.requests.isEmpty)
        #expect(desktop.streamRequests == 0)
        #expect(desktop.executed.count == 1)
        let dispatched = try #require(desktop.executed.first)
        #expect(dispatched.step.action == .activateApplication(
            bundleIdentifier: systemCalculator.bundleIdentifier, applicationURL: systemCalculator.applicationURL
        ))
        #expect(dispatched.step.planningSource == .deterministic)
        #expect(ControlPolicy.evaluate(dispatched.step, mode: .drive).verdict == .allow)
        #expect(!dispatched.approved)
    }

    @Test(arguments: ["other path", "other identity", "duplicate identity", "explicit filename", "local review"])
    func calculatorLaunchOutsideInstantExceptionKeepsReview(scenario: String) async throws {
        let desktop = Desktop()
        let copy = InstalledDesktopApplication(
            name: "Calculator", bundleIdentifier: systemCalculator.bundleIdentifier,
            applicationURL: URL(fileURLWithPath: "/Users/Shared/Calculator.app")
        )
        desktop.applications = [systemCalculator]
        switch scenario {
        case "other path": desktop.applications = [copy]
        case "other identity":
            desktop.applications = [.init(name: "Calculator", bundleIdentifier: "test.calculator",
                                          applicationURL: systemCalculator.applicationURL)]
        case "duplicate identity": desktop.applications.append(copy)
        default: break
        }
        let run = try desktop.engine(
            goal: scenario == "explicit filename" ? "Open Calculator.app" : "Open Calculator",
            requiresLocalReview: scenario == "local review"
        )

        guard case let .review(step) = await run.run() else { Issue.record("Expected review"); return }
        #expect(step.requiresConfirmation)
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.isEmpty)
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide, .background])
    func trustedCalculatorNeverDispatchesOutsideDrive(mode: ControlExecutionMode) async throws {
        let desktop = Desktop()
        desktop.applications = [systemCalculator]
        let run = try desktop.engine(goal: "Open Calculator", mode: mode)

        guard case let .finished(outcome, _) = await run.run() else { Issue.record("Expected terminal result"); return }
        #expect(outcome == (mode == .background ? .failed : .completed))
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.isEmpty)
    }

    @Test func plannedCalculatorLaunchAndClickStillRequireReview() async throws {
        let desktop = Desktop()
        desktop.applications = [systemCalculator]
        desktop.read = { (Desktop.snapshot(elements: [.init(id: "continue", role: "AXButton", title: "Continue")]), nil) }
        let run = try desktop.engine(
            goal: "Open Calculator then click Continue", useStream: true,
            streamLines: [#"{"command":"open Calculator","confidence":0.95}"#,
                          #"{"command":"click Continue","confidence":0.95}"#]
        )

        guard case let .review(launch) = await run.run(),
              case let .review(click) = await run.run(approving: launch.id) else {
            Issue.record("Expected launch and click reviews")
            return
        }
        #expect(launch.planningSource == .model)
        #expect(click.candidateTitle == "Continue")
        #expect(desktop.executed.map(\.step.id) == [launch.id])
    }

    @Test(arguments: ["scroll down", "Open Calculator"])
    func safetyDeniesInstantCommandWithoutModelOrDispatch(command: String) async throws {
        let desktop = Desktop()
        desktop.applications = [systemCalculator]
        var captures = 0
        desktop.read = {
            captures += 1
            return (.init(processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture",
                          focusedRole: "", focusedValue: "", isProtected: captures > 1, observations: [], elements: []), nil)
        }
        let store = ControlAuditStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let run = try desktop.engine(goal: command, audit: store)
        #expect(await run.run() == .finished(.failed, message: SaysoError.protectedTarget.localizedDescription))
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.isEmpty)
        #expect(await store.entries().first?.decision?.verdict == .deny)
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide, .background])
    func instantRespectsNonDrivingModes(mode: ControlExecutionMode) async throws {
        let desktop = Desktop()
        let run = try desktop.engine(goal: "scroll down", mode: mode)
        guard case let .finished(outcome, _) = await run.run() else { Issue.record("Expected terminal result"); return }
        #expect(outcome == .completed)
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.count == (mode == .background ? 1 : 0))
        #expect(await run.sessionState().actionCount == (mode == .background ? 1 : 0))
        #expect(desktop.hints == (mode == .guide ? ["Scroll down."] : []))
    }

    @Test func instantGuidePresentsActionableTabInstruction() async throws {
        let desktop = Desktop()
        let run = try desktop.engine(goal: "next tab", mode: .guide, useStream: true)
        #expect(await run.run() == .finished(.completed, message: "Guide: Switch to the next tab."))
        #expect(desktop.hints == ["Switch to the next tab."])
        #expect(desktop.requests.isEmpty)
        #expect(desktop.streamRequests == 0)
        #expect(desktop.executed.isEmpty)
    }

    @Test func instantBypassesStreamingPlanner() async throws {
        let desktop = Desktop()
        let run = try desktop.engine(goal: "scroll down", useStream: true)
        #expect(await run.run() == .finished(.completed, message: "Control completed"))
        #expect(desktop.requests.isEmpty)
        #expect(desktop.streamRequests == 0)
        #expect(desktop.executed.count == 1)
    }

    @Test func instantReviewTakeoverBeforeDispatchNeedsFreshApproval() async throws {
        let desktop = Desktop()
        let run = try desktop.engine(goal: "next tab")
        guard case let .review(first) = await run.run() else { Issue.record("Expected review"); return }
        desktop.beforeDispatch = { [weak run] in _ = run?.pauseForUserTakeover() }
        #expect(await run.run(approving: first.id) == .paused)
        #expect(desktop.executed.isEmpty)
        #expect(run.resumeAfterUserTakeover())
        guard case let .review(second) = await run.run() else { Issue.record("Expected fresh review"); return }
        #expect(first.id != second.id)
        #expect(await run.run(approving: first.id) == .unchanged)
        desktop.beforeDispatch = {}
        #expect(await run.run(approving: second.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.count == 1)
        #expect(desktop.requests.isEmpty)
    }

    @Test func ambiguousAppFailsWithoutModelOrExecution() async throws {
        let desktop = Desktop()
        desktop.applications = ["one", "two"].map {
            .init(name: "Fixture", bundleIdentifier: "test." + $0, applicationURL: URL(fileURLWithPath: "/Applications/" + $0 + ".app"))
        }
        let run = try desktop.engine(goal: "open Fixture")
        guard case .finished(.failed, _) = await run.run() else { Issue.record("Expected ambiguity failure"); return }
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.isEmpty)
    }

    @Test(arguments: ["scroll down 0 lines", "scroll up 101 lines", "scroll down and next tab", "open https://example.test", "open Fixture and next tab", "scroll down..", "open Fixture.."])
    func nonInstantGoalsReachModel(command: String) async throws {
        let desktop = Desktop()
        desktop.applications = [.init(name: "Fixture", bundleIdentifier: "test.fixture", applicationURL: URL(fileURLWithPath: "/Applications/Fixture.app"))]
        let run = try desktop.engine(goal: command)
        #expect(await run.run() == .finished(.completed, message: "Control completed"))
        #expect(desktop.requests.count == 1)
        #expect(desktop.executed.isEmpty)
    }

    @Test func tryNowDoesNotUseInstantCommands() async throws {
        let desktop = Desktop()
        let run = try desktop.engine(goal: "scroll down", isTryNow: true)
        #expect(await run.run() == .finished(.failed, message: SaysoError.invalidAction("Try now could not verify Calculator opened.").localizedDescription))
        #expect(desktop.requests.count == 1)
        #expect(desktop.executed.isEmpty)
    }

    @Test func instantScrollWithoutObservedEffectReportsUnverifiedWithoutReplanning() async throws {
        let desktop = Desktop()
        desktop.effect = .notObserved
        let run = try desktop.engine(goal: "scroll down")
        #expect(await run.run() == .finished(.completed, message: "Action sent; effect not verified."))
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.count == 1)
        #expect(desktop.audit.count == 1)
    }

    @Test func instantNextTabUnknownEffectReportsUnverifiedWithoutReplanning() async throws {
        let desktop = Desktop()
        desktop.effect = .unknown
        let run = try desktop.engine(goal: "next tab")
        guard case let .review(step) = await run.run() else { Issue.record("Expected review"); return }
        #expect(await run.run(approving: step.id) == .finished(.completed, message: "Action sent; effect not verified."))
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.count == 1)
        #expect(desktop.audit.count == 1)
    }

    @Test(arguments: [ControlEffect.unknown, .notObserved])
    func instantUnverifiedAppFailsWithoutRetry(effect: ControlEffect) async throws {
        let desktop = Desktop()
        desktop.effect = effect
        desktop.applications = [.init(name: "Safari", bundleIdentifier: "test.safari", applicationURL: URL(fileURLWithPath: "/Applications/Safari.app"))]
        let run = try desktop.engine(goal: "open Safari")
        guard case let .review(step) = await run.run() else { Issue.record("Expected review"); return }
        let failed = ControlRunEngine.Outcome.finished(.failed, message: "App launch could not be verified.")
        #expect(await run.run(approving: step.id) == failed)
        #expect(await run.run(approving: step.id) == failed)
        #expect(await run.sessionState().result == .failed)
        #expect(desktop.requests.isEmpty)
        #expect(desktop.streamRequests == 0)
        #expect(desktop.executed.count == 1)
        #expect(desktop.audit.count == 1)
    }

    @Test func instantAppAlreadyActiveCompletes() async throws {
        let desktop = Desktop()
        desktop.effect = .alreadySatisfied
        desktop.applications = [.init(name: "Safari", bundleIdentifier: "test.safari", applicationURL: URL(fileURLWithPath: "/Applications/Safari.app"))]
        let run = try desktop.engine(goal: "open Safari")
        guard case let .review(step) = await run.run() else { Issue.record("Expected review"); return }
        #expect(await run.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.requests.isEmpty)
        #expect(desktop.executed.count == 1)
    }

    @Test func instantReviewCanBeCancelled() async throws {
        let desktop = Desktop()
        let run = try desktop.engine(goal: "next tab")
        guard case let .review(step) = await run.run() else { Issue.record("Expected review"); return }
        let cancelled = await run.cancel()
        #expect(await run.run(approving: step.id) == cancelled)
        #expect(desktop.executed.isEmpty)
        #expect(desktop.requests.isEmpty)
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
        #expect(desktop.requests.map { $0.snapshot.observations } == [["Capture 1"], ["Capture 2"]])
        #expect(captures == 3) // The safety gate recaptures before offering approval.
        #expect(planner.wasCancelled)
        #expect(desktop.executed.isEmpty)
        #expect(await run.run() == .unchanged)
    }

    @Test func takeoverInvalidatesReviewAndResumeRequiresFreshApproval() async throws {
        let desktop = Desktop()
        let repeatedClick = click()
        desktop.decide = { _ in (.execute(repeatedClick, finishes: true), []) }
        let run = try desktop.engine(goal: "Click the fixture")
        let offered = try #require(await offerReview(run))
        #expect(offered.action == repeatedClick.action)

        #expect(run.pauseForUserTakeover())
        #expect(await run.run(approving: offered.id) == .paused)
        #expect(run.resumeAfterUserTakeover())
        #expect(await run.run(approving: offered.id) == .unchanged)
        guard case let .review(fresh) = await run.run() else {
            Issue.record("Expected another click review")
            return
        }
        #expect(fresh.id != offered.id)
        #expect(await run.run(approving: offered.id) == .unchanged)
        #expect(desktop.executed.isEmpty)
        #expect(await run.run(approving: fresh.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.map { $0.step } == [fresh])
        #expect(desktop.executed.map { $0.approved } == [true])
    }

    @Test func cancelFromPausedReviewNeverDispatches() async throws {
        let desktop = Desktop()
        let step = click()
        desktop.decide = { _ in (.execute(step, finishes: true), []) }
        let auditURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ControlAuditStore(fileURL: auditURL)
        let run = try desktop.engine(goal: "Click the fixture", audit: store)
        let offered = try #require(await offerReview(run))
        #expect(offered.action == step.action)

        #expect(run.pauseForUserTakeover())
        #expect(await run.run() == .paused)
        #expect(await store.entries().compactMap { $0.decision?.verdict } == [.confirm])
        let cancelled = await run.cancel()
        #expect(!run.resumeAfterUserTakeover())
        #expect(await run.run(approving: offered.id) == cancelled)
        #expect(desktop.executed.isEmpty)
    }

    @Test func takeoverDuringExecutorPreparationStopsDispatchAndRequiresNewApproval() async throws {
        let desktop = Desktop()
        let click = self.click()
        desktop.decide = { _ in (.execute(click, finishes: true), []) }
        let run = try desktop.engine(goal: "Click the fixture")
        guard case let .review(first) = await run.run() else {
            Issue.record("Expected a click review")
            return
        }

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        desktop.beforeDispatch = {
            started.continuation.yield(())
            for await _ in release.stream { break }
        }
        let running = Task { await run.run(approving: first.id) }
        for await _ in started.stream { break }
        #expect(run.pauseForUserTakeover())
        #expect(run.resumeAfterUserTakeover())
        release.continuation.finish()

        guard case let .review(fresh) = await running.value else {
            Issue.record("Expected fresh review after preparation was interrupted")
            return
        }
        #expect(fresh.id != first.id)
        #expect(desktop.executed.isEmpty)
        #expect(await run.sessionState().actionCount == 0)
        #expect(await run.run(approving: first.id) == .unchanged)
        desktop.beforeDispatch = {}
        #expect(await run.run(approving: fresh.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.count == 1)
    }

    @Test func takeoverTakesPrecedenceOverStalePreflightFailure() async throws {
        let desktop = Desktop()
        desktop.decide = { _ in (.execute(self.click(), finishes: true), []) }
        let run = try desktop.engine(goal: "Click the fixture")
        let original = try #require(await offerReview(run))
        desktop.beforeDispatch = { [weak run] in
            await Task.yield()
            #expect(run?.pauseForUserTakeover() == true)
            throw SaysoError.staleTarget
        }

        #expect(await run.run(approving: original.id) == .paused)
        #expect(desktop.executed.isEmpty)
        #expect(await run.sessionState().actionCount == 0)
        desktop.beforeDispatch = {}
        #expect(run.resumeAfterUserTakeover())
        let fresh = try #require(await offerReview(run))
        #expect(fresh.id != original.id)
        #expect(await run.run(approving: original.id) == .unchanged)
        #expect(desktop.executed.isEmpty)
    }

    @Test func takeoverBeforeCalculatorClearDispatchKeepsClearFirstOnResume() async throws {
        let desktop = Desktop()
        let titles = ["Clear", "2", "Multiply", "3", "Equals"]
        let elements = titles.map { DesktopElement(id: $0, role: "AXButton", title: $0) }
        desktop.read = { [unowned desktop] in
            (Desktop.snapshot(elements: elements, observations: desktop.executed.count == 5 ? ["6"] : []),
             ControlTryNowPolicy.calculatorBundleIdentifier)
        }
        let run = try desktop.engine(goal: "open calculator and calculate 2 times 3")
        guard case let .review(originalClear) = await run.run() else {
            Issue.record("Expected an offer for Calculator Clear")
            return
        }
        #expect(originalClear.candidateTitle == "Clear")
        desktop.beforeDispatch = { [weak run] in
            await Task.yield()
            #expect(run?.pauseForUserTakeover() == true)
        }

        #expect(await run.run(approving: originalClear.id) == .paused)
        #expect(desktop.executed.isEmpty)
        #expect(await run.sessionState().actionCount == 0)
        desktop.beforeDispatch = {}
        #expect(run.resumeAfterUserTakeover())
        guard case let .review(freshClear) = await run.run() else {
            Issue.record("Expected a fresh Clear offer")
            return
        }
        #expect(freshClear.candidateTitle == "Clear")
        #expect(freshClear.id != originalClear.id)
        #expect(await run.run(approving: originalClear.id) == .unchanged)
        #expect(await run.run(approving: freshClear.id) == .finished(.completed, message: "Control completed: 6"))
        #expect(desktop.executed.map { $0.step.candidateTitle } == titles.map(Optional.some))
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

    @Test(arguments: [false, true])
    func ambiguousAXWriteStopsWithoutRetryOrReplan(takeover: Bool) async throws {
        let desktop = Desktop()
        let snapshot = Desktop.snapshot(elements: [.init(id: "fixture", role: "AXButton", title: "Send")])
        desktop.read = { (snapshot, nil) }
        let press = ControlPlanStep(action: .press(elementID: "fixture", expectedFingerprint: snapshot.fingerprint),
                                    confidence: 0.9, reason: "Press fixture", candidateTitle: "Continue")
        desktop.decide = { _ in (.execute(press, finishes: false), []) }
        var writes = 0
        let run = try desktop.engine(goal: "Press the fixture")
        desktop.afterExecute = { [weak run] in
            if takeover { #expect(run?.pauseForUserTakeover() == true) }
            try ControlAXMessaging.write(settingTimeout: true, rejection: "Visible control rejected click") {
                writes += 1
                return .cannotComplete
            }
        }
        let review = try #require(await offerReview(run))
        #expect(writes == 0)
        let message = ControlAXMessaging.WriteError.unconfirmed.localizedDescription
        #expect(await run.run(approving: review.id) == .finished(.failed, message: message))
        #expect(!run.resumeAfterUserTakeover())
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

        #expect(await store.entries().compactMap { $0.decision?.verdict } == [.confirm])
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
    var applications: [InstalledDesktopApplication] = []
    var requests: [ControlRunEngine.PlanRequest] = []
    var streamRequests = 0
    var hints: [String] = []
    var executed: [(step: ControlPlanStep, approved: Bool)] = []
    var audit: [ControlAuditEntry] = []
    var pauses: [Duration] = []
    var effect: ControlEffect = .observed
    var decide: ControlRunEngine.Planner = { _ in (.done, []) }
    var read: ControlRunEngine.Capture = { (Desktop.snapshot(), nil) }
    var beforeDispatch: @MainActor () async throws -> Void = {}
    var afterExecute: () async throws -> Void = {}

    static func snapshot(elements: [DesktopElement] = [], observations: [String] = []) -> DesktopSnapshot {
        .init(processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture window",
              focusedRole: "", focusedValue: "", isProtected: false, observations: observations, elements: elements)
    }

    func engine(
        goal: String, isTryNow: Bool = false, mode: ControlExecutionMode = .drive,
        requiresLocalReview: Bool = false, useStream: Bool = false, streamLines: [String] = [],
        audit store: ControlAuditStore? = nil
    ) throws -> ControlRunEngine {
        try .init(
            cycle: .init(goal: goal), installedApplications: applications, isTryNow: isTryNow, mode: mode,
            requiresLocalReview: requiresLocalReview,
            plan: { request in
                self.requests.append(request)
                return try await self.decide(request)
            },
            streamPlan: useStream ? { _ in
                self.streamRequests += 1
                return AsyncThrowingStream { continuation in
                    for line in streamLines { continuation.yield(line) }
                    continuation.finish()
                }
            } : nil,
            capture: { try self.read() },
            execute: { step, approved, checkDispatch in
                try await AXDesktopController.prepareForDispatch(checkDispatch: checkDispatch) {
                    try await self.beforeDispatch()
                }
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
            onGuideHint: { self.hints.append($0) },
            audit: store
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
