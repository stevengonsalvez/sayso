import Foundation
import Testing
@testable import SaysoCore

private final class StdioBundleToken: NSObject {}

@Suite("Control MCP stdio")
struct ControlInteropStdioTests {
    @Test func stdioRequestReachesLocalSocket() throws {
        let path = "/tmp/sayso-interop-\(UUID().uuidString.prefix(8))/control.sock"
        let server = SaysoModuleSocketServer(path: path) { request in
            guard (try? ControlInteropRequest.decode(request)) == .observe else { return Data(#"{"error":"invalid"}"#.utf8) }
            return Data(#"{"v":1,"status":"fixture"}"#.utf8)
        }
        try server.start()
        var location = Bundle(for: StdioBundleToken.self).bundleURL.standardizedFileURL.deletingLastPathComponent()
        var binary: URL?
        for _ in 0..<6 {
            let candidate = location.appendingPathComponent("sayso-mcp")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { binary = candidate; break }
            location.deleteLastPathComponent()
        }
        let executable = try #require(binary)
        let process = Process()
        process.executableURL = executable
        var environment = ProcessInfo.processInfo.environment
        environment["SAYSO_MCP_TEST_SOCKET"] = path
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 10)
        watchdog.setEventHandler { if process.isRunning { process.terminate() } }
        watchdog.resume()
        defer { watchdog.cancel() }
        input.fileHandleForWriting.write(Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"observe","arguments":{}}}"#.utf8) + Data([10]))
        try input.fileHandleForWriting.close()
        let response = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let object = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try #require(object["result"] as? [String: Any])
        let structured = try #require(result["structuredContent"] as? [String: Any])
        #expect(structured["status"] as? String == "fixture")
        #expect(result["isError"] as? Bool == false)
        withExtendedLifetime(server) {}
    }
}
