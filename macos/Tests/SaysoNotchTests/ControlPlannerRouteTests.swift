import Foundation
import Testing
@testable import SaysoNotch
import SaysoCore

@MainActor
struct ControlPlannerRouteTests {
    @Test func tryNowUsesSelectedPlannerAndRejectsOtherActions() async throws {
        let desktop = Desktop()
        var starts = 0
        let route = SaysoAppModel.controlStreamPlanner(for: try ControlPlannerModel(parsing: "ollama:fixture"),
            settings: { .init() }) { _, _ in
            starts += 1
            return Self.lines(Self.scroll)
        }
        let engine = try ControlRunEngine(cycle: .init(goal: "Open Calculator"), isTryNow: true,
            plan: { _ in Issue.record("Unexpected Jev fallback"); return (.blocked, []) },
            streamPlan: route, capture: { (desktop.snapshot, nil) },
            execute: { step, _, _ in
                desktop.executed.append(step)
                return .init(step: step, effect: .observed, result: "Fixture action")
            })
        #expect(await engine.run() == .finished(.failed, message: SaysoError.invalidAction("Try now refused an unexpected planner action.").localizedDescription))
        #expect(starts == 1)
        #expect(desktop.executed.isEmpty)
    }

    @Test(arguments: [ControlEffect.observed, .alreadySatisfied])
    func tryNowSelectedPlannerStillRequiresCalculatorReview(effect: ControlEffect) async throws {
        let desktop = Desktop()
        let calculator = InstalledDesktopApplication(name: "Calculator", bundleIdentifier: "com.apple.calculator",
            applicationURL: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        var starts = 0
        var targetChanged = false
        let route = SaysoAppModel.controlStreamPlanner(for: try ControlPlannerModel(parsing: "ollama:fixture"),
            settings: { .init() }) { _, _ in
            starts += 1
            return starts == 1 ? Self.lines(#"{"command":"open Calculator","confidence":0.99}"#, Self.done)
                : Self.lines(Self.scroll)
        }
        let engine = try ControlRunEngine(cycle: .init(goal: "Open Calculator"), installedApplications: [calculator],
            isTryNow: true, mode: .drive, plan: { _ in Issue.record("Unexpected Jev fallback"); return (.blocked, []) },
            streamPlan: route, capture: { (desktop.snapshot, targetChanged ? "com.apple.calculator" : nil) },
            execute: { step, _, checkDispatch in
                try checkDispatch()
                desktop.executed.append(step)
                targetChanged = true
                return .init(step: step, effect: effect, result: "Fixture action")
            })
        guard case let .review(step) = await engine.run() else {
            Issue.record("Expected Calculator review")
            return
        }
        #expect(desktop.executed.isEmpty)
        #expect(await engine.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.count == 1)
        #expect(starts == 1)
    }

    @Test(arguments: [ControlEffect.notObserved, .unknown])
    func tryNowFailsWhenCalculatorLaunchIsUnverified(effect: ControlEffect) async throws {
        let desktop = Desktop()
        let calculator = InstalledDesktopApplication(name: "Calculator", bundleIdentifier: "com.apple.calculator",
            applicationURL: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        var starts = 0
        let route = SaysoAppModel.controlStreamPlanner(for: try ControlPlannerModel(parsing: "ollama:fixture"),
            settings: { .init() }) { _, _ in
            starts += 1
            return Self.lines(#"{"command":"open Calculator","confidence":0.99}"#, Self.done)
        }
        let engine = try ControlRunEngine(cycle: .init(goal: "Open Calculator"), installedApplications: [calculator],
            isTryNow: true, mode: .drive, plan: { _ in Issue.record("Unexpected Jev fallback"); return (.blocked, []) },
            streamPlan: route, capture: { (desktop.snapshot, nil) },
            execute: { step, _, checkDispatch in
                try checkDispatch()
                desktop.executed.append(step)
                return .init(step: step, effect: effect, result: "Unverified launch")
            })
        guard case let .review(step) = await engine.run() else {
            Issue.record("Expected Calculator review")
            return
        }
        #expect(await engine.run(approving: step.id) == .finished(.failed, message: "App launch could not be verified."))
        #expect(desktop.executed.count == 1)
        #expect(starts == 1)
    }

    @Test func tryNowRejectsDoneWithoutVerifiedLaunch() async throws {
        let desktop = Desktop()
        let route = SaysoAppModel.controlStreamPlanner(for: try ControlPlannerModel(parsing: "ollama:fixture"),
            settings: { .init() }) { _, _ in Self.lines(Self.done) }
        let engine = try ControlRunEngine(cycle: .init(goal: "Open Calculator"), isTryNow: true, mode: .drive,
            plan: { _ in Issue.record("Unexpected Jev fallback"); return (.blocked, []) },
            streamPlan: route, capture: { (desktop.snapshot, nil) },
            execute: { step, _, _ in
                desktop.executed.append(step)
                return .init(step: step, effect: .observed, result: "Fixture action")
            })
        #expect(await engine.run() == .finished(.failed, message: SaysoError.invalidAction("Try now could not verify Calculator opened.").localizedDescription))
        #expect(desktop.executed.isEmpty)
    }

    @Test(arguments: [ControlExecutionMode.drive, .dryRun, .guide])
    func tryNowAcceptsDoneOnlyForVerifiedFrontmostCalculator(mode: ControlExecutionMode) async throws {
        let desktop = Desktop()
        let route = SaysoAppModel.controlStreamPlanner(for: try ControlPlannerModel(parsing: "ollama:fixture"),
            settings: { .init() }) { _, _ in Self.lines(Self.done) }
        for (bundle, frontmost, accepted) in [("com.apple.calculator", true, true),
                                               ("com.apple.calculator", false, false),
                                               ("fixture.other", true, false)] {
            let engine = try ControlRunEngine(cycle: .init(goal: "Open Calculator"), isTryNow: true, mode: mode,
                plan: { _ in Issue.record("Unexpected Jev fallback"); return (.blocked, []) },
                streamPlan: route, capture: { (desktop.snapshot, bundle) },
                isCalculatorFrontmost: { frontmost },
                execute: { step, _, _ in
                    desktop.executed.append(step)
                    return .init(step: step, effect: .observed, result: "Fixture action")
                })
            let expected: ControlRunEngine.Outcome = accepted
                ? .finished(.completed, message: mode == .drive ? "Control completed" : "No further action suggested.")
                : .finished(.failed, message: SaysoError.invalidAction("Try now could not verify Calculator opened.").localizedDescription)
            #expect(await engine.run() == expected)
            #expect(desktop.executed.isEmpty)
        }
    }

    @Test func staleCaptureAtAppRouteCannotDispatch() async throws {
        let desktop = Desktop()
        var starts = 0
        let engine = try desktop.engine { _ in
            starts += 1
            desktop.elementID = "new-fixture-\(starts)"
            return Self.lines(Self.scroll, Self.done)
        }
        #expect(await engine.run() == .finished(.failed, message: "Target changed. Sayso did not act."))
        #expect(starts == 2)
        #expect(desktop.executed.isEmpty)
    }

    @Test func cancellingAppRouteDiscardsAlreadyBufferedActions() async throws {
        let desktop = Desktop()
        desktop.onExecute = { withUnsafeCurrentTask { $0?.cancel() } }
        let engine = try desktop.engine { _ in
            Self.lines(Self.scroll, Self.scroll, Self.done)
        }
        let run = Task {
            await engine.run() == .finished(.cancelled, message: "Control command cancelled.")
        }

        #expect(await run.value)
        #expect(desktop.executed.count == 1)
    }

    @Test func appRouteRejectsMissingOrWrongClickApproval() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine { _ in
            Self.lines(Self.click, Self.scroll, Self.done)
        }
        guard case let .review(step) = await engine.run() else {
            Issue.record("Expected a click review from the app's selected model route.")
            return
        }

        #expect(await engine.run() == .unchanged)
        #expect(await engine.run(approving: UUID()) == .unchanged)
        #expect(desktop.executed.isEmpty)
        #expect(await engine.cancel(message: "Denied") == .finished(.cancelled, message: "Denied"))
        #expect(await engine.run(approving: step.id) == .finished(.cancelled, message: "Denied"))
        #expect(desktop.executed.isEmpty)
    }

    @Test func appRouteCannotReplayApprovalAgainstRepeatedClick() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine { _ in Self.lines(Self.click, Self.click, Self.done) }
        guard case let .review(first) = await engine.run(),
              case let .review(second) = await engine.run(approving: first.id) else {
            Issue.record("Both streamed clicks should require review.")
            return
        }
        #expect(first.action == second.action)
        #expect(first.id != second.id)
        #expect(await engine.run(approving: first.id) == .unchanged)
        #expect(desktop.executed.map(\.id) == [first.id])
        #expect(await engine.run(approving: second.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.map(\.id) == [first.id, second.id])
    }

    @Test func cloudAppRouteRechecksConsentBeforeAnotherProviderTurn() async throws {
        let openAI = try ControlPlannerModel(parsing: "openai:fixture")
        var settings = SaysoSettings()
        settings.controlPlannerModel = "openai:fixture"
        settings.controlPlannerCloudConsentProvider = openAI.apiKeyServiceIdentifier
        let desktop = Desktop()
        desktop.onExecute = { settings.controlPlannerCloudConsentProvider = nil }
        var providerStarts = 0

        let engine = try desktop.engine(model: openAI, settings: { settings }) { consent in
            #expect(consent)
            providerStarts += 1
            return Self.lines(Self.scroll)
        }
        #expect(await engine.run() == .finished(
            .failed, message: "Unavailable: Allow AX text sharing for the selected Control provider."
        ))
        #expect(providerStarts == 1)
        #expect(desktop.executed.count == 1)
    }

