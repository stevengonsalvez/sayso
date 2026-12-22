import Foundation

/// One Control command, including any review or clarification that suspends it.
@MainActor
public final class ControlRunEngine {
    public struct PlanRequest: Sendable {
        public let goal: String
        public let snapshot: DesktopSnapshot
        public let recentActions: [JevCycleRecentAction]
        public let installedApplications: [InstalledDesktopApplication]
        public let previous: String?
        public let mode: ControlExecutionMode
    }

    public typealias PlanResult = (plan: JevCyclePlan, alternatives: [String])
    public typealias Planner = (PlanRequest) async throws -> PlanResult
    public typealias StreamPlanner = (PlanRequest) throws -> AsyncThrowingStream<String, Error>
    public typealias Capture = () throws -> (snapshot: DesktopSnapshot, bundleIdentifier: String?)
    public typealias DispatchCheck = @MainActor @Sendable () throws -> Void
    public typealias Execute = (ControlPlanStep, _ approved: Bool, DispatchCheck) async throws -> ControlAuditEntry

    struct DispatchInterrupted: Error {}

    public enum Outcome: Equatable, Sendable {
        case review(ControlPlanStep)
        case clarification(ControlClarificationAsked)
        case finished(ControlRunFinished.Outcome, message: String)
        case paused
        case unchanged
    }

    private var cycle: JevControlRunState
    private let installedApplications: [InstalledDesktopApplication]
    private let isTryNow: Bool
    private let mode: ControlExecutionMode
    private let requiresLocalReview: Bool
    private var previewsOnly: Bool { mode == .dryRun || mode == .guide }
    private let calculatorTask: CalculatorControlTask?
    private let session: ControlSession
    private let plan: Planner
    private let streamPlan: StreamPlanner?
    private struct StreamTarget: Equatable {
        let processIdentifier: Int32
        let bundleIdentifier: String?
        let applicationName: String
        let fingerprint: String

        init(_ snapshot: DesktopSnapshot, bundleIdentifier: String?) {
            processIdentifier = snapshot.processIdentifier
            self.bundleIdentifier = bundleIdentifier
            applicationName = snapshot.applicationName
            fingerprint = snapshot.fingerprint
        }
    }

    private var stream: (consumer: ControlPlanStream, target: StreamTarget)?
    private let capture: Capture
    private let isCalculatorFrontmost: () -> Bool
    private let execute: Execute
    private let pause: (Duration) async throws -> Void
    private let onStatus: (String) -> Void
    private let onPlanned: (String) -> Void
    private let onGuideHint: (String) throws -> Void
    private let audit: ControlAuditStore?
    private typealias GroundedPlan = (plan: JevCyclePlan, alternatives: [String], fingerprint: String?)
    private var plannerTask: Task<GroundedPlan, Error>?
    private var takeoverGeneration = 0
    private var pausedForTakeover = false
    private var started = false
    private var running = false
    private var terminal: Outcome?
    private var review: (
        step: ControlPlanStep, finishes: Bool, fingerprint: String?, isCalculatorCommand: Bool, instant: Bool
    )?
    private var clarification: ControlClarificationAsked?
    private var previous: String?
    private var hasAnsweredClarification = false
    private var waitCount = 0
    private var nextCalculatorCommandIndex = 0
    private var lastOpen: DesktopAction?

    public init(
        cycle: JevControlRunState,
        installedApplications: [InstalledDesktopApplication] = [],
        isTryNow: Bool = false,
        mode: ControlExecutionMode = .dryRun,
        requiresLocalReview: Bool = false,
        limits: ControlSessionLimits = .init(),
        plan: @escaping Planner,
        streamPlan: StreamPlanner? = nil,
        capture: @escaping Capture,
        isCalculatorFrontmost: @escaping () -> Bool = { false },
        execute: @escaping Execute,
        pause: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onStatus: @escaping (String) -> Void = { _ in },
        onPlanned: @escaping (String) -> Void = { _ in },
        onGuideHint: @escaping (String) throws -> Void = { _ in },
        audit: ControlAuditStore? = nil
    ) throws {
        self.cycle = cycle
        self.installedApplications = installedApplications
        self.isTryNow = isTryNow
        self.mode = mode
        self.requiresLocalReview = requiresLocalReview
        calculatorTask = try Self.validatedCalculatorTask(for: cycle, limits: limits)
        session = ControlSession(limits: limits)
        self.plan = plan
        self.streamPlan = streamPlan
        self.capture = capture
        self.isCalculatorFrontmost = isCalculatorFrontmost
        self.execute = execute
        self.pause = pause
        self.onStatus = onStatus
        self.onPlanned = onPlanned
        self.onGuideHint = onGuideHint
        self.audit = audit
    }

