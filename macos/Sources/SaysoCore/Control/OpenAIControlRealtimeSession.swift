import Foundation

public struct ControlRealtimeProposal: Equatable, Sendable {
    public let id: String
    public let goal: String

    package init(id: String, goal: String) {
        self.id = id
        self.goal = goal
    }

    static func acceptsGoal(_ goal: String) -> Bool {
        guard !goal.isEmpty, goal.utf8.count <= 512, !goal.contains("://"),
              !goal.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return false }
        return !goal.unicodeScalars.contains { scalar in
            return switch scalar.value {
            case 0x061C, 0x200E ... 0x200F, 0x202A ... 0x202E, 0x2066 ... 0x2069: true
            default: false
            }
        }
    }
}

public enum ControlRealtimeTaskResult: String, Sendable {
    case completed, failed, cancelled, declined
}

@MainActor
protocol ControlRealtimeSocket: AnyObject {
    func open()
    func send(_ message: String) async throws
    func receive() async throws -> String
    func close()
}

private final class RealtimeNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

@MainActor
private final class OpenAIControlRealtimeSocket: ControlRealtimeSocket {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask

    init(apiKey: String) throws {
        guard !apiKey.isEmpty, apiKey.utf8.allSatisfy({ (33 ... 126).contains($0) }),
              let url = URL(string: "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1-mini") else {
            throw SaysoError.unavailable("Configure an OpenAI API key for Live voice.")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = OpenAIControlRealtimeSession.maximumDurationSeconds
        session = URLSession(configuration: configuration, delegate: RealtimeNoRedirects(), delegateQueue: nil)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 128 * 1024
    }

    func open() { socket.resume() }
    func send(_ message: String) async throws { try await socket.send(.string(message)) }
    func receive() async throws -> String {
        switch try await socket.receive() {
        case let .string(message): return message
        case let .data(data):
            guard let message = String(data: data, encoding: .utf8) else { throw RealtimeError.invalidEvent }
            return message
        @unknown default: throw RealtimeError.invalidEvent
        }
    }
    func close() {
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

private enum RealtimeError: Error { case invalidEvent, queueFull }

/// Tags admitted audio so a queued frame cannot survive a pause between turns.
private final class RealtimeAudioGate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var open = false

    var activeEpoch: UInt64? { lock.withLock { open ? epoch : nil } }

    func setOpen(_ enabled: Bool) {
        lock.withLock {
            if enabled, !open { epoch += 1 }
            open = enabled
        }
    }
}

/// One authenticated voice session. The only tool proposes a task for human review.
/// https://developers.openai.com/api/docs/guides/realtime-conversations
@MainActor
public final class OpenAIControlRealtimeSession {
    public static let sampleRate = 24_000
    fileprivate static let maximumDurationSeconds: TimeInterval = 300
    public static let maximumDuration: Duration = .seconds(maximumDurationSeconds)
    private enum Outbound: Sendable { case audio(Data, epoch: UInt64), message(String) }
    private enum Response: Equatable { case task, feedback }
    private struct Event: Decodable {
        struct Turn: Decodable {
            let id: String
            let status: String
            let output: [Item]?
        }
        struct Item: Decodable {
            let type: String
            let status: String?
            let name: String?
            let call_id: String?
            let arguments: String?
            let content: [Content]?
        }
        struct Content: Decodable {
            let type: String
            let text: String?
        }
        let type: String
        let response: Turn?
        let item_id: String?
    }

    private let socket: any ControlRealtimeSocket
    private let handshakeLimit: Duration
    private let outgoing = AsyncStream<Outbound>.makeStream(bufferingPolicy: .bufferingOldest(32))
    private let audioGate = RealtimeAudioGate()
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var handshakeTimeout: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var isOpen = false
    private var ready = false
    private var response: Response?
    private var activeResponseID: String?
    private var lastInputID: String?
    private var clearingAudio = false
    private var pendingCall: String?
    private var handledCalls = Set<String>()
    private var onReady: (() -> Void)?
    private var onProposal: ((ControlRealtimeProposal) -> Void)?
    private var onFeedback: ((String) -> Void)?
    private var onEnd: ((String) -> Void)?

    public convenience init(apiKey: String, microphoneConsent: Bool) throws {
        guard microphoneConsent else { throw SaysoError.unavailable("Allow sharing microphone audio with OpenAI.") }
        try self.init(socket: OpenAIControlRealtimeSocket(apiKey: apiKey))
    }

    init(socket: any ControlRealtimeSocket, handshakeLimit: Duration = .seconds(30)) {
        self.socket = socket
        self.handshakeLimit = handshakeLimit
    }

    public func start(
        onReady: @escaping () -> Void,
        onProposal: @escaping (ControlRealtimeProposal) -> Void,
        onFeedback: @escaping (String) -> Void,
        onEnd: @escaping (String) -> Void
    ) {
        guard !isOpen, reader == nil else { return }
        isOpen = true
        self.onReady = onReady
        self.onProposal = onProposal
        self.onFeedback = onFeedback
        self.onEnd = onEnd
        socket.open()
        writer = Task { [weak self, outgoing, socket, audioGate] in
            do {
                try await socket.send(Self.configuration())
                for await event in outgoing.stream {
                    guard !Task.isCancelled, self?.isOpen == true else { return }
                    switch event {
                    case let .audio(bytes, epoch):
                        guard audioGate.activeEpoch == epoch else { continue }
                        try await socket.send(Self.encode([
                            "type": "input_audio_buffer.append", "audio": bytes.base64EncodedString(),
                        ]))
                    case let .message(json):
                        try await socket.send(json)
                    }
                }
            } catch {
                self?.fail("Live voice connection closed.")
            }
        }
        reader = Task { [weak self, socket] in
            do {
                while let self, self.isOpen, !Task.isCancelled {
                    let frame = try await socket.receive()
                    guard self.isOpen, !Task.isCancelled else { return }
                    try self.receive(frame)
                }
            } catch {
                self?.fail("Live voice connection closed or returned an invalid event.")
            }
        }
        handshakeTimeout = Task { [weak self, handshakeLimit] in
            try? await Task.sleep(for: handshakeLimit)
            guard !Task.isCancelled, let self, !self.ready else { return }
            self.fail("Live voice could not connect in time.")
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.maximumDuration)
            guard !Task.isCancelled else { return }
            self?.fail("Live voice reached its five-minute limit.")
        }
    }

    public var audioSink: @Sendable (Data) -> Void {
        let continuation = outgoing.continuation
        let gate = audioGate
        return { [weak self] bytes in
            guard !bytes.isEmpty, bytes.count <= 16_384, let epoch = gate.activeEpoch else { return }
            if case .dropped = continuation.yield(.audio(bytes, epoch: epoch)) {
                continuation.finish()
                Task { @MainActor [weak self] in self?.fail("Live voice audio could not keep up.") }
            }
        }
    }

    public func complete(_ proposal: ControlRealtimeProposal, result: ControlRealtimeTaskResult) {
        guard isOpen, pendingCall == proposal.id else { return }
        pendingCall = nil
        do {
            try enqueue([
                "type": "conversation.item.create",
                "item": ["type": "function_call_output", "call_id": proposal.id,
                         "output": try Self.encode(["result": result.rawValue])],
            ])
            try requestResponse(.feedback)
        } catch {
            fail("Could not return the Control result to Live voice.")
        }
    }

    public func stop() {
        guard isOpen else { return }
        isOpen = false
        ready = false
        audioGate.setOpen(false)
        pendingCall = nil
        onReady = nil
        onProposal = nil
        onFeedback = nil
        onEnd = nil
        outgoing.continuation.finish()
        writer?.cancel()
        reader?.cancel()
        handshakeTimeout?.cancel()
        timeout?.cancel()
        socket.close()
    }

    private func receive(_ frame: String) throws {
        guard frame.utf8.count <= 128 * 1024 else { throw RealtimeError.invalidEvent }
        let event = try JSONDecoder().decode(Event.self, from: Data(frame.utf8))
        switch event.type {
        case "error": throw RealtimeError.invalidEvent
        case "session.updated":
            guard !ready else { return }
            ready = true
            handshakeTimeout?.cancel()
            audioGate.setOpen(true)
            onReady?()
        case "input_audio_buffer.committed":
            guard ready, let inputID = event.item_id, !inputID.isEmpty, inputID.utf8.count <= 128 else {
                throw RealtimeError.invalidEvent
            }
            guard inputID != lastInputID else { return }
            guard audioGate.activeEpoch != nil, response == nil, pendingCall == nil else {
                try enqueue(["type": "conversation.item.delete", "item_id": inputID])
                return
            }
            lastInputID = inputID
            audioGate.setOpen(false)
            try requestResponse(.task)
        case "input_audio_buffer.cleared":
            guard clearingAudio else { return }
            clearingAudio = false
            audioGate.setOpen(true)
        case "response.created":
            guard response != nil, activeResponseID == nil, let turn = event.response else { return }
            activeResponseID = turn.id
        case "response.done":
            guard let turn = event.response, let kind = response, turn.id == activeResponseID else { return }
            response = nil
            activeResponseID = nil
            guard turn.status == "completed" else {
                try clearBeforeListening()
                return
            }
            guard let output = turn.output else { throw RealtimeError.invalidEvent }
            let calls = output.filter { $0.type == "function_call" }
            if calls.isEmpty {
                let text = output.compactMap(\.content).flatMap { $0 }
                    .filter { $0.type == "output_text" }.compactMap(\.text).joined(separator: "\n")
                if !text.isEmpty { onFeedback?(String(text.prefix(500))) }
                try clearBeforeListening()
            } else {
                guard kind == .task, calls.count == 1, let item = calls.first else { throw RealtimeError.invalidEvent }
                try propose(item)
            }
        default: break
        }
    }

    private func propose(_ item: Event.Item) throws {
        guard item.status == "completed", item.name == "task",
              let id = item.call_id, !id.isEmpty, id.utf8.count <= 128,
              let arguments = item.arguments, arguments.utf8.count <= 2048,
              let fields = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: String],
              fields.count == 1, let rawGoal = fields["goal"] else { throw RealtimeError.invalidEvent }
        let goal = rawGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ControlRealtimeProposal.acceptsGoal(goal) else { throw RealtimeError.invalidEvent }
        guard !handledCalls.contains(id), handledCalls.count < 40 else { throw RealtimeError.invalidEvent }
        handledCalls.insert(id)
        pendingCall = id
        onProposal?(.init(id: id, goal: goal))
    }

