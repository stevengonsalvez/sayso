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

private actor InteropGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    var count: Int { waiters.count }
    func release() { released = true; let pending = waiters; waiters = []; for waiter in pending { waiter.resume() } }
}

@Test func oversizedFramesGetStructuredFailure() throws {
    let path = "/tmp/sayso-interop-\(UUID().uuidString.prefix(8))/control.sock"
    let server = SaysoModuleSocketServer(path: path, maxFrameBytes: 16) { _ in Data() }
    try server.start()
    let response = try ControlInteropClient(socketPath: path).send(Data(repeating: 65, count: 17))
    #expect(String(decoding: response, as: UTF8.self) == #"{"error":"frame_too_large"}"#)
    withExtendedLifetime(server) {}
}

private func sendOffExecutor(_ client: ControlInteropClient, _ request: Data) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            do { continuation.resume(returning: try client.send(request)) }
            catch { continuation.resume(throwing: error) }
        }
    }
}

@Test func socketBoundsConcurrentHandlers() async throws {
    let path = "/tmp/sayso-interop-\(UUID().uuidString.prefix(8))/control.sock"
    let gate = InteropGate()
    let server = SaysoModuleSocketServer(path: path) { _ in
        await gate.wait()
        return Data(#"{"ok":true}"#.utf8)
    }
    try server.start()
    let client = ControlInteropClient(socketPath: path)
    let tasks = (0..<8).map { _ in Task { try await sendOffExecutor(client, Data("{}".utf8)) } }
    for _ in 0..<100 {
        if await gate.count == 8 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    guard await gate.count == 8 else {
        await gate.release()
        Issue.record("Handlers did not enter before deadline")
        return
    }
    let busy = try await sendOffExecutor(client, Data("{}".utf8))
    #expect(String(decoding: busy, as: UTF8.self) == #"{"error":"busy"}"#)
    await gate.release()
    for task in tasks { #expect(try await task.value == Data(#"{"ok":true}"#.utf8)) }
    withExtendedLifetime(server) {}
}

@Test func oversizedRepliesGetStructuredFailure() throws {
    let path = "/tmp/sayso-interop-\(UUID().uuidString.prefix(8))/control.sock"
    let server = SaysoModuleSocketServer(path: path, maxFrameBytes: 16) { _ in Data(repeating: 65, count: 17) }
    try server.start()
    let response = try ControlInteropClient(socketPath: path).send(Data("{}".utf8))
    #expect(String(decoding: response, as: UTF8.self) == #"{"error":"response_too_large"}"#)
    withExtendedLifetime(server) {}
}
