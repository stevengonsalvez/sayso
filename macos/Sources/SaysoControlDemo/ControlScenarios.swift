import Foundation
import SaysoCore

// Test process inspired by Freefall (MIT), see macos/LICENSES.md.
public enum ControlScenario: String, CaseIterable, Codable, Sendable {
    case happy, deny, cancel, takeover, clarification
    case doubleEscape = "double-escape"
    case appSwitch = "app-switch"
    case staleElement = "stale-element"
}

@MainActor
public enum ControlScenarios {
    public struct Surface {
        public let bundleIdentifier: String
        public let pressTitle: String
        public let initialObservation: String
        public let effectObservation: String

        public init(bundleIdentifier: String, pressTitle: String, initialObservation: String, effectObservation: String) {
            self.bundleIdentifier = bundleIdentifier
            self.pressTitle = pressTitle
            self.initialObservation = initialObservation
            self.effectObservation = effectObservation
        }
    }

    public struct Report: Codable {
        public let scenario: ControlScenario
        public let terminal: String
        public let message: String
        public let effects: [String]
        public let dispatchCount: Int
        public let cancelledDispatchRejected: Bool
        public let primaryBundle: String
        public let secondaryBundle: String
        public let elapsedMilliseconds: Int64
    }

    @MainActor
    public final class FailureEvidence {
        public enum Stage: String, Encodable {
            case permissions, setup, secondaryReadiness, primaryReadiness, beforeScreenshot, scenario, afterScreenshot, report
        }

        public var stage: Stage = .permissions
        private let scenario: ControlScenario
        private var dispatchCount = 0
        private var verifiedEffectCount = 0

        public init(scenario: ControlScenario) {
            self.scenario = scenario
        }

        fileprivate func record(dispatchCount: Int, verifiedEffectCount: Int) {
            self.dispatchCount = dispatchCount
            self.verifiedEffectCount = verifiedEffectCount
        }

        public func write(error: Error, to directory: URL) throws -> String {
            let code = switch error {
            case SaysoError.permissionDenied: "permissionDenied"
            case SaysoError.unavailable("Physical double Escape was not observed"): "physicalEscapeNotObserved"
            case SaysoError.unavailable: "unavailable"
            case SaysoError.protectedTarget: "protectedTarget"
            case SaysoError.staleTarget: "staleTarget"
            case SaysoError.invalidAction: "invalidAction"
            case is CancellationError: "cancelled"
            default: "unexpectedError"
            }
            let effects = ["primaryStaged", "secondaryActivated", "secondaryPressObserved", "primaryActivated",
                           scenario == .clarification ? "primaryAlternateObserved" : "primaryFinishObserved"]
            let record = Record(scenario: scenario, stage: stage, errorCode: code, dispatchCount: dispatchCount,
                                verifiedEffects: Array(effects.prefix(verifiedEffectCount)))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(record).write(to: directory.appendingPathComponent("failure.json"), options: .withoutOverwriting)
            return code
        }

        private struct Record: Encodable {
            let scenario: ControlScenario
            let outcome = "failed"
            let stage: Stage
            let errorCode: String
            let dispatchCount: Int
            let verifiedEffects: [String]
        }
    }

    public static let firstButton = "Stage scenario"
    public static let finalButton = "Finish scenario"
    public static let alternateButton = "Finish alternate"
    public static let finalObservation = "Scenario result: finished"
    public static let alternateObservation = "Scenario result: alternate"
    public static let choices = ["1: Finish scenario", "2: Finish alternate"]

