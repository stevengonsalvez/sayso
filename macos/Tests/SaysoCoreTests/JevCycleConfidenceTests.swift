import Foundation
import Testing
@testable import SaysoCore

@Suite("Jev cycle confidence validation")
struct JevCycleConfidenceTests {
    private let paths = [("CLICK", "click_target"), ("OPEN_APP", "app_target"), ("OPEN_URL", "url_target"), ("TYPE_TEXT", "type_target"), ("TYPE_TEXT", "type_from"), ("TYPE_TEXT", "type_to")]

    private func offer() -> JevCycleOffer {
        let snapshot = DesktopSnapshot(processIdentifier: 1234, applicationName: "Fixture", windowTitle: "Fixture", focusedRole: "AXWindow", focusedValue: "", isProtected: false, elements: [.init(id: "field", role: "AXTextField", title: "Field", supportsPress: true, supportsFocus: true)])
        let app = InstalledDesktopApplication(name: "Example", bundleIdentifier: "example.app", applicationURL: URL(fileURLWithPath: "/Applications/Example.app"))
        return JevControlBridge.makeCycleOffer(goal: "type hello in Field", snapshot: snapshot, recentActions: [], installedApplications: [app])
    }

    private func decision(_ operation: String, head: String, value: Any?) throws -> JevDecision {
        let choices = ["operation": operation, "click_target": "press:field", "app_target": "open:example.app", "url_target": "url:https://example.com", "type_target": "focus:field", "type_from": "w1", "type_to": "w1"]
        var answers = choices.mapValues { ["type": "choice", "choice": $0, "confidence": 0.9] as [String: Any] }
        answers[head]?["confidence"] = value
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        return try decoder.decode(JevDecision.self, from: JSONSerialization.data(withJSONObject: ["answers": answers]))
    }

    @Test("Invalid confidence fails before cycle mapping or uplift")
    func invalidConfidence() throws {
        let invalid: [Any?] = [nil, -0.01, 1.01, "NaN", "Infinity", "-Infinity"]
        for (operation, target) in paths {
            for head in ["operation", target] {
                for value in invalid {
                    let input = try decision(operation, head: head, value: value)
                    #expect(throws: JevDecisionError.self, "\(operation) \(head) \(String(describing: value))") {
                        try JevControlBridge.planCycleStep(from: input, offer: offer())
                    }
                }
            }
        }
        for operation in ["DONE", "BLOCKED", "WAIT", "PRESS_RETURN", "PRESS_ESCAPE", "SCROLL_DOWN", "SCROLL_UP"] {
            for value in invalid {
                let input = try decision(operation, head: "operation", value: value)
                #expect(throws: JevDecisionError.self) { try JevControlBridge.planCycleStep(from: input, offer: offer()) }
            }
        }
    }

    @Test("Valid boundary and ordinary confidences preserve cycle decisions")
    func validConfidence() throws {
        for (operation, head) in paths {
            for value in [0.0, 0.9, 1.0] {
                let input = try decision(operation, head: head, value: value)
                guard case let .execute(step, _) = try JevControlBridge.planCycleStep(from: input, offer: offer()) else {
                    Issue.record("Expected execution for \(operation) \(head) \(value)")
                    continue
                }
                if head == "app_target" || head == "url_target" {
                    #expect(step.confidence == min(0.9, value))
                }
            }
        }
        for (operation, expected) in [("DONE", JevCyclePlan.done), ("BLOCKED", .blocked), ("WAIT", .wait)] {
            let input = try decision(operation, head: "operation", value: 1.0)
            #expect(try JevControlBridge.planCycleStep(from: input, offer: offer()) == expected)
        }
    }
}
