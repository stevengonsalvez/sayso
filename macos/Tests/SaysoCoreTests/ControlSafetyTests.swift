import Foundation
import Testing
@testable import SaysoCore

@Suite
struct ControlSafetyTests {
    @Test func hardDenyWinsOverAlwaysConfirmAndApproval() async throws {
        let step = ControlPlanStep(
            action: .type(text: "sudo fixture-tool\n", expectedFingerprint: "fixture"),
            confidence: 1, reason: "fixture", requiresConfirmation: true
        )
        let decision = ControlPolicy.evaluate(step)
        #expect(decision.verdict == .deny)
        #expect(decision.rule == .unsafeText)
        #expect(decision.refusal(approved: true) != nil)
        await #expect(throws: SaysoError.invalidAction("Control safety policy denied this action")) {
            _ = try await AXDesktopController().execute(step, approved: true, mode: .drive)
        }
    }

    @Test func comparesAlwaysConfirmToBoundedLocalRisk() {
        let multiline = step(.type(text: "Fixture\nText", expectedFingerprint: "fixture"))
        #expect(ControlPolicy.evaluate(multiline).rule == .alwaysConfirm)
        #expect(ControlPolicy.evaluate(multiline).riskScore == nil)

        let type = step(.type(text: "Fixture", expectedFingerprint: "fixture"))
        let field = ControlPolicy.evaluate(type, snapshot: snapshot(role: "AXTextField"))
        let combo = ControlPolicy.evaluate(type, snapshot: snapshot(role: "AXComboBox"))
        #expect(field.verdict == .allow)
        #expect(combo.verdict == .confirm)
        #expect(combo.rule == .localRisk)
        #expect((0...100).contains(field.riskScore ?? -1))
        #expect((0...100).contains(combo.riskScore ?? -1))
        #expect((field.riskScore ?? 100) < (combo.riskScore ?? 0))

        let pointer = step(.clickAt(elementID: "row", expectedFingerprint: "fixture"))
        #expect(ControlPolicy.evaluate(pointer).rule == .pointerReview)
        #expect(ControlPolicy.evaluate(pointer).refusal(approved: false) != nil)
    }

    @Test func actualNameFloorOutranksLowScore() {
        let activate = step(.press(elementID: "row", expectedFingerprint: "fixture"), label: "Preview")
        let safe = ControlPolicy.evaluate(activate, snapshot: snapshot(targetName: "Preview"))
        let risky = ControlPolicy.evaluate(activate, snapshot: snapshot(targetName: "DeleteAccount"))
        #expect(safe.verdict == .allow)
        #expect(risky.verdict == .confirm)
        #expect(risky.rule == .targetNameFloor)
        #expect(risky.riskScore == safe.riskScore)

        let type = step(.type(text: "Fixture", expectedFingerprint: "fixture"))
        let credential = ControlPolicy.evaluate(type, snapshot: snapshot(role: "AXTextField", focus: "Card number"))
        #expect(credential.rule == .targetNameFloor)
        #expect(credential.verdict == .confirm)
        let terminal = ControlPolicy.evaluate(type, snapshot: snapshot(role: "AXTextField"),
                                              bundleIdentifier: "com.apple.Terminal")
        #expect(terminal.verdict == .deny)
        #expect(terminal.rule == .shellTarget)
    }

    @Test func typeIntoReachesDeliveryAfterFocusingDescriptionOnlyField() throws {
        let role = "AXTextField"
        let capturedTitle = AXCandidateCapturePolicy.controlTitle(title: "", description: "Fixture Search")
        let focusedTitle = AXCandidateCapturePolicy.controlTitle(title: " \n", description: " Fixture Search ")
        #expect(capturedTitle == "Fixture Search")

        let delivered = try AXDesktopController.deliverToVerifiedFocus(
            role: role, title: focusedTitle, expectedRole: role, expectedTitle: capturedTitle
        ) { "Fixture text" }
        #expect(delivered == "Fixture text")
        #expect(throws: SaysoError.staleTarget) {
            try AXDesktopController.deliverToVerifiedFocus(
                role: role, title: "Other fixture", expectedRole: role, expectedTitle: capturedTitle
            ) { Issue.record("Stale field reached delivery") }
        }
    }

    @Test func auditRetainsDispatchFailureWithoutErrorDetail() throws {
        let marker = "Private-fixture-marker"
        let step = step(.type(text: marker, expectedFingerprint: marker), label: marker)
        let decision = ControlPolicy.evaluate(step)
        #expect(decision.verdict == .allow)
        let entry = ControlAuditEntry(step: step, decision: decision, dispatchFailed: true)
        let encoded = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(ControlAuditEntry.self, from: encoded)
        #expect(decoded == entry)
        #expect(decoded.dispatchFailed)
        #expect(decoded.decision?.verdict == .allow)
        #expect(decoded.result == "Control dispatch failed")
        #expect(!String(decoding: encoded, as: UTF8.self).contains(marker))
    }

    @Test func auditOmitsActionPayloadAndLegacyPersonalText() throws {
        let marker = "Private-fixture-marker"
        let action = DesktopAction.typeInto(elementID: marker, text: marker, expectedFingerprint: marker)
        let step = step(action, label: marker)
        let entry = ControlAuditEntry(
            step: step, effect: .observed, decision: ControlPolicy.evaluate(step), result: marker
        )
        let review = ControlAuditEntry(step: step, decision: ControlPolicy.evaluate(
            self.step(.clickAt(elementID: marker, expectedFingerprint: marker))
        ))
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let encoded = try encoder.encode(entry)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy["actionKind"] = nil
        legacy["action"] = try JSONSerialization.jsonObject(with: encoder.encode(action))
        legacy["beforeFingerprint"] = marker
        legacy["afterFingerprint"] = marker
        legacy["result"] = marker
        legacy["decision"] = nil
        let old = try decoder.decode(ControlAuditEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.actionKind == .typeInto)
        #expect(old.effect == .observed)
        #expect(old.result == marker)
        let persisted = try encoder.encode([entry, review, old])
        let json = String(decoding: persisted, as: UTF8.self)
        for banned in [marker, "Fingerprint", "elementID", "candidateTitle"] {
            #expect(!json.contains(banned))
        }
        let decoded = try decoder.decode([ControlAuditEntry].self, from: persisted)
        #expect(decoded.map(\.actionKind) == [.typeInto, .typeInto, .typeInto])
        #expect(decoded[0].decision == entry.decision)
        #expect(decoded[1].decision?.rule == .pointerReview)
        #expect(decoded[2].result == "observed text change")
    }

    private func step(_ action: DesktopAction, label: String? = nil) -> ControlPlanStep {
        .init(action: action, confidence: 1, reason: "Fixture", candidateTitle: label)
    }

    private func snapshot(role: String = "", focus: String? = nil, targetName: String = "Preview") -> DesktopSnapshot {
        .init(processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture window",
              focusedRole: role, focusedValue: "", isProtected: false,
              elements: [.init(id: "row", role: "AXButton", title: targetName)], focusedTitle: focus)
    }
}