    public static func validatedCalculatorTask(
        for cycle: JevControlRunState, limits: ControlSessionLimits = .init()
    ) throws -> CalculatorControlTask? {
        let task = ControlPlanner.calculatorTask(from: cycle.goal)
        // Open + Clear + each key must fit before the final result capture.
        if let task, task.commands.count + 1 >= limits.maxActions {
            throw SaysoError.invalidAction("Calculator control supports shorter numbers. Nothing executed.")
        }
        return task
    }

    public var isAwaitingClarification: Bool { clarification != nil }
    public var usesModelStream: Bool { streamPlan != nil }

    public var pendingReviewID: UUID? { review?.step.id }

    /// Invalidate the offered action and close the old producer, including any buffered commands.
    @discardableResult
    public func pauseForUserTakeover() -> Bool {
        guard terminal == nil, !pausedForTakeover else { return false }
        pausedForTakeover = true
        takeoverGeneration += 1
        review = nil
        clarification = nil
        previous = nil
        hasAnsweredClarification = false
        plannerTask?.cancel()
        discardStream()
        return true
    }

    @discardableResult
    public func resumeAfterUserTakeover() -> Bool {
        guard terminal == nil, pausedForTakeover else { return false }
        pausedForTakeover = false
        return true
    }

    public func answerClarification(_ reply: String, now: Date = .now) throws -> Bool {
        guard !running, !pausedForTakeover, terminal == nil, let clarification,
              ControlClarification.isAnswer(reply, to: clarification.choices, askedAt: clarification.askedAt, now: now)
        else { return false }
        cycle = try JevControlRunState(
            goal: "\(cycle.goal). User clarification: \(reply.trimmingCharacters(in: .whitespacesAndNewlines))",
            recentActions: cycle.recentActions
        )
        self.clarification = nil
        hasAnsweredClarification = true
        return true
    }

    public func cancel(message: String = "Control command cancelled.") async -> Outcome {
        if let terminal { return terminal }
        let outcome = finish(.cancelled, message)
        plannerTask?.cancel()
        await session.cancel()
        return outcome
    }

    public func sessionState() async -> ControlSessionState { await session.currentState() }