    public nonisolated static func calculatorScenarioDisplay(_ observation: String) -> String? {
        let scalars = observation.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069: false
            default: true
            }
        }
        let display = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        return display == "0" || display == "7" ? display : nil
    }

    public typealias Read = (String) throws -> [String]
    public typealias Decide = (String, [String]) async throws -> String
    public typealias Escape = (ControlRunEngine) async throws -> ControlRunEngine.Outcome

    public static func run(
        _ scenario: ControlScenario,
        primary: Surface,
        secondary: Surface,
        capture: @escaping ControlRunEngine.Capture,
        read: @escaping Read,
        execute: @escaping ControlRunEngine.Execute,
        decide: Decide,
        switchApp: () async throws -> Void,
        replaceElement: () async throws -> Void,
        doubleEscape: @escaping Escape,
        failureEvidence: FailureEvidence? = nil
    ) async throws -> Report {
        let started = ContinuousClock.now
        try require(primary.bundleIdentifier != secondary.bundleIdentifier, "Scenario needs two distinct app identities")
        try require(try capture().bundleIdentifier == primary.bundleIdentifier, "Primary app is not active")
        for surface in [primary, secondary] {
            let observations = try read(surface.bundleIdentifier)
            try require(observations.contains(surface.initialObservation) && !observations.contains(surface.effectObservation),
                        "App is not fresh: \(surface.bundleIdentifier)")
        }

        let titles = [primary.pressTitle, "Activate second app", secondary.pressTitle, "Return to primary app"]
        let targetBundles = [primary.bundleIdentifier, primary.bundleIdentifier,
                             secondary.bundleIdentifier, secondary.bundleIdentifier]
        var effects: [String] = []
        var dispatchCount = 0
        var cancelledDispatchRejected = false
        var escapeError: Error?
        let interruptsDispatch = scenario == .cancel || scenario == .doubleEscape
        weak var currentEngine: ControlRunEngine?
        let engine = try ControlRunEngine(
            cycle: JevControlRunState(goal: "Run the offline desktop sequence"), mode: .drive,
            plan: { request in
                let index = dispatchCount
                guard index < 5 else { return (.done, []) }
                let final = index == 4
                let clarified = request.goal.contains("User clarification: 2")
                let title = final ? (clarified ? alternateButton : finalButton) : titles[index]
                let target = final ? primary.bundleIdentifier : targetBundles[index]
                try require(try capture().bundleIdentifier == target, "Unexpected planning app for \(title)")
                let action: DesktopAction
                switch index {
                case 1: action = .activate(bundleIdentifier: secondary.bundleIdentifier)
                case 3: action = .activate(bundleIdentifier: primary.bundleIdentifier)
                default:
                    let candidates = request.snapshot.elements.filter { $0.title == title && $0.supportsPress }
                    try require(candidates.count == 1, "Missing or ambiguous accessible button \(title)")
                    action = .press(elementID: candidates[0].id, expectedFingerprint: request.snapshot.fingerprint)
                }
                let needsAnswer = final && scenario == .clarification && !clarified
                return (.execute(.init(
                    action: action, confidence: needsAnswer ? 0.40 : 0.99, reason: title,
                    candidateTitle: title, requiresConfirmation: true
                ), finishes: false), needsAnswer ? choices : [])
            },
            capture: capture,
            execute: { step, approved, checkDispatch in
                try require(approved, "Engine dispatched without explicit approval")
                try require(dispatchCount < 5, "Unexpected extra dispatch")
                let observed: String
                switch dispatchCount {
                case 0: observed = primary.effectObservation
                case 1: observed = "Activated second app"
                case 2: observed = secondary.effectObservation
                case 3: observed = "Returned to primary app"
                default: observed = scenario == .clarification ? alternateObservation : finalObservation
                }
                let pressedBundle: String? = switch dispatchCount {
                case 0, 4: primary.bundleIdentifier
                case 2: secondary.bundleIdentifier
                default: nil
                }
                if let pressedBundle {
                    try require(try !read(pressedBundle).contains(observed), "Effect preceded dispatch: \(observed)")
                }
                let interruption = interruptsDispatch && dispatchCount == 4
                if interruption, let currentEngine {
                    if scenario == .cancel {
                        _ = await currentEngine.cancel(message: "Scenario cancelled before dispatch.")
                    } else {
                        do {
                            guard case .finished(.cancelled, _) = try await doubleEscape(currentEngine) else {
                                throw SaysoError.invalidAction("Double Escape did not cancel the in-flight command")
                            }
                        } catch {
                            // A terminal cancellation takes precedence over executor errors in the engine.
                            escapeError = error
                            throw error
                        }
                    }
                }
                let entry = try await execute(step, approved) {
                    do { try checkDispatch() }
                    catch {
                        if interruption { cancelledDispatchRejected = true }
                        throw error
                    }
                }
                dispatchCount += 1
                failureEvidence?.record(dispatchCount: dispatchCount, verifiedEffectCount: effects.count)
                if let pressedBundle {
                    try require(try read(pressedBundle).contains(observed), "Unverified effect: \(observed)")
                } else {
                    let target = dispatchCount == 2 ? secondary.bundleIdentifier : primary.bundleIdentifier
                    try require(try capture().bundleIdentifier == target, "Activation was not observed: \(observed)")
                }
                effects.append(observed)
                failureEvidence?.record(dispatchCount: dispatchCount, verifiedEffectCount: effects.count)
                return entry
            }
        )
        currentEngine = engine

        func review(_ outcome: ControlRunEngine.Outcome, title: String) throws -> ControlPlanStep {
            guard case let .review(step) = outcome, step.candidateTitle == title else {
                throw SaysoError.invalidAction("Expected review for \(title): \(outcome)")
            }
            return step
        }

        func answer(_ title: String, expecting expected: String) async throws -> String {
            let reply = try await decide(title, [expected])
            guard reply == expected else {
                _ = await engine.cancel()
                throw SaysoError.invalidAction("Scenario stopped at \(title) without \(expected)")
            }
            return reply
        }

        func approve(_ step: ControlPlanStep) async throws -> ControlRunEngine.Outcome {
            _ = try await answer(step.candidateTitle ?? "", expecting: "approve")
            return await engine.run(approving: step.id)
        }

        var outcome = await engine.run()
        for title in titles {
            outcome = try await approve(review(outcome, title: title))
        }
        try require(dispatchCount == 4 && effects.count == 4, "Four independently observed actions required before checkpoint")
        try require(try read(primary.bundleIdentifier).contains(primary.effectObservation), "Primary checkpoint missing")
        try require(try read(secondary.bundleIdentifier).contains(secondary.effectObservation), "Secondary checkpoint missing")

        let expected: ControlRunFinished.Outcome
        let expectedCount: Int
        if scenario == .clarification {
            guard case let .clarification(card) = outcome, card.choices == choices else {
                throw SaysoError.invalidAction("Expected two-choice clarification")
            }
            let waiting = await engine.run()
            try require(waiting == .unchanged && dispatchCount == 4, "Clarification must suspend dispatch")
            try require(try !engine.answerClarification("approve"), "Unrelated reply passed clarification")
            let reply = try await answer(card.question, expecting: "2")
            try require(reply == "2" && (try engine.answerClarification(reply)), "Clarification reply rejected")
            outcome = try await approve(review(await engine.run(), title: alternateButton))
            expected = .completed
            expectedCount = 5
        } else {
            let pending = try review(outcome, title: finalButton)
            switch scenario {
            case .happy:
                outcome = try await approve(pending)
                expected = .completed
                expectedCount = 5
            case .deny:
                _ = try await answer(finalButton, expecting: "deny")
                outcome = await engine.cancel(message: "Scenario approval denied.")
                expected = .cancelled
                expectedCount = 4
            case .cancel, .doubleEscape:
                outcome = try await approve(pending)
                if let escapeError { throw escapeError }
                expected = .cancelled
                expectedCount = 4
            case .takeover:
                _ = try await answer(finalButton, expecting: "takeover")
                try require(engine.pauseForUserTakeover(), "Takeover did not pause the run")
                let paused = await engine.run(approving: pending.id)
                try require(paused == .paused && dispatchCount == 4, "Takeover permitted old approval")
                try require(engine.resumeAfterUserTakeover(), "Run did not resume from takeover")
                let rejected = await engine.run(approving: pending.id)
                try require(rejected == .unchanged && dispatchCount == 4, "Old approval worked after resume")
                let fresh = try review(await engine.run(), title: finalButton)
                try require(fresh.id != pending.id, "Resumed review reused the original approval ID")
                outcome = try await approve(fresh)
                expected = .completed
                expectedCount = 5
            case .appSwitch, .staleElement:
                if scenario == .appSwitch { try await switchApp() } else { try await replaceElement() }
                outcome = try await approve(pending)
                expected = .failed
                expectedCount = 4
            case .clarification:
                throw SaysoError.invalidAction("Clarification was not handled")
            }
            let repeated = await engine.run(approving: pending.id)
            try require(repeated == outcome, "Terminal run accepted a repeated approval")
        }

        guard case let .finished(terminal, message) = outcome, terminal == expected else {
            throw SaysoError.invalidAction("Unexpected terminal outcome: \(outcome)")
        }
        if scenario == .appSwitch || scenario == .staleElement {
            try require(message == SaysoError.staleTarget.localizedDescription, "Expected stale target failure")
        }
        try require(!interruptsDispatch || cancelledDispatchRejected, "Executor did not reject the cancelled dispatch")
        let session = await engine.sessionState()
        try require(session.phase == .finished && session.result?.rawValue == String(describing: terminal),
                    "Engine session did not reach the reported terminal state")
        try require(session.actionCount == expectedCount && dispatchCount == expectedCount && effects.count == expectedCount,
                    "Wrong action, dispatch or effect count")
        let primaryFinal = try read(primary.bundleIdentifier)
        let secondaryFinal = try read(secondary.bundleIdentifier)
        try require(secondaryFinal.contains(secondary.effectObservation), "Second app effect did not persist")
        let expectedObservation = expectedCount == 4 ? primary.effectObservation :
            (scenario == .clarification ? alternateObservation : finalObservation)
        try require(primaryFinal.contains(expectedObservation), "Primary app final state is incorrect")
        for unwanted in [finalObservation, alternateObservation] where unwanted != expectedObservation {
            try require(!primaryFinal.contains(unwanted), "Prohibited effect: \(unwanted)")
        }
        let elapsed = started.duration(to: .now).components
        return .init(scenario: scenario, terminal: String(describing: terminal), message: message, effects: effects,
                     dispatchCount: dispatchCount, cancelledDispatchRejected: cancelledDispatchRejected,
                     primaryBundle: primary.bundleIdentifier,
                     secondaryBundle: secondary.bundleIdentifier,
                     elapsedMilliseconds: elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw SaysoError.invalidAction(message) }
    }
}
