import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SaysoControlDemo
import Testing
@testable import SaysoCore

@MainActor
struct ControlScenarioTests {
    @Test(arguments: ControlScenario.allCases)
    func runsAcrossTwoApps(_ scenario: ControlScenario) async throws {
        let desktop = Desktop()
        let report = try await ControlScenarios.run(
            scenario, primary: desktop.primary, secondary: desktop.secondary,
            capture: { (desktop.snapshot(desktop.front), desktop.front) }, read: { desktop.snapshot($0).observations },
            execute: desktop.dispatch, decide: { _, options in options[0] },
            switchApp: { desktop.front = desktop.secondary.bundleIdentifier },
            replaceElement: { desktop.replaced = true },
            doubleEscape: { engine in
                var classifier = ControlInputClassifier()
                let first = try Self.escape(at: 1)
                let second = try Self.escape(at: 900_000_001)
                try #require(classifier.observe(first) == .takeover)
                try #require(engine.pauseForUserTakeover())
                #expect(await engine.run() == .paused)
                #expect(desktop.dispatches.count == 4)
                try #require(classifier.observe(second) == .emergencyCancel)
                return await engine.cancel(message: "Scenario emergency cancelled.")
            }
        )
        let common = ["Stage scenario", "Activate second app", "Second fixture action", "Return to primary app"]
        let evidence = ["Primary: staged", "Activated second app", "Secondary: used", "Returned to primary app"]
        switch scenario {
        case .happy, .takeover:
            #expect(report.terminal == "completed")
            #expect(desktop.dispatches == common + ["Finish scenario"])
            #expect(report.effects == evidence + ["Scenario result: finished"])
        case .clarification:
            #expect(report.terminal == "completed")
            #expect(desktop.dispatches == common + ["Finish alternate"])
            #expect(report.effects == evidence + ["Scenario result: alternate"])
        case .deny, .cancel, .doubleEscape:
            #expect(report.terminal == "cancelled")
            #expect(desktop.dispatches == common)
            #expect(report.effects == evidence)
        case .appSwitch, .staleElement:
            #expect(report.terminal == "failed")
            #expect(desktop.dispatches == common)
            #expect(report.effects == evidence)
        }
        #expect(report.dispatchCount == desktop.dispatches.count)
        let interrupted = scenario == .cancel || scenario == .doubleEscape
        #expect(report.cancelledDispatchRejected == interrupted)
        #expect(desktop.attempts == (interrupted ? common + ["Finish scenario"] : desktop.dispatches))
    }

    @Test func successfulAuditWithoutVisibleEffectFails() async throws {
        let desktop = Desktop()
        desktop.suppressSecondaryEffect = true
        let failure = ControlScenarios.FailureEvidence(scenario: .happy)
        failure.stage = .scenario
        do {
            _ = try await ControlScenarios.run(
                .happy, primary: desktop.primary, secondary: desktop.secondary,
                capture: { (desktop.snapshot(desktop.front), desktop.front) }, read: { desktop.snapshot($0).observations },
                execute: desktop.dispatch, decide: { _, options in options[0] },
                switchApp: {}, replaceElement: {}, doubleEscape: { _ in .unchanged }, failureEvidence: failure
            )
            Issue.record("Observed audit without visible effect incorrectly passed")
        } catch SaysoError.invalidAction(let message) {
            #expect(message.contains("Unverified effect: Secondary: used"))
            let record = try failureRecord(failure, error: SaysoError.invalidAction(message))
            #expect(record["stage"] as? String == "scenario")
            #expect(record["dispatchCount"] as? Int == 3)
            #expect(record["verifiedEffects"] as? [String] == ["primaryStaged", "secondaryActivated"])
            #expect(!record.values.contains { ($0 as? String)?.contains("Secondary: used") == true })
        }
        #expect(desktop.dispatches == ["Stage scenario", "Activate second app", "Second fixture action"])
    }

    @Test func setupFailureRecordContainsOnlySafeFields() throws {
        let failure = ControlScenarios.FailureEvidence(scenario: .deny)
        failure.stage = .secondaryReadiness
        let record = try failureRecord(failure, error: SaysoError.unavailable("private AX value"))
        #expect(record["scenario"] as? String == "deny")
        #expect(record["outcome"] as? String == "failed")
        #expect(record["stage"] as? String == "secondaryReadiness")
        #expect(record["errorCode"] as? String == "unavailable")
        #expect(record["dispatchCount"] as? Int == 0)
        #expect(record["verifiedEffects"] as? [String] == [])
        #expect(!record.values.contains { ($0 as? String)?.contains("private AX value") == true })
    }

