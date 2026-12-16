import Foundation
import Testing
@testable import SaysoNotch
import SaysoCore

@MainActor
struct ControlPlannerRouteTests {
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

    private static let scroll = #"{"command":"scroll down","confidence":0.95}"#
    private static let click = #"{"command":"click Continue","confidence":0.95}"#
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
                elements: [.init(id: elementID, role: "AXButton", title: "Continue")]
            )
        }

        func engine(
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
                cycle: .init(goal: "Use the fixture"),
                plan: { _ in
                    Issue.record("Selected external planner fell back to typed Jev.")
                    return (.blocked, [])
                },
                streamPlan: route,
                capture: { (self.snapshot, nil) },
                execute: { step, _ in
                    self.executed.append(step)
                    self.onExecute?()
                    return .init(
                        action: step.action, beforeFingerprint: self.snapshot.fingerprint,
                        afterFingerprint: self.snapshot.fingerprint, effect: .observed,
                        planningSource: step.planningSource, result: "Fixture action"
                    )
                }
            )
        }
    }
}
