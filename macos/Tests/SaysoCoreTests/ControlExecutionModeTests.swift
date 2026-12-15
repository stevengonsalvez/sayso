import Foundation
import Testing
@testable import SaysoCore

@MainActor
@Suite
struct ControlExecutionModeTests {
    @Test func missingAndUnknownSettingsLoadDryRun() throws {
        for json in ["{}", #"{"desktopControlEnabled":true,"controlExecutionMode":"future-mode"}"#] {
            let settings = try JSONDecoder().decode(SaysoSettings.self, from: Data(json.utf8))
            #expect(settings.controlExecutionMode == .dryRun)
        }
    }

    @Test func enabledLegacyControlKeepsDriveUntilAnExplicitModeIsSet() throws {
        let decoder = JSONDecoder()
        let legacy = Data(#"{"desktopControlEnabled":true}"#.utf8)
        let explicit = Data(#"{"desktopControlEnabled":true,"controlExecutionMode":"dry-run"}"#.utf8)
        #expect(try decoder.decode(SaysoSettings.self, from: legacy).controlExecutionMode == .drive)
        #expect(try decoder.decode(SaysoSettings.self, from: explicit).controlExecutionMode == .dryRun)
    }

    @Test(arguments: ControlExecutionMode.allCases)
    func settingsRoundTrip(mode: ControlExecutionMode) throws {
        var settings = SaysoSettings()
        settings.controlExecutionMode = mode
        let encoded = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(SaysoSettings.self, from: encoded).controlExecutionMode == mode)
    }

    @Test(arguments: ControlExecutionMode.allCases)
    func tryNowIsUnavailableOnlyInBackground(mode: ControlExecutionMode) {
        #expect(ControlTryNowPolicy.supportsExecutionMode(mode) == (mode != .background))
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide])
    func previewModesNeverDispatchOrOfferApproval(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let step = Self.step(.clickAt(elementID: "row", expectedFingerprint: "fixture"))
        let run = try fixture.engine(mode, step: step)

        let expected = ControlRunEngine.Outcome.finished(.completed, message: "\(mode.title): \(step.reason)")
        #expect(await run.run() == expected)
        #expect(await run.run(approving: step.id) == expected)
        #expect(fixture.planned == 1)
        #expect(fixture.dispatched.isEmpty)
        #expect(await run.sessionState().actionCount == 0)
        #expect(fixture.hints == (mode == .guide ? [step.reason] : []))
        await #expect(throws: SaysoError.invalidAction("Action unavailable in \(mode.title) mode.")) {
            try await AXDesktopController().execute(step, approved: true, mode: mode)
        }
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide])
    func deterministicCalculatorAndFolderCannotBypassMode(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let calculator = try fixture.engine(
            mode, goal: "open calculator and calculate 2 times 3", calculator: true
        )
        let folder = try fixture.engine(mode, goal: "open folder /tmp")
        let outcome = ControlRunFinished.Outcome.completed

        guard case let .finished(calculatorOutcome, _) = await calculator.run(),
              case let .finished(folderOutcome, _) = await folder.run(),
              calculatorOutcome == outcome, folderOutcome == outcome else {
            Issue.record("Unexpected result for a deterministic step in \(mode.title)")
            return
        }
        #expect(fixture.planned == 0)
        #expect(fixture.dispatched.isEmpty)
        #expect(await calculator.sessionState().actionCount == 0)
        #expect(await folder.sessionState().actionCount == 0)
        #expect(fixture.hints.count == (mode == .guide ? 2 : 0))
    }

    @Test(arguments: ControlExecutionMode.allCases)
    func allModesRefuseProtectedCaptureBeforePlanning(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let run = try fixture.engine(mode, protected: true)
        #expect(await run.run() == .finished(.failed, message: SaysoError.protectedTarget.localizedDescription))
        #expect(fixture.planned == 0)
        #expect(fixture.dispatched.isEmpty)
        #expect(fixture.hints.isEmpty)
    }

    @Test func backgroundRefusesPointerAndActivationBeforeDispatch() async throws {
        let fixture = Fixture()
        let url = URL(fileURLWithPath: "/Applications/Fixture.app")
        let unsupported: [DesktopAction] = [
            .clickAt(elementID: "row", expectedFingerprint: "fixture"),
            .drag(sourceElementID: "row", destinationElementID: "other", expectedFingerprint: "fixture"),
            .focus(elementID: "row", expectedFingerprint: "fixture"),
            .open(url: url),
            .openFolder(url: url),
            .activate(bundleIdentifier: "test.fixture"),
            .activateApplication(bundleIdentifier: "test.fixture", applicationURL: url),
            .quit(bundleIdentifier: "test.fixture"),
        ]
        let message = SaysoError.invalidAction("Action unavailable in Background mode.").localizedDescription
        for action in unsupported {
            let step = Self.step(action)
            let run = try fixture.engine(.background, step: step)
            #expect(await run.run() == .finished(.failed, message: message))
            await #expect(throws: SaysoError.invalidAction("Action unavailable in Background mode.")) {
                try await AXDesktopController().execute(step, approved: true, mode: .background)
            }
        }
        #expect(fixture.dispatched.isEmpty)
    }

    @Test func backgroundAllowsTargetedInputOnlyWithPinnedApp() async throws {
        let actions: [DesktopAction] = [
            .press(elementID: "row", expectedFingerprint: "fixture"),
            .type(text: "fixture", expectedFingerprint: "fixture"),
            .typeInto(elementID: "row", text: "fixture", expectedFingerprint: "fixture"),
            .scroll(lines: 1, expectedFingerprint: "fixture"),
            .key(.tab, expectedFingerprint: "fixture")
        ]
        for action in actions {
            #expect(ControlExecutionMode.background.allowsDispatch(for: action))
            await #expect(throws: SaysoError.staleTarget) {
                try await AXDesktopController().execute(Self.step(action), approved: true, mode: .background)
            }
        }
    }

    @Test func backgroundSelectionPreservesReview() async throws {
        let fixture = Fixture()
        let step = ControlPlanStep(
            action: .select(elementID: "row", expectedFingerprint: "fixture"),
            confidence: 0.9, reason: "Select fixture", requiresConfirmation: true
        )
        let run = try fixture.engine(.background, step: step)

        #expect(await run.run() == .review(step))
        #expect(fixture.dispatched.isEmpty)
        #expect(await run.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(fixture.dispatched.map(\.0) == [step])
        #expect(fixture.dispatched.map(\.1) == [true])
        await #expect(throws: SaysoError.staleTarget) {
            try await AXDesktopController().execute(step, approved: true, mode: .background)
        }
    }

    @Test func backgroundRequiresReviewBeforeOtherwiseBenignAXPress() async throws {
        let fixture = Fixture()
        let step = ControlPlanStep(
            action: .press(elementID: "row", expectedFingerprint: "fixture"),
            confidence: 0.9, reason: "Press Details", candidateTitle: "Details"
        )
        #expect(!ControlPolicy.requiresConfirmation(step))
        let run = try fixture.engine(.background, step: step)
        #expect(await run.run() == .review(step))
        #expect(fixture.dispatched.isEmpty)
        #expect(await run.run(approving: step.id) == .finished(.completed, message: "Control completed"))
        #expect(fixture.dispatched.map(\.1) == [true])
    }

    private static func step(_ action: DesktopAction) -> ControlPlanStep {
        .init(action: action, confidence: 0.9, reason: "Fixture action")
    }

    @MainActor
    private final class Fixture {
        var planned = 0
        var dispatched: [(ControlPlanStep, Bool)] = []
        var hints: [String] = []

        func engine(
            _ mode: ControlExecutionMode,
            step: ControlPlanStep = ControlExecutionModeTests.step(
                .activate(bundleIdentifier: ControlTryNowPolicy.calculatorBundleIdentifier)
            ),
            goal: String = "Select fixture",
            calculator: Bool = false,
            protected: Bool = false
        ) throws -> ControlRunEngine {
            try .init(
                cycle: .init(goal: goal), mode: mode,
                plan: { _ in
                    self.planned += 1
                    return (.execute(step, finishes: true), [])
                },
                capture: {
                    let elements = calculator ? [DesktopElement(id: "clear", role: "AXButton", title: "Clear")] : []
                    let snapshot = DesktopSnapshot(
                        processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture window",
                        focusedRole: "", focusedValue: "", isProtected: protected, elements: elements
                    )
                    return (snapshot, calculator ? ControlTryNowPolicy.calculatorBundleIdentifier : nil)
                },
                execute: { step, approved in
                    self.dispatched.append((step, approved))
                    return .init(step: step, beforeFingerprint: "fixture", afterFingerprint: nil,
                                 effect: .observed, result: "Fixture action")
                },
                onGuideHint: { self.hints.append($0) }
            )
        }
    }
}