    private func failureRecord(_ failure: ControlScenarios.FailureEvidence, error: Error) throws -> [String: Any] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try failure.write(error: error, to: directory)
        let data = try Data(contentsOf: directory.appendingPathComponent("failure.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test(arguments: [true, false])
    func rejectsEffectAlreadyPresent(onPrimary: Bool) async throws {
        let desktop = Desktop()
        let staleSurface = onPrimary ? desktop.primary : desktop.secondary
        do {
            _ = try await ControlScenarios.run(
                .happy, primary: desktop.primary, secondary: desktop.secondary,
                capture: { (desktop.snapshot(desktop.front), desktop.front) },
                read: { bundle in
                    desktop.snapshot(bundle).observations + (bundle == staleSurface.bundleIdentifier ? [staleSurface.effectObservation] : [])
                },
                execute: desktop.dispatch, decide: { _, options in options[0] },
                switchApp: {}, replaceElement: {}, doubleEscape: { _ in .unchanged }
            )
            Issue.record("Pre-existing effect incorrectly passed")
        } catch SaysoError.invalidAction(let message) {
            #expect(message == "App is not fresh: \(staleSurface.bundleIdentifier)")
        }
        #expect(desktop.attempts.isEmpty)
    }

    @Test func cancelledRunFailsIfExecutorDoesNotCheckDispatch() async throws {
        let desktop = Desktop()
        do {
            _ = try await ControlScenarios.run(
                .cancel, primary: desktop.primary, secondary: desktop.secondary,
                capture: { (desktop.snapshot(desktop.front), desktop.front) }, read: { desktop.snapshot($0).observations },
                execute: { step, approved, checkDispatch in
                    if step.candidateTitle == "Finish scenario" {
                        throw SaysoError.staleTarget
                    }
                    return try desktop.dispatch(step, approved, checkDispatch)
                },
                decide: { _, options in options[0] }, switchApp: {}, replaceElement: {}, doubleEscape: { _ in .unchanged }
            )
            Issue.record("Cancellation incorrectly passed without checking the dispatch guard")
        } catch SaysoError.invalidAction(let message) {
            #expect(message == "Executor did not reject the cancelled dispatch")
        }
        #expect(desktop.dispatches.count == 4)
    }

    @Test func preservesEscapeFailureWhenMonitorCancelsBeforeThrowing() async throws {
        let desktop = Desktop()
        do {
            _ = try await ControlScenarios.run(
                .doubleEscape, primary: desktop.primary, secondary: desktop.secondary,
                capture: { (desktop.snapshot(desktop.front), desktop.front) }, read: { desktop.snapshot($0).observations },
                execute: desktop.dispatch, decide: { _, options in options[0] },
                switchApp: {}, replaceElement: {}, doubleEscape: { engine in
                    _ = await engine.cancel()
                    throw SaysoError.unavailable("Physical double Escape was not observed")
                }
            )
            Issue.record("Monitor timeout was swallowed by cancellation")
        } catch SaysoError.unavailable(let message) {
            #expect(message == "Physical double Escape was not observed")
        }
        #expect(desktop.attempts.count == 4)
        #expect(desktop.dispatches.count == 4)
    }

    @Test func calculatorDisplayAcceptsOnlyExactValuesWithDirectionalMarks() {
        for value in ["0", "7"] {
            #expect(ControlScenarios.calculatorScenarioDisplay(" \u{200E}\u{2067}\(value)\u{2069}\u{200F} ") == value)
        }
        for value in ["0.0", "-0", "−7", "+7", "70", "0,0", "7 0", "Display 7", "７", "\u{200B}0"] {
            #expect(ControlScenarios.calculatorScenarioDisplay("\u{200E}\(value)") == nil,
                    "Accepted scalar sequence: \(value.unicodeScalars.map(\.value))")
        }
    }

    private static func escape(at timestamp: CGEventTimestamp) throws -> ControlInputSample {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: true))
        event.timestamp = timestamp
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        event.setIntegerValueField(.eventSourceStateID, value: Int64(CGEventSourceStateID.hidSystemState.rawValue))
        return ControlInputSample(.keyDown, event: event)
    }

    @MainActor
    private final class Desktop {
        let primary = ControlScenarios.Surface(
            bundleIdentifier: "ai.sayso.scenario.primary", pressTitle: "Stage scenario",
            initialObservation: "Primary: ready", effectObservation: "Primary: staged"
        )
        let secondary = ControlScenarios.Surface(
            bundleIdentifier: "ai.sayso.scenario.secondary", pressTitle: "Second fixture action",
            initialObservation: "Secondary: ready", effectObservation: "Secondary: used"
        )
        var front = "ai.sayso.scenario.primary"
        var primaryValue = "Primary: ready"
        var secondaryValue = "Secondary: ready"
        var replaced = false
        var suppressSecondaryEffect = false
        var attempts: [String] = []
        var dispatches: [String] = []

        func snapshot(_ bundle: String) -> DesktopSnapshot {
            let isPrimary = bundle == primary.bundleIdentifier
            let labels = isPrimary ? ["Stage scenario", replaced ? "Replacement" : "Finish scenario", "Finish alternate"] :
                ["Second fixture action"]
            return .init(
                processIdentifier: isPrimary ? 501 : 502, applicationName: bundle,
                windowTitle: "Test window", focusedRole: "", focusedValue: "", isProtected: false,
                observations: [isPrimary ? primaryValue : secondaryValue],
                elements: labels.map { .init(id: $0, role: "AXButton", title: $0) }
            )
        }

        func dispatch(_ step: ControlPlanStep, _ approved: Bool, _ checkDispatch: ControlRunEngine.DispatchCheck)
            throws -> ControlAuditEntry {
            try #require(approved)
            let title = try #require(step.candidateTitle)
            attempts.append(title)
            try checkDispatch()
            switch step.action {
            case let .press(id, fingerprint):
                try #require(snapshot(front).fingerprint == fingerprint && id == title)
                switch (front, id) {
                case (primary.bundleIdentifier, "Stage scenario"): primaryValue = "Primary: staged"
                case (primary.bundleIdentifier, "Finish scenario"): primaryValue = "Scenario result: finished"
                case (primary.bundleIdentifier, "Finish alternate"): primaryValue = "Scenario result: alternate"
                case (secondary.bundleIdentifier, "Second fixture action"):
                    if !suppressSecondaryEffect { secondaryValue = "Secondary: used" }
                default: throw SaysoError.staleTarget
                }
            case let .activate(bundle):
                try #require(bundle != front)
                front = bundle
            default: throw SaysoError.invalidAction("Unexpected action")
            }
            dispatches.append(title)
            return .init(step: step, effect: .observed, result: "Fixture audit")
        }
    }
}