    @Test func backgroundAppRouteDispatchesSelectionAndScrollBeforeRefusingPointerClick() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine(mode: .background) { _ in
            Self.lines(#"{"command":"select Continue","confidence":0.95}"#, Self.scroll, Self.pointerClick, Self.done)
        }
        #expect(await engine.run() == .finished(.failed, message: SaysoError.invalidAction("The Control planner proposed an unsupported action.").localizedDescription))
        #expect(desktop.executed.map(\.action) == [
            .select(elementID: desktop.elementID, expectedFingerprint: desktop.snapshot.fingerprint),
            .scroll(lines: -6, expectedFingerprint: desktop.snapshot.fingerprint)
        ])
    }

    @Test func backgroundAppRouteNeverOffersReviewForPointerClick() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine(mode: .background) { _ in Self.lines(Self.pointerClick, Self.done) }
        #expect(await engine.run() == .finished(.failed, message: SaysoError.invalidAction("The Control planner proposed an unsupported action.").localizedDescription))
        #expect(desktop.executed.isEmpty)
    }

    private static let scroll = #"{"command":"scroll down","confidence":0.95}"#
    private static let click = #"{"command":"click Continue","confidence":0.95}"#
    private static let pointerClick = #"{"command":"click Drop Row","confidence":0.95}"#
    private static let done = #"{"done":true}"#

    private static func lines(_ values: String...) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for value in values { continuation.yield(value) }
            continuation.finish()
        }
    }

    @MainActor
    private final class Desktop {
        var elementID = "fixture-1"
        var onExecute: (() -> Void)?
        var executed: [ControlPlanStep] = []

        var snapshot: DesktopSnapshot {
            .init(
                processIdentifier: 157, applicationName: "Stream Fixture", windowTitle: "Demo",
                focusedRole: "AXWindow", focusedValue: "", isProtected: false,
                elements: [
                    .init(id: elementID, role: "AXRow", title: "Continue", supportsSelection: true),
                    .init(id: "drop", role: "AXRow", title: "Drop Row", supportsPress: false, supportsPointerClick: true)
                ]
            )
        }

        func engine(
            mode: ControlExecutionMode = .drive,
            model: ControlPlannerModel? = nil,
            settings: (() -> SaysoSettings)? = nil,
            provider: @escaping (Bool) -> AsyncThrowingStream<String, Error>
        ) throws -> ControlRunEngine {
            let selected = try model ?? ControlPlannerModel(parsing: "ollama:fixture")
            let route = SaysoAppModel.controlStreamPlanner(for: selected, settings: { settings?() ?? .init() }) { _, consent in
                if !selected.requiresAPIKey { #expect(!consent) }
                return provider(consent)
            }
            return try ControlRunEngine(
                cycle: .init(goal: "Use the fixture"), mode: mode,
                plan: { _ in
                    Issue.record("Selected external planner fell back to typed Jev.")
                    return (.blocked, [])
                },
                streamPlan: route,
                capture: { (self.snapshot, nil) },
                execute: { step, _, checkDispatch in
                    try checkDispatch()
                    self.executed.append(step)
                    self.onExecute?()
                    return .init(step: step, effect: .observed, result: "Fixture action")
                }
            )
        }
    }
}