    /// Resumes only the stored step when its ID matches the review the user approved.
    public func run(approving stepID: UUID? = nil) async -> Outcome {
        if let terminal { return terminal }
        if pausedForTakeover { return .paused }
        guard !running, clarification == nil, review?.step.id == stepID else { return .unchanged }
        running = true
        defer { running = false }
        var approved = review
        review = nil
        var actionWasDispatched = false
        do {
            try checkCancellation()
            if !started {
                await session.beginCommand()
                started = true
            }
            nextStep: while true {
                try checkCancellation()
                if pausedForTakeover { return .paused }
                let generation = takeoverGeneration
                var step: ControlPlanStep
                let finishes: Bool
                let isApproved: Bool
                var calculatorFingerprint: String?
                var reviewedFingerprint: String?
                var plannedFingerprint: String?
                var previewFingerprint: String?
                var isExplicitFolder = false
                var isInstant = false
                if let carried = approved {
                    step = carried.step
                    finishes = carried.finishes
                    approved = nil
                    isApproved = true
                    reviewedFingerprint = carried.fingerprint
                    isInstant = carried.instant
                    if carried.isCalculatorCommand { calculatorFingerprint = carried.fingerprint }
                } else {
                    isApproved = false
                    var (snapshot, bundleIdentifier) = try capture()
                    try checkCancellation()
                    guard generation == takeoverGeneration else { continue nextStep }
                    guard !snapshot.isProtected else { throw SaysoError.protectedTarget }
                    if let task = calculatorTask, bundleIdentifier == ControlTryNowPolicy.calculatorBundleIdentifier {
                        if nextCalculatorCommandIndex >= task.commands.count {
                            guard task.resultIsVisible(in: snapshot.observations) else {
                                throw SaysoError.invalidAction("Calculator did not show the expected result \(task.expectedResult).")
                            }
                            return await complete("Control completed: \(task.expectedResult)")
                        }
                        let command: String
                        if nextCalculatorCommandIndex == 0 {
                            // Calculator is already targeted; Clear takes the place of the opening command.
                            var attempts = 0
                            while ControlLoopPolicy.shouldWaitForCalculatorControls(
                                clearAvailable: Self.calculatorClearButton(in: snapshot) != nil,
                                attemptsMade: attempts
                            ) {
                                attempts += 1
                                try await pause(.milliseconds(ControlLoopPolicy.calculatorSettleDelayMilliseconds))
                                try checkCancellation()
                                guard generation == takeoverGeneration else { continue nextStep }
                                (snapshot, bundleIdentifier) = try capture()
                                try checkCancellation()
                                guard generation == takeoverGeneration else { continue nextStep }
                                guard !snapshot.isProtected else { throw SaysoError.protectedTarget }
                                guard bundleIdentifier == ControlTryNowPolicy.calculatorBundleIdentifier else {
                                    throw SaysoError.staleTarget
                                }
                            }
                            guard let clear = Self.calculatorClearButton(in: snapshot) else {
                                throw SaysoError.invalidAction("Calculator Clear control is unavailable.")
                            }
                            command = "click \(clear.title)"
                        } else {
                            command = task.commands[nextCalculatorCommandIndex]
                        }
                        step = try ControlPlanner.plan(
                            command: command, snapshot: snapshot, installedApplications: installedApplications
                        )
                        guard case .press = step.action else {
                            throw SaysoError.invalidAction("Calculator requires an accessible button.")
                        }
                        finishes = false
                        calculatorFingerprint = snapshot.fingerprint
                        planned("verified Calculator step")
                    } else if let folder = ControlLoopPolicy.explicitFolderCommand(cycle.goal) {
                        step = try ControlPlanner.plan(
                            command: folder, snapshot: snapshot, installedApplications: installedApplications
                        )
                        isExplicitFolder = true
                        finishes = false
                        planned(step.reason)
                    } else if !isTryNow, calculatorTask == nil,
                              let command = InstantControlCommand.match(cycle.goal, applications: installedApplications) {
                        let instantStep = try ControlPlanner.plan(
                            command: command, snapshot: snapshot, installedApplications: installedApplications
                        )
                        // Only this local command match can remove the named launch's review requirement.
                        if mode == .drive, !requiresLocalReview, InstantControlCommand.isTrustedCalculatorLaunch(
                            command: command, action: instantStep.action, applications: installedApplications
                        ) {
                            step = .init(action: instantStep.action, confidence: instantStep.confidence, reason: instantStep.reason)
                        } else {
                            step = instantStep
                        }
                        finishes = false
                        isInstant = true
                        planned(step.reason)
                    } else if cycle.goal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("drag "),
                              let drag = try? ControlPlanner.plan(command: cycle.goal, snapshot: snapshot) {
                        step = drag
                        finishes = true
                        planned(step.reason)
                    } else {
                        let result = try await planFresh(.init(
                            goal: cycle.goal, snapshot: snapshot, recentActions: cycle.recentActions,
                            installedApplications: installedApplications, previous: previous, mode: mode
                        ), bundleIdentifier: bundleIdentifier, generation: generation)
                        try checkCancellation()
                        guard let result, generation == takeoverGeneration else { continue nextStep }
                        switch result.plan {
                        case .done:
                            if isTryNow {
                                let (current, currentBundle) = try capture()
                                try checkCancellation()
                                guard generation == takeoverGeneration else { continue nextStep }
                                guard !current.isProtected, currentBundle == ControlTryNowPolicy.calculatorBundleIdentifier,
                                      isCalculatorFrontmost() else {
                                    throw SaysoError.invalidAction("Try now could not verify Calculator opened.")
                                }
                            }
                            switch mode {
                            case .dryRun, .guide: return await complete("No further action suggested.")
                            case .background, .drive: return await complete("Control completed")
                            }
                        case .blocked:
                            let planner = streamPlan == nil ? "Jev" : "The Control planner"
                            throw SaysoError.invalidAction("\(planner) could not find a safe next action.")
                        case .wait:
                            waitCount += 1
                            guard waitCount <= 2 else {
                                throw SaysoError.unavailable("The required control did not appear.")
                            }
                            cycle.record(action: "WAIT", result: "waited 0.4 seconds", screenChanged: false)
                            try await pause(.milliseconds(400))
                            continue
                        case let .execute(candidate, completesGoal):
                            plannedFingerprint = result.fingerprint
                            step = candidate
                            finishes = (completesGoal || isTryNow) && calculatorTask == nil
                        }
                        planned(step.reason)
                        try checkCancellation()
                        guard generation == takeoverGeneration else { continue nextStep }
                        let assessment = ControlPolicy.evaluate(step, snapshot: snapshot, bundleIdentifier: bundleIdentifier, mode: mode)
                        if assessment.verdict == .deny, assessment.rule != .lowConfidence,
                           let error = assessment.refusal(approved: false) {
                            await audit?.append(.init(step: step, decision: assessment))
                            try checkCancellation()
                            guard generation == takeoverGeneration else { continue nextStep }
                            throw error
                        }
                        let resolution = ControlLoopPolicy.lowConfidenceResolution(
                            confidence: step.confidence, hasAnsweredClarification: hasAnsweredClarification,
                            isTryNow: isTryNow, hasAlternatives: !result.alternatives.isEmpty
                        )
                        hasAnsweredClarification = false
                        switch resolution {
                        case .proceed:
                            break
                        case .refuse:
                            await audit?.append(.init(step: step, decision: assessment))
                            try checkCancellation()
                            guard generation == takeoverGeneration else { continue nextStep }
                            throw SaysoError.invalidAction("Jev was not confident enough to act.")
                        case .askClarification:
                            let choices = result.alternatives
                            let question = "Which one: \(choices.joined(separator: ", "))?"
                            let pending = ControlClarificationAsked(question: question, choices: choices, askedAt: .now)
                            previous = question
                            clarification = pending
                            return .clarification(pending)
                        }
                        if isTryNow, !ControlTryNowPolicy.canApprove(step) {
                            throw SaysoError.invalidAction("Try now refused an unexpected planner action.")
                        }
                    }
                    if previewsOnly { previewFingerprint = plannedFingerprint ?? snapshot.fingerprint }
                }
                try checkCancellation()
                guard generation == takeoverGeneration else { continue nextStep }
                let (current, bundleIdentifier) = try capture()
                try checkCancellation()
                guard generation == takeoverGeneration else { continue nextStep }
                try checkCancellation()
                if requiresLocalReview && !step.requiresConfirmation {
                    step = ControlPlanStep(id: step.id, action: step.action, confidence: step.confidence,
                        reason: step.reason, planningSource: step.planningSource,
                        candidateTitle: step.candidateTitle, requiresConfirmation: true)
                }
                let assessment = ControlPolicy.evaluate(step, snapshot: current, bundleIdentifier: bundleIdentifier, mode: mode)
                if assessment.verdict == .deny, let error = assessment.refusal(approved: isApproved) {
                    await audit?.append(.init(step: step, decision: assessment))
                    try checkCancellation()
                    guard generation == takeoverGeneration else { continue nextStep }
                    throw error
                }
                if let boundFingerprint = reviewedFingerprint ?? plannedFingerprint,
                   current.fingerprint != boundFingerprint {
                    throw SaysoError.staleTarget
                }
                if step.planningSource == .model, let stream,
                   StreamTarget(current, bundleIdentifier: bundleIdentifier) != stream.target {
                    throw SaysoError.staleTarget
                }
                if let calculatorFingerprint {
                    guard current.fingerprint == calculatorFingerprint,
                          bundleIdentifier == ControlTryNowPolicy.calculatorBundleIdentifier else {
                        throw SaysoError.staleTarget
                    }
                }
                if !mode.allowsDispatch(for: step.action) {
                    switch mode {
                    case .dryRun, .guide:
                        guard current.fingerprint == previewFingerprint else { throw SaysoError.staleTarget }
                        let instruction = ControlActionPreview.instruction(
                            for: step.action, snapshot: current, applications: installedApplications
                        )
                        if mode == .guide { try onGuideHint(instruction) }
                        onPlanned(instruction)
                        return await complete("\(mode.title): \(instruction)")
                    case .background, .drive:
                        throw SaysoError.invalidAction("Action unavailable in \(mode.title) mode.")
                    }
                }
                if assessment.verdict == .confirm, !isApproved {
                    await audit?.append(.init(step: step, decision: assessment))
                    try checkCancellation()
                    guard generation == takeoverGeneration else { continue nextStep }
                    let fingerprint = plannedFingerprint ?? (ControlPolicy.requiresActiveTarget(for: step.action)
                        ? current.fingerprint : nil)
                    let reason: String
                    switch step.action {
                    case .drag:
                        reason = "Moves the pointer. " + step.reason
                    case .clickAt:
                        reason = "May move the pointer. " + step.reason
                    default:
                        reason = step.reason
                    }
                    let offered = ControlPlanStep(
                        action: step.action, confidence: step.confidence, reason: reason,
                        planningSource: step.planningSource, candidateTitle: step.candidateTitle,
                        requiresConfirmation: step.requiresConfirmation
                    )
                    review = (offered, finishes, fingerprint, calculatorFingerprint != nil, isInstant)
                    return .review(offered)
                }
                // Charge skipped duplicate requests to both budgets so a looping planner cannot run indefinitely.
                if lastOpen == step.action {
                    cycle.record(action: step.reason, result: "Skipped duplicate open", screenChanged: false)
                    let result = ControlOutcome.result(for: step.action, effect: .notObserved)
                    let state = await session.record(.noEffectObserved)
                    try checkCancellation()
                    if !state.canRunAction { return stopped(result, state: state) }
                    if generation == takeoverGeneration { onStatus(result) }
                    continue
                }
                actionWasDispatched = true
                let checkDispatch: DispatchCheck = { [self] in
                    try checkCancellation()
                    guard generation == takeoverGeneration else { throw DispatchInterrupted() }
                }
                let entry: ControlAuditEntry
                do {
                    try checkDispatch()
                    entry = try await execute(step, isApproved, checkDispatch)
                } catch is DispatchInterrupted {
                    actionWasDispatched = false
                    continue nextStep
                }
                try checkCancellation()
                if calculatorFingerprint != nil { nextCalculatorCommandIndex += 1 }
                switch step.action {
                case .open, .openFolder, .activate, .activateApplication:
                    lastOpen = entry.effect == .notObserved ? nil : step.action
                default:
                    lastOpen = nil
                }
                cycle.record(action: step.reason, result: entry.result, screenChanged: entry.effect == .observed)
                waitCount = 0
                let updated = await session.record(.init(entry.effect))
                actionWasDispatched = false
                try checkCancellation()
                guard updated.canRunAction else { return stopped(entry.result, state: updated) }
                if generation == takeoverGeneration { onStatus(entry.result) }
                if entry.executionMethod.deliveryIsUncertain {
                    await session.fail()
                    return finish(.failed, "Action delivery unconfirmed.")
                }
                if case .drag = step.action, entry.effect == .unknown || entry.effect == .notObserved {
                    await session.fail()
                    return finish(.failed, "Drag sent. Effect unconfirmed.")
                }
                if isTryNow, entry.effect == .unknown || entry.effect == .notObserved {
                    await session.fail()
                    return finish(.failed, "App launch could not be verified.")
                }
                if isInstant, entry.effect == .unknown || entry.effect == .notObserved {
                    if case .activateApplication = step.action {
                        await session.fail()
                        return finish(.failed, "App launch could not be verified.")
                    }
                    return await complete("Action sent; effect not verified.")
                }
                if ControlCycleCompletion.shouldComplete(after: step.action, effect: entry.effect, goal: cycle.goal)
                    || ControlLoopPolicy.completesRun(after: step.action, explicitFolderStep: isExplicitFolder)
                    || isInstant
                    || finishes && (entry.effect == .observed || entry.effect == .alreadySatisfied) {
                    return await complete("Control completed")
                }
            }
        } catch is CancellationError {
            return await cancel()
        } catch {
            if Task.isCancelled || terminal != nil { return await cancel() }
            if actionWasDispatched { await session.record(.actionFailed) }
            await session.fail()
            return finish(.failed, error.localizedDescription)
        }
    }

