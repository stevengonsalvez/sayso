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
        public let primaryBundle: String
        public let secondaryBundle: String
        public let elapsedMilliseconds: Int64
    }

    public static let firstButton = "Stage scenario"
    public static let finalButton = "Finish scenario"
    public static let alternateButton = "Finish alternate"
    public static let finalObservation = "Scenario result: finished"
    public static let alternateObservation = "Scenario result: alternate"
    public static let choices = ["1: Finish scenario", "2: Finish alternate"]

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
        doubleEscape: @escaping Escape
    ) async throws -> Report {
        let started = ContinuousClock.now
        try require(primary.bundleIdentifier != secondary.bundleIdentifier, "Scenario needs two distinct app identities")
        try require(try capture().bundleIdentifier == primary.bundleIdentifier, "Primary app is not active")
        try require(try read(primary.bundleIdentifier).contains(primary.initialObservation), "Primary fixture is not fresh")
        try require(try read(secondary.bundleIdentifier).contains(secondary.initialObservation), "Second app is not fresh")

        let titles = [primary.pressTitle, "Activate second app", secondary.pressTitle, "Return to primary app"]
        let targetBundles = [primary.bundleIdentifier, primary.bundleIdentifier,
                             secondary.bundleIdentifier, secondary.bundleIdentifier]
        var effects: [String] = []
        var dispatchCount = 0
        var cancelAtDispatch = false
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
                if cancelAtDispatch, let currentEngine {
                    _ = await currentEngine.cancel(message: "Scenario cancelled before dispatch.")
                }
                if scenario == .doubleEscape, dispatchCount == 4, let currentEngine {
                    guard case .finished(.cancelled, _) = try await doubleEscape(currentEngine) else {
                        throw SaysoError.invalidAction("Double Escape did not cancel the in-flight command")
                    }
                }
                try checkDispatch()
                let entry = try await execute(step, approved, checkDispatch)
                dispatchCount += 1
                let observed: String
                switch dispatchCount {
                case 1: observed = primary.effectObservation
                case 2:
                    try require(try capture().bundleIdentifier == secondary.bundleIdentifier, "Second app did not become active")
                    observed = "Activated second app"
                case 3: observed = secondary.effectObservation
                case 4:
                    try require(try capture().bundleIdentifier == primary.bundleIdentifier, "Primary app did not become active")
                    observed = "Returned to primary app"
                case 5: observed = scenario == .clarification ? alternateObservation : finalObservation
                default: throw SaysoError.invalidAction("Unexpected extra dispatch")
                }
                if [1, 3, 5].contains(dispatchCount) {
                    let bundle = dispatchCount == 3 ? secondary.bundleIdentifier : primary.bundleIdentifier
                    try require(try read(bundle).contains(observed), "Unverified effect: \(observed)")
                }
                effects.append(observed)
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
            case .cancel:
                cancelAtDispatch = true
                outcome = try await approve(pending)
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
            case .doubleEscape:
                outcome = try await approve(pending)
                expected = .cancelled
                expectedCount = 4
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
                     dispatchCount: dispatchCount, primaryBundle: primary.bundleIdentifier,
                     secondaryBundle: secondary.bundleIdentifier,
                     elapsedMilliseconds: elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw SaysoError.invalidAction(message) }
    }
}
