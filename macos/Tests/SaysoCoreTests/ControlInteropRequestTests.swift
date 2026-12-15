import Foundation
import Testing
@testable import SaysoCore

@Suite("Control interop request validation")
struct ControlInteropRequestTests {
    private func parse(_ json: String) throws -> ControlInteropRequest {
        try ControlInteropRequest.decode(Data(json.utf8))
    }

    @Test func acceptsOnlyExplicitCommands() throws {
        #expect(try parse(#"{"v":1,"op":"observe"}"#) == .observe)
        #expect(try parse(#"{"v":1,"op":"act","snapshot":"s","element":"e","action":"press"}"#) == .act(snapshot: "s", element: "e", action: .press))
        #expect(try parse(#"{"v":1,"op":"run_task","goal":"Open Calculator"}"#) == .runTask(goal: "Open Calculator"))
    }

    @Test func rejectsApprovalModeMalformedAndUnboundedInputs() {
        for json in [
            #"{"v":true,"op":"observe"}"#,
            #"{"v":2,"op":"observe"}"#,
            #"{"v":1,"op":"approve"}"#,
            #"{"v":1,"op":"observe","mode":"drive"}"#,
            #"{"v":1,"op":"act","snapshot":"s","element":"e","action":"press","approved":true}"#,
            #"{"v":1,"op":"act","snapshot":"s","element":"e","action":"click_at"}"#,
            #"{"v":1,"op":"run_task","goal":" "}"#,
            "not json",
            "{\"v\":1,\"op\":\"run_task\",\"goal\":\"\(String(repeating: "a", count: 4097))\"}"
        ] {
            #expect(throws: (any Error).self) { try parse(json) }
        }
    }
}
