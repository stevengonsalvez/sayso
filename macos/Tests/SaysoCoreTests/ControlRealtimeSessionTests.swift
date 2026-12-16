import Foundation
import Testing
@testable import SaysoCore

@Suite
struct ControlRealtimeSessionTests {
    @MainActor
    @Test func noSocketIsCreatedWithoutMicrophoneConsent() {
        #expect(throws: SaysoError.self) {
            try OpenAIControlRealtimeSession(apiKey: "fixture-key", microphoneConsent: false)
        }
    }

    @MainActor
    @Test(arguments: ["\u{202E}", "\u{2067}", "\u{200F}"])
    func bidiControlsCloseSessionBeforeReview(control: String) async throws {
        let socket = FixtureRealtimeSocket()
        let realtime = OpenAIControlRealtimeSession(socket: socket)
        var proposals: [ControlRealtimeProposal] = []
        var failure: String?
        realtime.start(onReady: {}, onProposal: { proposals.append($0) }, onFeedback: { _ in }, onEnd: { failure = $0 })
        defer { realtime.stop() }

        try await waitUntil { socket.count("session.update") == 1 }
        socket.event(#"{"type":"session.updated"}"#)
        socket.speech("bidi-input")
        try await waitUntil { socket.count("response.create") == 1 }
        socket.created("bidi-response")
        socket.done("bidi-response", call: "bidi-call", goal: "review \(control)sample")

        try await waitUntil { failure != nil }
        #expect(proposals.isEmpty)
        #expect(socket.closes == 1)
        #expect(socket.count("conversation.item.create") == 0)
    }

    @MainActor
    @Test func handshakeEndsWithoutSessionUpdate() async throws {
        let socket = FixtureRealtimeSocket()
        let realtime = OpenAIControlRealtimeSession(socket: socket, handshakeLimit: .milliseconds(20))
        var ready = false
        var failure: String?
        realtime.start(onReady: { ready = true }, onProposal: { _ in }, onFeedback: { _ in }, onEnd: { failure = $0 })
        defer { realtime.stop() }

        try await waitUntil { failure != nil }
        #expect(failure == "Live voice could not connect in time.")
        #expect(!ready)
        #expect(socket.closes == 1)
        #expect(socket.count("input_audio_buffer.append") == 0)
    }

    @MainActor
    @Test func readySessionSurvivesHandshakeDeadline() async throws {
        let socket = FixtureRealtimeSocket()
        let realtime = OpenAIControlRealtimeSession(socket: socket, handshakeLimit: .milliseconds(20))
        var ready = false
        var failure: String?
        socket.event(#"{"type":"session.updated"}"#)
        realtime.start(onReady: { ready = true }, onProposal: { _ in }, onFeedback: { _ in }, onEnd: { failure = $0 })
        defer { realtime.stop() }

        try await waitUntil { ready }
        try await Task.sleep(for: .milliseconds(60))
        realtime.audioSink(Data([0, 1]))
        try await waitUntil { socket.count("input_audio_buffer.append") == 1 }
        #expect(socket.closes == 0)
        #expect(failure == nil)
    }

    @MainActor
    @Test func repeatedToolCallEndsSessionWithoutASecondProposal() async throws {
        let socket = FixtureRealtimeSocket()
        let realtime = OpenAIControlRealtimeSession(socket: socket)
        var proposals: [ControlRealtimeProposal] = []
        var failure: String?
        realtime.start(onReady: {}, onProposal: { proposals.append($0) }, onFeedback: { _ in }, onEnd: { failure = $0 })
        defer { realtime.stop() }
        try await waitUntil { socket.count("session.update") == 1 }
        socket.event(#"{"type":"session.updated"}"#)
        socket.speech("first")
        try await waitUntil { socket.count("response.create") == 1 }
        socket.created("first")
        socket.done("first", call: "duplicate", goal: "scroll down")
        try await waitUntil { proposals.count == 1 }
        realtime.complete(try #require(proposals.first), result: .declined)
        try await waitUntil { socket.count("response.create") == 2 }
        socket.created("feedback")
        socket.textDone("feedback", text: "Task declined")
        try await waitUntil { socket.count("input_audio_buffer.clear") == 1 }
        socket.event(#"{"type":"input_audio_buffer.cleared"}"#)
        socket.speech("second")
        try await waitUntil { socket.count("response.create") == 3 }
        socket.created("second")
        socket.done("second", call: "duplicate", goal: "next tab")

        try await waitUntil { failure != nil }
        #expect(socket.closes == 1)
        #expect(proposals.map(\.goal) == ["scroll down"])
        #expect(socket.count("conversation.item.create") == 1)
    }

    @MainActor
    @Test func twoTurnsUseOneSocketAndOnlyReviewedTasksReachControl() async throws {
        let socket = FixtureRealtimeSocket()
        let realtime = OpenAIControlRealtimeSession(socket: socket)
        var preview = ControlLiveVoicePreview()
        let session = preview.begin(enabled: true, microphoneConsent: true)
        let id = try #require(session)
        var submitted: [String] = []
        var failure: String?
        realtime.start(
            onReady: { preview.started(id) },
            onProposal: { preview.offer($0, session: id) },
            onFeedback: { preview.feedback($0, session: id) },
            onEnd: { failure = $0 }
        )
        defer { realtime.stop() }

        try await waitUntil { socket.count("session.update") == 1 }
        socket.event(#"{"type":"session.updated"}"#)
        try await waitUntil { preview.phase == .listening }
        realtime.audioSink(Data([0, 1, 2, 3]))
        try await waitUntil { socket.count("input_audio_buffer.append") == 1 }

        socket.speech("item_one")
        try await waitUntil { socket.count("response.create") == 1 }
        socket.created("one")
        socket.event(#"{"type":"response.function_call_arguments.delta","delta":"scroll"}"#)
        socket.done("one", call: "a", goal: "scroll down")
        try await waitUntil { preview.phase == .review }
        realtime.audioSink(Data([4, 5]))
        socket.speech("item_while_reviewing")
        try await waitUntil { socket.lastDeletion == "item_while_reviewing" }
        #expect(socket.count("input_audio_buffer.append") == 1)
        #expect(socket.count("response.create") == 1)
        #expect(submitted.isEmpty)
        let approved = preview.submit()
        let first = try #require(approved)
        submitted.append(first.goal)
        #expect(preview.submit() == nil)
        #expect(socket.count("conversation.item.create") == 0)
        let completed = preview.settled()
        realtime.complete(try #require(completed), result: .completed)
        try await waitUntil { socket.count("response.create") == 2 }
        #expect(socket.lastToolOutput?["call_id"] as? String == "a")
        #expect(socket.lastToolOutput?["output"] as? String == #"{"result":"completed"}"#)
        #expect(socket.lastResponse?["tool_choice"] as? String == "none")
        socket.created("feedback")
        socket.textDone("feedback", text: "Task finished")
        try await waitUntil { socket.count("input_audio_buffer.clear") == 1 }
        #expect(preview.text == "Task finished")
        realtime.audioSink(Data([6, 7]))
        socket.event(#"{"type":"input_audio_buffer.cleared"}"#)

        socket.speech("item_two")
        try await waitUntil { socket.count("response.create") == 3 }
        #expect(socket.count("input_audio_buffer.append") == 1)
        socket.created("two")
        socket.done("two", call: "b", goal: "next tab")
        try await waitUntil { preview.phase == .review }
        let declined = preview.decline()
        let second = try #require(declined)
        realtime.complete(second, result: .declined)
        try await waitUntil { socket.count("response.create") == 4 }
        #expect(socket.lastToolOutput?["call_id"] as? String == "b")
        #expect(socket.lastToolOutput?["output"] as? String == #"{"result":"declined"}"#)
        #expect(submitted == ["scroll down"])
        #expect(socket.opens == 1)
        #expect(failure == nil)
    }

    @MainActor
    @Test func closingDuringApprovedTaskDropsResultFeedback() async throws {
        let socket = FixtureRealtimeSocket()
        let realtime = OpenAIControlRealtimeSession(socket: socket)
        var proposal: ControlRealtimeProposal?
        realtime.start(onReady: {}, onProposal: { proposal = $0 }, onFeedback: { _ in }, onEnd: { _ in })
        defer { realtime.stop() }

        try await waitUntil { socket.count("session.update") == 1 }
        socket.event(#"{"type":"session.updated"}"#)
        socket.speech("fixture-input")
        try await waitUntil { socket.count("response.create") == 1 }
        socket.created("fixture-response")
        socket.done("fixture-response", call: "fixture-call", goal: "open Fixture App")
        try await waitUntil { proposal != nil }
        let approved = try #require(proposal)

        realtime.stop()
        realtime.complete(approved, result: .completed)
        realtime.audioSink(Data([0, 1]))
        await Task.yield()
        #expect(socket.closes == 1)
        #expect(socket.count("response.create") == 1)
        #expect(socket.count("input_audio_buffer.append") == 0)
        #expect(socket.count("conversation.item.create") == 0)
    }

    @MainActor
    @Test func stopRejectsLateToolsAndDropsSubsequentAudio() async throws {
        let socket = FixtureRealtimeSocket()
        let realtime = OpenAIControlRealtimeSession(socket: socket)
        var preview = ControlLiveVoicePreview()
        let session = preview.begin(enabled: true, microphoneConsent: true)
        let id = try #require(session)
        var proposals: [ControlRealtimeProposal] = []
        let microphoneStopped = {
            if preview.cancel() != nil { realtime.stop() }
        }
        realtime.start(
            onReady: { preview.started(id) },
            onProposal: { proposals.append($0) },
            onFeedback: { _ in },
            onEnd: { _ in }
        )
        try await waitUntil { socket.count("session.update") == 1 }
        socket.event(#"{"type":"session.updated"}"#)
        try await waitUntil { preview.phase == .listening }
        socket.speech("item_late")
        try await waitUntil { socket.count("response.create") == 1 }
        socket.created("late")
        microphoneStopped()
        microphoneStopped()
        socket.done("late", call: "late", goal: "scroll down")
        realtime.audioSink(Data([0, 1]))
        realtime.complete(.init(id: "late", goal: "scroll down"), result: .completed)
        await Task.yield()
        #expect(socket.closes == 1)
        #expect(preview.phase == .idle)
        #expect(proposals.isEmpty)
        #expect(socket.count("input_audio_buffer.append") == 0)
        #expect(socket.count("conversation.item.create") == 0)
    }

    @MainActor
    private func waitUntil(_ matches: () -> Bool) async throws {
        for _ in 0 ..< 250 {
            if matches() { return }
            try await Task.sleep(for: .milliseconds(4))
        }
        throw CocoaError(.coderValueNotFound)
    }
}

@MainActor
private final class FixtureRealtimeSocket: ControlRealtimeSocket {
    private var frames: [String] = []
    private var receiver: CheckedContinuation<String, Error>?
    private var outbound: [[String: Any]] = []
    private(set) var opens = 0
    private(set) var closes = 0

    func open() { opens += 1 }
    func close() {
        closes += 1
        receiver?.resume(throwing: CancellationError())
        receiver = nil
    }

    func send(_ message: String) async throws {
        let object = try #require(JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any])
        outbound.append(object)
    }

    func receive() async throws -> String {
        if !frames.isEmpty { return frames.removeFirst() }
        if closes > 0 { throw CancellationError() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func count(_ type: String) -> Int { outbound.filter { $0["type"] as? String == type }.count }
    var lastToolOutput: [String: Any]? {
        outbound.last { $0["type"] as? String == "conversation.item.create" }?["item"] as? [String: Any]
    }
    var lastResponse: [String: Any]? {
        outbound.last { $0["type"] as? String == "response.create" }?["response"] as? [String: Any]
    }
    var lastDeletion: String? {
        outbound.last { $0["type"] as? String == "conversation.item.delete" }?["item_id"] as? String
    }

    func event(_ frame: String) {
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: frame)
        } else {
            frames.append(frame)
        }
    }
    func speech(_ id: String) {
        event(#"{"type":"input_audio_buffer.committed","item_id":"\#(id)"}"#)
    }
    func created(_ id: String) {
        event(#"{"type":"response.created","response":{"id":"\#(id)","status":"in_progress","output":[]}}"#)
    }
    func done(_ id: String, call: String, goal: String) {
        event(#"{"type":"response.done","response":{"id":"\#(id)","status":"completed","output":[{"type":"function_call","status":"completed","name":"task","call_id":"\#(call)","arguments":"{\"goal\":\"\#(goal)\"}"}]}}"#)
    }
    func textDone(_ id: String, text: String) {
        event(#"{"type":"response.done","response":{"id":"\#(id)","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"\#(text)"}]}]}}"#)
    }
}
