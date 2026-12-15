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

    @Test func rejectsDisabledAndProtectedWithoutExportingValues() throws {
        var allowed = false
        var current = snapshot()
        let adapter = ControlInteropAdapter(isAllowed: { allowed }, capture: { current }, act: { _, _, _ in }, runTask: { _ in })
        let request = Data(#"{"v":1,"op":"observe"}"#.utf8)
        #expect(try json(adapter.handle(request))["error"] as? String == "unavailable")
        allowed = true
        current = snapshot(protected: true)
        #expect(try json(adapter.handle(request))["error"] as? String == "unavailable")
        current = snapshot()
        let result = adapter.handle(request)
        #expect(!String(decoding: result, as: UTF8.self).contains("private"))
        #expect(try json(result)["snapshot"] != nil)
    }

    @Test func onlyFreshObservedTargetsReachTheApp() throws {
        var current = snapshot()
        var calls = 0
        let adapter = ControlInteropAdapter(isAllowed: { true }, capture: { current }, act: { _, _, _ in calls += 1 }, runTask: { _ in })
        let observed = try json(adapter.handle(Data(#"{"v":1,"op":"observe"}"#.utf8)))
        let id = try #require(observed["snapshot"] as? String)
        let elements = try #require(observed["elements"] as? [[String: Any]])
        let elementID = try #require(elements.first?["id"] as? String)
        #expect(elementID != "button")
        let request = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "act", "snapshot": id, "element": elementID, "action": "press"])
        current = snapshot(title: "Changed")
        #expect(try json(adapter.handle(request))["error"] as? String == "stale_target")
        #expect(calls == 0)
        #expect(try json(adapter.handle(request))["error"] as? String == "stale_target")
    }
}
