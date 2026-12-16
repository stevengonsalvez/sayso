import Darwin
import Foundation

public enum ControlInteropEndpoint {
    public static let socketPath = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SaysoNotch/Control/control.sock").path
}

public struct ControlInteropClient: Sendable {
    public let socketPath: String
    public init(socketPath: String = ControlInteropEndpoint.socketPath) { self.socketPath = socketPath }

    public func send(_ request: Data) throws -> Data {
        let limit = SaysoModuleSocketServer.defaultMaxFrameBytes
        guard request.count <= limit else { throw SaysoError.invalidAction("Control request too large") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SaysoError.unavailable("Control socket") }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw SaysoError.invalidAction("Control socket path is too long") }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { destination in
                for index in bytes.indices { destination[index] = CChar(bitPattern: bytes[index]) }
                destination[bytes.count] = 0
            }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { throw SaysoError.unavailable("Control socket") }
        var length = UInt32(request.count).bigEndian
        let frame = withUnsafeBytes(of: &length) { Data($0) } + request
        try frame.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: sent), buffer.count - sent)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw SaysoError.unavailable("Control socket") }
                sent += count
            }
        }
        func readBytes(_ count: Int) throws -> Data {
            var bytes = [UInt8](repeating: 0, count: count)
            var received = 0
            while received < count {
                let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: received), count - received) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw SaysoError.unavailable("Control socket") }
                received += n
            }
            return Data(bytes)
        }
        let header = try readBytes(4)
        let responseLength = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard responseLength <= limit else { throw SaysoError.invalidAction("Control response too large") }
        return try readBytes(responseLength)
    }
}
