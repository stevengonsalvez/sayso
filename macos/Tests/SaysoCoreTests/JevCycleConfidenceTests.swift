import Foundation
import Testing
@testable import SaysoCore

@Suite("Jev cycle confidence validation")
struct JevCycleConfidenceTests {
    private let paths = [("CLICK", "click_target"), ("OPEN_APP", "app_target"), ("OPEN_URL", "url_target"), ("TYPE_TEXT", "type_target"), ("TYPE_TEXT", "type_from"), ("TYPE_TEXT", "type_to")]

    private let choices = [
        "click_target": "press:field", "app_target": "open:example.app",
        "url_target": "url:https://example.com/", "type_target": "focus:field",
        "type_from": "w1", "type_to": "w1",
    ]
    private let directOperations = ["DONE", "BLOCKED", "WAIT", "PRESS_RETURN", "PRESS_ESCAPE", "SCROLL_DOWN", "SCROLL_UP"]

    private func offer(goal: String = "type hello in Field and open https://example.com/") -> JevCycleOffer {
        let snapshot = DesktopSnapshot(processIdentifier: 1234, applicationName: "Fixture", windowTitle: "Fixture", focusedRole: "AXWindow", focusedValue: "", isProtected: false, elements: [.init(id: "field", role: "AXTextField", title: "Field", supportsPress: true, supportsFocus: true)])
        let app = InstalledDesktopApplication(name: "Example", bundleIdentifier: "example.app", applicationURL: URL(fileURLWithPath: "/Applications/Example.app"))
        return JevControlBridge.makeCycleOffer(goal: goal, snapshot: snapshot, recentActions: [], installedApplications: [app])
    }

    private func verifiedOffer() throws -> JevCycleOffer {
        let request = offer()
        for operation in paths.map(\.0) + directOperations {
            try #require(request.operations[operation] != nil, "Fixture must offer \(operation)")
        }
        for (head, candidate) in choices {
            try #require(request.heads[head]?[candidate] != nil, "Fixture must offer \(candidate) in \(head)")
        }
        return request
    }

    private func decision(_ operation: String, head: String, value: Any?) throws -> JevDecision {
        var answers = choices.mapValues { ["type": "choice", "choice": $0, "confidence": 0.9] as [String: Any] }
        answers["operation"] = ["type": "choice", "choice": operation, "confidence": 0.9]
        answers[head]?["confidence"] = value
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        return try decoder.decode(JevDecision.self, from: JSONSerialization.data(withJSONObject: ["answers": answers]))
    }

    @Test("Invalid confidence fails before cycle mapping or uplift")
    func invalidConfidence() throws {
        let offered = try verifiedOffer()
        let invalid: [Any?] = [nil, -0.01, 1.01, "NaN", "Infinity", "-Infinity"]
        for (operation, target) in paths {
            for head in ["operation", target] {
                for value in invalid {
                    let input = try decision(operation, head: head, value: value)
                    #expect(throws: JevDecisionError.self, "\(operation) \(head) \(String(describing: value))") {
                        try JevControlBridge.planCycleStep(from: input, offer: offered)
                    }
                }
            }
        }
        for operation in directOperations {
            for value in invalid {
                let input = try decision(operation, head: "operation", value: value)
                #expect(throws: JevDecisionError.self) { try JevControlBridge.planCycleStep(from: input, offer: offered) }
            }
        }
    }

    @Test("Valid boundary and ordinary confidences preserve cycle decisions")
    func validConfidence() throws {
        let offered = try verifiedOffer()
        for (operation, head) in paths {
            for value in [0.0, 0.9, 1.0] {
                let input = try decision(operation, head: head, value: value)
                guard case let .execute(step, _) = try JevControlBridge.planCycleStep(from: input, offer: offered) else {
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
            #expect(try JevControlBridge.planCycleStep(from: input, offer: offered) == expected)
        }
    }

    @Test func rejectsUnofferedURLWithValidConfidence() throws {
        let offered = offer(goal: "open https://example.org/")
        try #require(offered.heads["url_target"]?["url:https://example.org/"] != nil)
        let input = try decision("OPEN_URL", head: "url_target", value: 1.0)
        #expect(throws: JevDecisionError.invalidResponse) {
            try JevControlBridge.planCycleStep(from: input, offer: offered)
        }
    }
}
