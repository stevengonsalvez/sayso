import Foundation
import Testing
@testable import SaysoCore

@MainActor
@Suite("Control interop adapter")
struct ControlInteropAdapterTests {
    private func snapshot(protected: Bool = false, title: String = "Button") -> DesktopSnapshot {
        DesktopSnapshot(processIdentifier: 12, applicationName: "Fixture", windowTitle: "Fixture", focusedRole: "AXWindow", focusedValue: "private", isProtected: protected, elements: [.init(id: "button", role: "AXButton", title: title)])
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func approved(_ adapter: ControlInteropAdapter, _ request: Data) throws -> Data {
        let pending = try json(adapter.handle(request))
        let token = try #require(pending["approval"] as? String)
        var object = try json(request)
        object["approval"] = token
        return adapter.handle(try JSONSerialization.data(withJSONObject: object))
    }

    @Test func rejectsDisabledAndProtectedWithoutExportingValues() throws {
        var allowed = false
        var current = snapshot()
        var runs = 0
        let adapter = ControlInteropAdapter(isAllowed: { allowed }, authorizationContext: { "Fixture" }, requestAuthorization: { _, respond in respond(true) }, capture: { current }, act: { _, _, _, _ in }, runTask: { _, _ in runs += 1 })
        let request = Data(#"{"v":1,"op":"observe"}"#.utf8)
        #expect(try json(adapter.handle(Data("not json".utf8)))["error"] as? String == "invalid")
        #expect(try json(adapter.handle(request))["error"] as? String == "unavailable")
        #expect(try json(adapter.handle(Data(#"{"v":1,"op":"run_task","goal":"Fixture"}"#.utf8)))["error"] as? String == "unavailable")
        #expect(runs == 0)
        allowed = true
        current = snapshot(protected: true)
        #expect(try json(approved(adapter, request))["error"] as? String == "unavailable")
        current = snapshot()
        let result = try approved(adapter, request)
        #expect(!String(decoding: result, as: UTF8.self).contains("private"))
        #expect(try json(result)["snapshot"] != nil)
    }

    @Test func onlyFreshObservedTargetsReachTheApp() throws {
        var current = snapshot()
        var calls = 0
        let adapter = ControlInteropAdapter(isAllowed: { true }, authorizationContext: { "Fixture" }, requestAuthorization: { _, respond in respond(true) }, capture: { current }, act: { _, _, _, _ in calls += 1 }, runTask: { _, _ in })
        let observed = try json(approved(adapter, Data(#"{"v":1,"op":"observe"}"#.utf8)))
        let id = try #require(observed["snapshot"] as? String)
        let elements = try #require(observed["elements"] as? [[String: Any]])
        let elementID = try #require(elements.first?["id"] as? String)
        #expect(elementID != "button")
        let request = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "act", "snapshot": id, "element": elementID, "action": "press"])
        current = snapshot(protected: true)
        #expect(try json(approved(adapter, request))["error"] as? String == "stale_target")
        #expect(calls == 0)
        #expect(try json(approved(adapter, request))["error"] as? String == "stale_target")
    }

    @Test func approvalIsLocalBoundSingleUseAndExpires() throws {
        var now = Date(timeIntervalSince1970: 100)
        var decision: (@MainActor (Bool) -> Void)?
        var captures = 0
        let adapter = ControlInteropAdapter(isAllowed: { true }, authorizationContext: { "Fixture" }, requestAuthorization: { _, respond in decision = respond }, capture: { captures += 1; return snapshot() }, act: { _, _, _, _ in }, runTask: { _, _ in }, now: { now })
        let request = Data(#"{"v":1,"op":"observe"}"#.utf8)
        let pending = try json(adapter.handle(request))
        let token = try #require(pending["approval"] as? String)
        #expect(captures == 0)
        let changed = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "run_task", "goal": "Fixture", "approval": token])
        #expect(try json(adapter.handle(changed))["error"] as? String == "invalid_approval")
        let retry = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "observe", "approval": token])
        #expect(try json(adapter.handle(retry))["status"] as? String == "approval_pending")
        decision?(false)
        #expect(try json(adapter.handle(retry))["error"] as? String == "denied")
        #expect(captures == 0)
        #expect(try json(adapter.handle(retry))["error"] as? String == "invalid_approval")
        let second = try json(adapter.handle(request))
        let secondToken = try #require(second["approval"] as? String)
        decision?(true)
        now.addTimeInterval(61)
        let expired = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "observe", "approval": secondToken])
        #expect(try json(adapter.handle(expired))["error"] as? String == "approval_expired")
        #expect(captures == 0)
    }
    @Test func approvalCannotFollowAChangedTargetOrRevocation() throws {
        var context = "first"
        var respond: (@MainActor (Bool) -> Void)?
        var captures = 0
        let adapter = ControlInteropAdapter(isAllowed: { true }, authorizationContext: { context },
            requestAuthorization: { _, callback in respond = callback }, capture: { captures += 1; return snapshot() },
            act: { _, _, _, _ in }, runTask: { _, _ in })
        let request = Data(#"{"v":1,"op":"observe"}"#.utf8)
        let pending = try json(adapter.handle(request))
        let token = try #require(pending["approval"] as? String)
        respond?(true)
        context = "second"
        let retry = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "observe", "approval": token])
        #expect(try json(adapter.handle(retry))["error"] as? String == "stale_target")
        #expect(captures == 0)
        let fresh = try json(adapter.handle(request))
        let freshToken = try #require(fresh["approval"] as? String)
        adapter.revoke()
        respond?(true)
        let revoked = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "observe", "approval": freshToken])
        #expect(try json(adapter.handle(revoked))["error"] as? String == "invalid_approval")
        #expect(captures == 0)
    }

    @Test func expiredPendingApprovalRecoversAndRejectsLateResponse() throws {
        var now = Date(timeIntervalSince1970: 100)
        var callbacks: [@MainActor (Bool) -> Void] = []
        var captures = 0
        let adapter = ControlInteropAdapter(isAllowed: { true }, authorizationContext: { "Fixture" },
            requestAuthorization: { _, respond in callbacks.append(respond) },
            capture: { captures += 1; return snapshot() }, act: { _, _, _, _ in }, runTask: { _, _ in }, now: { now })
        let request = Data(#"{"v":1,"op":"observe"}"#.utf8)
        let first = try json(adapter.handle(request))
        let old = try #require(first["approval"] as? String)
        now.addTimeInterval(61)
        let expired = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "observe", "approval": old])
        #expect(try json(adapter.handle(expired))["error"] as? String == "approval_expired")
        let fresh = try json(adapter.handle(request))
        let token = try #require(fresh["approval"] as? String)
        #expect(token != old)
        callbacks[0](true)
        let retry = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "observe", "approval": token])
        #expect(try json(adapter.handle(retry))["status"] as? String == "approval_pending")
        #expect(try json(adapter.handle(expired))["error"] as? String == "invalid_approval")
        callbacks[1](true)
        #expect(try json(adapter.handle(retry))["snapshot"] != nil)
        #expect(captures == 1)
    }

    @Test func unavailableApprovalHostDoesNotRequestConsent() throws {
        var hostAvailable = false
        var prompts = 0
        let adapter = ControlInteropAdapter(isAllowed: { hostAvailable }, authorizationContext: { "Fixture" },
            requestAuthorization: { _, respond in prompts += 1; respond(true) }, capture: { snapshot() },
            act: { _, _, _, _ in }, runTask: { _, _ in })
        let request = Data(#"{"v":1,"op":"observe"}"#.utf8)
        #expect(try json(adapter.handle(request))["error"] as? String == "unavailable")
        #expect(prompts == 0)
        hostAvailable = true
        #expect(try json(adapter.handle(request))["status"] as? String == "approval_pending")
        #expect(prompts == 1)
    }

}
