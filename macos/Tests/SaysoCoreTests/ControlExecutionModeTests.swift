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

    @Test func backgroundOffersOnlyScopedInput() throws {
        let snapshot = DesktopSnapshot(
            processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture window",
            focusedRole: "", focusedValue: "", isProtected: false,
            elements: [
                .init(id: "row", role: "AXRow", title: "Fixture Row", supportsSelection: true),
                .init(id: "field", role: "AXTextField", title: "Fixture Field", supportsPress: false, supportsFocus: true),
            ]
        )
        let apps = [InstalledDesktopApplication(
            name: "Fixture App", bundleIdentifier: "test.fixture",
            applicationURL: URL(fileURLWithPath: "/Applications/Fixture.app")
        )]
        let goal = "Select Fixture Row and open https://example.com"
        let jev = JevControlBridge.makeCycleOffer(
            goal: goal, snapshot: snapshot, recentActions: [], installedApplications: apps, mode: .background
        )
        #expect(jev.operations.keys.contains("CLICK"))
        #expect(jev.operations.keys.contains("SCROLL_DOWN"))
        #expect(jev.heads["click_target"]?["select:row"] != nil)
        #expect(jev.heads["click_target"]?["press:row"] != nil)
        #expect(jev.state.available.apps.isEmpty && jev.state.available.sites.isEmpty)
        let command = Data(#"{"answers":{"operation":{"type":"choice","choice":"CLICK","confidence":0.99},"click_target":{"type":"choice","choice":"press:row","confidence":0.99}}}"#.utf8)
        let decision = try JSONDecoder().decode(JevDecision.self, from: command)
        guard case let .execute(step, _) = try JevControlBridge.planCycleStep(from: decision, offer: jev) else {
            Issue.record("Expected the offered fixture press")
            return
        }
        #expect(ControlPolicy.evaluate(step, snapshot: snapshot, mode: .background).verdict == .confirm)

        let model = ControlModelOffer(goal: goal, snapshot: snapshot, applications: apps, mode: .background)
        #expect(model.commands.contains("select Fixture Row"))
        #expect(model.commands.contains("scroll down"))
        #expect(model.commands.contains("press tab"))
        #expect(!model.commands.contains("focus Fixture Field"))
        #expect(!model.commands.contains("open Fixture App"))
        for mode in [ControlExecutionMode.dryRun, .guide, .drive] {
            let preview = ControlModelOffer(goal: goal, snapshot: snapshot, applications: apps, mode: mode)
            #expect(preview.commands.contains("scroll down"))
        }
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide])
    func previewModesNeverDispatchOrOfferApproval(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let step = Self.step(.clickAt(elementID: "row", expectedFingerprint: "fixture"))
        let run = try fixture.engine(mode, step: step)

        let instruction = "Click “Fixture Row”."
        let expected = ControlRunEngine.Outcome.finished(.completed, message: "\(mode.title): \(instruction)")
        #expect(await run.run() == expected)
        #expect(await run.run(approving: step.id) == expected)
        #expect(fixture.planned == 1)
        #expect(fixture.dispatched.isEmpty)
        #expect(await run.sessionState().actionCount == 0)
        #expect(fixture.hints == (mode == .guide ? [instruction] : []))
        await #expect(throws: SaysoError.invalidAction("Action unavailable in \(mode.title) mode.")) {
            try await AXDesktopController().execute(step, approved: true, mode: mode)
        }
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide])
    func groundedPreviewsShowActionsAndRedactPayloads(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let click = try fixture.engine(mode, command: "click Fixture Row")
        let privateLabel = try fixture.engine(mode, command: "click /Users/fixture/private.txt")
        let scroll = try fixture.engine(mode, modelLine: #"{"command":"scroll down","confidence":0.95}"#)
        let typing = try fixture.engine(mode, modelLine: #"{"command":"type fixture private text","confidence":0.95}"#)
        let key = try fixture.engine(mode, command: "press tab")
        let website = try fixture.engine(mode, command: "open https://example.invalid/?q=fixture-private")
        let previews = [
            (click, "Click “Fixture Row”."), (privateLabel, "Click the visible control."),
            (scroll, "Scroll down."), (typing, "Enter the requested text."),
            (key, "Press Tab."), (website, "Open the requested website."),
        ]
        for (run, instruction) in previews {
            #expect(await run.run() == .finished(.completed, message: "\(mode.title): \(instruction)"))
            #expect(await run.sessionState().actionCount == 0)
        }
        #expect(fixture.dispatched.isEmpty)
        #expect(fixture.plans == previews.map(\.1))
        #expect(fixture.hints == (mode == .guide ? previews.map(\.1) : []))
    }

    @Test func groundedPreviewPreservesControlPunctuationAndRedactsDestinations() throws {
        let visible = ["Save…", "Save...", "Don't Save", "Don’t Save", "Sign In →", "+", "−", "×", "÷", "="]
        let redacted = [
            "/Users/fixture/private.txt", "https://example.invalid/?q=fixture-private",
            "fixture@example.invalid", "example.invalid", "Private? fixture",
        ]
        for title in visible + redacted {
            let snapshot = DesktopSnapshot(
                processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture window",
                focusedRole: "", focusedValue: "", isProtected: false,
                elements: [.init(id: "button", role: "AXButton", title: title)]
            )
            let step = try ControlPlanner.plan(command: "click \(title)", snapshot: snapshot)
            let preview = ControlActionPreview.instruction(for: step.action, snapshot: snapshot, applications: [])
            #expect(preview == (visible.contains(title) ? "Click “\(title)”." : "Click the visible control."))
        }
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide])
    func dragPreviewRedactsBothEndpointsIndependentlyAndNeverDispatches(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let cases = [
            ("drag Fixture Row to /Users/fixture/private.txt", "Drag “Fixture Row” to the destination control."),
            ("drag /Users/fixture/private.txt to Fixture Row", "Drag the source control to “Fixture Row”."),
        ]
        for (goal, instruction) in cases {
            let run = try fixture.engine(mode, goal: goal)
            let expected = ControlRunEngine.Outcome.finished(.completed, message: "\(mode.title): \(instruction)")
            #expect(await run.run() == expected)
            #expect(await run.run(approving: UUID()) == expected)
            #expect(await run.sessionState().actionCount == 0)
        }
        #expect(fixture.planned == 0)
        #expect(fixture.dispatched.isEmpty)
        #expect(fixture.plans == cases.map(\.1))
        #expect(fixture.hints == (mode == .guide ? cases.map(\.1) : []))
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide, .background])
    func deterministicCalculatorAndFolderCannotBypassMode(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let calculator = try fixture.engine(
            mode, goal: "open calculator and calculate 2 times 3", calculator: true
        )
        let folder = try fixture.engine(mode, goal: "open folder /tmp")
        let outcome = mode == .background ? ControlRunFinished.Outcome.failed : .completed

        let calculatorOutcome = await calculator.run()
        if mode == .background {
            guard case let .review(step) = calculatorOutcome, case .press = step.action else {
                Issue.record("Expected review before Background Calculator press")
                return
            }
        } else {
            guard case .finished(.completed, _) = calculatorOutcome else {
                Issue.record("Expected a Calculator preview in \(mode.title)")
                return
            }
        }
        guard case let .finished(folderOutcome, _) = await folder.run(), folderOutcome == outcome else {
            Issue.record("Unexpected deterministic folder outcome in \(mode.title)")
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
            .open(url: try #require(URL(string: "https://example.test"))),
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

    @Test func guideRejectsSafetyDenialBeforeOfferingHint() async throws {
        let fixture = Fixture()
        let url = URL(fileURLWithPath: "/tmp/fixture")
        let run = try fixture.engine(.guide, step: Self.step(.open(url: url)))
        let error = try #require(
            ControlPolicy.evaluate(Self.step(.open(url: url))).refusal(approved: false)
        )
        #expect(await run.run() == .finished(.failed, message: error.localizedDescription))
        #expect(fixture.hints.isEmpty)
        #expect(fixture.dispatched.isEmpty)
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide])
    func previewRejectsStaleGroundingAfterSafetyRecapture(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let run = try fixture.engine(
            mode, step: Self.step(.clickAt(elementID: "row", expectedFingerprint: "fixture")),
            changesAfterPlanning: true
        )
        #expect(await run.run() == .finished(.failed, message: SaysoError.staleTarget.localizedDescription))
        #expect(fixture.hints.isEmpty)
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

    @Test func guideRejectsSafetyDenialBeforeOfferingHint() async throws {
        let fixture = Fixture()
        let url = URL(fileURLWithPath: "/tmp/fixture")
        let run = try fixture.engine(.guide, step: Self.step(.open(url: url)))
        let error = try #require(
            ControlPolicy.evaluate(Self.step(.open(url: url))).refusal(approved: false)
        )
        #expect(await run.run() == .finished(.failed, message: error.localizedDescription))
        #expect(fixture.hints.isEmpty)
        #expect(fixture.dispatched.isEmpty)
    }

    @Test(arguments: [ControlExecutionMode.dryRun, .guide])
    func previewRejectsStaleGroundingAfterSafetyRecapture(mode: ControlExecutionMode) async throws {
        let fixture = Fixture()
        let run = try fixture.engine(
            mode, step: Self.step(.clickAt(elementID: "row", expectedFingerprint: "fixture")),
            changesAfterPlanning: true
        )
        #expect(await run.run() == .finished(.failed, message: SaysoError.staleTarget.localizedDescription))
        #expect(fixture.hints.isEmpty)
        #expect(fixture.dispatched.isEmpty)
    }

    @Test func backgroundSelectionPreservesReview() async throws {
        let fixture = Fixture()
        let step = ControlPlanStep(
            action: .select(elementID: "row", expectedFingerprint: "fixture"),
            confidence: 0.9, reason: "Select fixture", requiresConfirmation: true
        )
        let run = try fixture.engine(.background, step: step)

        guard case let .review(offered) = await run.run() else {
            Issue.record("Expected background selection review")
            return
        }
        #expect(offered.action == step.action)
        #expect(fixture.dispatched.isEmpty)
        #expect(await run.run(approving: offered.id) == .finished(.completed, message: "Control completed"))
        #expect(fixture.dispatched.map(\.0) == [offered])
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
        guard case let .review(offered) = await run.run() else {
            Issue.record("Expected Background press review")
            return
        }
        #expect(offered.action == step.action)
        #expect(fixture.dispatched.isEmpty)
        #expect(await run.run(approving: offered.id) == .finished(.completed, message: "Control completed"))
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
        var plans: [String] = []

        func engine(
            _ mode: ControlExecutionMode,
            step: ControlPlanStep = ControlExecutionModeTests.step(
                .activate(bundleIdentifier: ControlTryNowPolicy.calculatorBundleIdentifier)
            ),
            goal: String = "Select fixture",
            command: String? = nil,
            modelLine: String? = nil,
            calculator: Bool = false,
            protected: Bool = false,
            changesAfterPlanning: Bool = false
        ) throws -> ControlRunEngine {
            let stream: ControlRunEngine.StreamPlanner? = modelLine.map { line in
                { _ in
                    AsyncThrowingStream { continuation in
                        continuation.yield(line)
                        continuation.finish()
                    }
                }
            }
            return try .init(
                cycle: .init(goal: goal), mode: mode,
                plan: { request in
                    self.planned += 1
                    let next = try command.map { try ControlPlanner.plan(command: $0, snapshot: request.snapshot) } ?? step
                    return (.execute(next, finishes: true), [])
                },
                streamPlan: stream,
                capture: {
                    let elements: [DesktopElement] = calculator ? [
                        .init(id: "clear", role: "AXButton", title: "Clear"),
                    ] : [
                        .init(id: "row", role: "AXButton", title: "Fixture Row", supportsPointerClick: true),
                        .init(id: "path", role: "AXButton", title: "/Users/fixture/private.txt", supportsPointerClick: true),
                    ]
                    let snapshot = DesktopSnapshot(
                        processIdentifier: 42, applicationName: "Fixture",
                        windowTitle: changesAfterPlanning && self.planned > 0 ? "Changed window" : "Fixture window",
                        focusedRole: "", focusedValue: "", isProtected: protected, elements: elements
                    )
                    return (snapshot, calculator ? ControlTryNowPolicy.calculatorBundleIdentifier : nil)
                },
                execute: { step, approved, checkDispatch in
                    try checkDispatch()
                    self.dispatched.append((step, approved))
                    return .init(step: step, effect: .observed, result: "Fixture action")
                },
                onPlanned: { self.plans.append($0) },
                onGuideHint: { self.hints.append($0) }
            )
        }
    }
}