    private func planFresh(
        _ request: PlanRequest, bundleIdentifier: String?, generation: Int
    ) async throws -> GroundedPlan? {
        let task = Task {
            try Task.checkCancellation()
            return try await nextPlan(request, bundleIdentifier: bundleIdentifier)
        }
        plannerTask = task
        defer { plannerTask = nil }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            if generation != takeoverGeneration { return nil }
            throw error
        }
    }

    private func nextPlan(_ request: PlanRequest, bundleIdentifier: String?) async throws -> GroundedPlan {
        guard let streamPlan else {
            let result = try await plan(request)
            return (result.plan, result.alternatives, nil)
        }
        do {
            return (try await nextStreamStep(request, bundleIdentifier: bundleIdentifier, streamPlan), [], request.snapshot.fingerprint)
        } catch is ControlPlanStream.EndOfTurn {
            try checkCancellation()
            discardStream()
            let (fresh, freshBundleIdentifier) = try capture()
            try checkCancellation()
            let updated = PlanRequest(
                goal: request.goal, snapshot: fresh, recentActions: cycle.recentActions,
                installedApplications: request.installedApplications, previous: request.previous, mode: request.mode
            )
            do {
                return (try await nextStreamStep(updated, bundleIdentifier: freshBundleIdentifier, streamPlan), [], fresh.fingerprint)
            } catch is ControlPlanStream.EndOfTurn {
                throw SaysoError.staleTarget
            }
        }
    }

    private func nextStreamStep(
        _ request: PlanRequest, bundleIdentifier: String?, _ streamPlan: StreamPlanner
    ) async throws -> JevCyclePlan {
        try checkCancellation()
        guard !request.snapshot.isProtected else { throw SaysoError.protectedTarget }
        let target = StreamTarget(request.snapshot, bundleIdentifier: bundleIdentifier)
        let consumer: ControlPlanStream
        if let stream, stream.target == target {
            consumer = stream.consumer
        } else {
            discardStream()
            consumer = ControlPlanStream(lines: try streamPlan(request), mode: request.mode)
            stream = (consumer, target)
        }
        return try await consumer.next(
            snapshot: request.snapshot, installedApplications: request.installedApplications
        ) {
            let (current, currentBundleIdentifier) = try capture()
            try checkCancellation()
            guard !current.isProtected else { throw SaysoError.protectedTarget }
            guard StreamTarget(current, bundleIdentifier: currentBundleIdentifier) == target else {
                throw ControlPlanStream.EndOfTurn.targetChanged
            }
            return current
        }
    }

    private func discardStream() {
        stream?.consumer.stop()
        stream = nil
    }

    private static func calculatorClearButton(in snapshot: DesktopSnapshot) -> DesktopElement? {
        snapshot.elements.first { ["All Clear", "Clear"].contains($0.title) && $0.supportsPress }
    }

    private func checkCancellation() throws {
        if terminal != nil { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func planned(_ reason: String) {
        guard !previewsOnly else { return }
        onStatus("Planned: \(reason)")
        onPlanned(reason)
    }

    private func stopped(_ message: String, state: ControlSessionState) -> Outcome {
        finish(.failed, "\(message), \(state.result?.rawValue ?? "stopped")")
    }

    private func complete(_ message: String) async -> Outcome {
        let state = await session.complete()
        return state.result == .completed ? finish(.completed, message) : finish(.failed, "Control stopped")
    }

    private func finish(_ result: ControlRunFinished.Outcome, _ message: String) -> Outcome {
        if let terminal { return terminal }
        let outcome = Outcome.finished(result, message: message)
        terminal = outcome
        discardStream()
        review = nil
        clarification = nil
        return outcome
    }
}