    private func requestResponse(_ kind: Response) throws {
        response = kind
        try enqueue([
            "type": "response.create",
            "response": ["output_modalities": ["text"], "tool_choice": kind == .task ? "auto" : "none"],
        ])
    }

    private func clearBeforeListening() throws {
        clearingAudio = true
        try enqueue(["type": "input_audio_buffer.clear"])
    }

    private func enqueue(_ event: [String: Any]) throws {
        guard case .enqueued = outgoing.continuation.yield(.message(try Self.encode(event))) else {
            throw RealtimeError.queueFull
        }
    }

    private func fail(_ message: String) {
        guard isOpen else { return }
        let finish = onEnd
        stop()
        finish?(message)
    }

    private static func encode(_ event: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    }

    private static func configuration() throws -> String {
        try encode([
            "type": "session.update",
            "session": [
                "type": "realtime",
                "output_modalities": ["text"],
                "max_output_tokens": 512,
                "instructions": "Listen for an explicit desktop task. Propose at most one task per turn. A person reviews it before Control can act. Report the result briefly and wait for another spoken request.",
                "audio": ["input": [
                    "format": ["type": "audio/pcm", "rate": sampleRate],
                    "turn_detection": ["type": "server_vad", "create_response": false, "interrupt_response": false],
                ]],
                "tools": [[
                    "type": "function", "name": "task",
                    "description": "Propose one desktop goal for the user to review.",
                    "parameters": [
                        "type": "object", "properties": ["goal": ["type": "string"]],
                        "required": ["goal"], "additionalProperties": false,
                    ],
                ]],
            ],
        ])
    }
}
