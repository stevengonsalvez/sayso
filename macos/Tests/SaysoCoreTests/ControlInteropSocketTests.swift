import Foundation
import Testing
@testable import SaysoCore

@Suite("Control interop socket")
struct ControlInteropSocketTests {
    @Test func framedRequestReachesAsyncHandler() throws {
        let path = "/tmp/sayso-interop-\(UUID().uuidString.prefix(8))/control.sock"
        let server = SaysoModuleSocketServer(path: path) { data in
            do {
                return try ControlInteropRequest.decode(data) == .observe
                    ? Data(#"{"v":1,"ok":true}"#.utf8) : Data(#"{"error":"invalid"}"#.utf8)
            } catch {
                return Data(#"{"error":"invalid"}"#.utf8)
            }
        }
        try server.start()
        let client = ControlInteropClient(socketPath: path)
        let response = try client.send(Data(#"{"v":1,"op":"observe"}"#.utf8))
        #expect(String(decoding: response, as: UTF8.self) == #"{"v":1,"ok":true}"#)
        let rejected = try client.send(Data(#"{"v":1,"op":"approve"}"#.utf8))
        #expect(String(decoding: rejected, as: UTF8.self) == #"{"error":"invalid"}"#)
        let permissions = try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)
        #expect(permissions.intValue & 0o777 == 0o600)
        let directory = (path as NSString).deletingLastPathComponent
        let directoryPermissions = try #require(FileManager.default.attributesOfItem(atPath: directory)[.posixPermissions] as? NSNumber)
        #expect(directoryPermissions.intValue & 0o777 == 0o700)
        withExtendedLifetime(server) {}
    }
}
