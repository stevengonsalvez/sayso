import Foundation
import Testing
@testable import SaysoCore

@Suite
struct ControlModelPlannerTests {
    static let selections = [
        "anthropic:fixture", "openai:fixture", "openrouter:example/fixture",
        "gemini:fixture", "ollama:fixture:small", "lmstudio:example/fixture",
    ]
    static let reasoningCases: [(String, String?, Int?, String?)] = [
        ("openai:gpt-5-mini", "low", nil, nil),
        ("openai:o3-mini-2025-01-31", "low", nil, nil),
        ("openai:gpt-4.1", nil, nil, nil),
        ("openai:gpt-5.1", nil, nil, nil),
        ("openai:gpt-5-pro", nil, nil, nil),
        ("openrouter:openai/gpt-5", nil, nil, nil),
        ("gemini:gemini-2.5-flash-lite", nil, 0, nil),
        ("gemini:gemini-3.8-flash", nil, nil, "low"),
        ("gemini:gemini-3.5-flash-lite", nil, nil, "minimal"),
        ("gemini:gemini-2.5-pro", nil, nil, nil),
        ("gemini:gemini-2.0-flash", nil, nil, nil),
    ]
    private static let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Fixture", windowTitle: "Sample",
        focusedRole: "AXTextField", focusedValue: "unsent fixture value", isProtected: false,
        elements: [
            .init(id: "undisclosed-locator", role: "AXButton", title: "Café"),
            .init(id: "a", role: "AXButton", title: "Ambiguous"),
            .init(id: "b", role: "AXButton", title: "Ambiguous"),
        ]
    )
    private static let command = #"{"command":"click Café","confidence":0.95}"#

    @Test func onlyMissingSettingDefaultsToTheChatGPTPlan() throws {
        #expect(try ControlPlannerModel(setting: nil) == .chatGPTPlan)
        #expect(try ControlPlannerModel(parsing: ControlPlannerModel.defaultSetting) == .chatGPTPlan)
        #expect(try ControlPlannerModel(parsing: "jev") == .jev)
        #expect(throws: ControlModelPlannerError.invalidSelection) { try ControlPlannerModel(setting: "") }
        #expect(throws: ControlModelPlannerError.invalidSelection) { try ControlPlannerModel(parsing: "openai:") }
        #expect(throws: ControlModelPlannerError.unsupportedVendor) {
            try ControlPlannerModel(parsing: "unknown:fixture")
        }
        #expect(throws: ControlModelPlannerError.invalidSelection) {
            try ControlPlannerModel(parsing: "lmstudio:http://remote.example/fixture")
        }
        #expect(throws: ControlModelPlannerError.invalidSelection) {
            try ControlPlannerModel(parsing: "ollama:remote.example:11434/fixture")
        }
    }

    @Test(arguments: ControlModelPlannerTests.selections)
    func providerRequestsAndSplitWire(selection: String) async throws {
        let model = try ControlPlannerModel(parsing: selection)
        let adapter = try ControlModelTransport(model: model, apiKey: "fixture-key", cloudConsent: model.requiresAPIKey)
        let request = try adapter.request(system: "fixture system", prompt: "fixture input")
        let url = try #require(request.url)
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(url.scheme == (model.requiresAPIKey ? "https" : "http"))
        #expect(!url.absoluteString.contains("fixture-key"))

        switch model.vendor {
        case .jev, .chatgpt: Issue.record("Jev and the ChatGPT plan must not create a streaming request")
        case .anthropic:
            #expect(url.absoluteString == "https://api.anthropic.com/v1/messages")
            #expect(request.value(forHTTPHeaderField: "x-api-key") == "fixture-key")
            #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
            #expect(json["system"] as? String == "fixture system")
            #expect(json["max_tokens"] as? Int == 2048)
        case .openai:
            #expect(url.absoluteString == "https://api.openai.com/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
            #expect(json["max_completion_tokens"] as? Int == 2048)
        case .openrouter:
            #expect(url.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
            #expect((json["provider"] as? [String: Bool])?["allow_fallbacks"] == false)
            #expect(json["max_tokens"] as? Int == 2048)
        case .gemini:
            #expect(url.absoluteString ==
                "https://generativelanguage.googleapis.com/v1beta/models/fixture:streamGenerateContent?alt=sse")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "fixture-key")
            #expect(json["contents"] != nil)
            #expect((json["generationConfig"] as? [String: Int])?["maxOutputTokens"] == 2048)
            #expect(model.apiKeyServiceIdentifier == CloudProviderCatalog.google.keychainServiceIdentifier)
        case .ollama:
            #expect(url.absoluteString == "http://127.0.0.1:11434/api/chat")
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/x-ndjson")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(json["model"] as? String == "fixture:small")
            #expect((json["options"] as? [String: Int])?["num_predict"] == 2048)
        case .lmstudio:
            #expect(url.absoluteString == "http://127.0.0.1:1234/v1/chat/completions")
            #expect(model.apiKeyServiceIdentifier == nil)
            #expect(json["max_tokens"] as? Int == 2048)
        }
        if model.vendor != .gemini {
            #expect(json["stream"] as? Bool == true)
            #expect(json["model"] as? String == model.model)
        }

        let planner = Self.planner(model: model, key: "fixture-key")
        let lines = try await Self.collect(planner.lines(goal: "fixture-success", snapshot: Self.snapshot, recentActions: []))
        #expect(lines == [Self.command, #"{"done":true}"#])
    }

    @Test(arguments: ControlModelPlannerTests.reasoningCases)
    func sendsReasoningControlsOnlyForSupportedModelIDs(
        selection: String, effort: String?, budget: Int?, level: String?
    ) throws {
        let model = try ControlPlannerModel(parsing: selection)
        let adapter = try ControlModelTransport(model: model, apiKey: "fixture-key", cloudConsent: true)
        let request = try adapter.request(system: "fixture system", prompt: "fixture input")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let generation = json["generationConfig"] as? [String: Any]
        let thinking = generation?["thinkingConfig"] as? [String: Any]
        #expect(json["reasoning_effort"] as? String == effort)
        #expect(thinking?["thinkingBudget"] as? Int == budget)
        #expect(thinking?["thinkingLevel"] as? String == level)
        if budget == nil, level == nil { #expect(thinking == nil) }
    }

    @Test(arguments: ["anthropic:fixture", "openai:fixture", "openrouter:fixture", "gemini:fixture"])
    func cloudConsentIsRequiredBeforeReadingAppsOrOpeningTransport(selection: String) async throws {
        let model = try ControlPlannerModel(parsing: selection)
        let planner = ControlModelPlanner(
            model: model, apiKey: "fixture-key",
            configuration: {
                Issue.record("Opened HTTP transport without cloud consent")
                return Self.fixtureConfiguration()
            },
            installedApplications: {
                Issue.record("Read the app catalog without cloud consent")
                return []
            }
        )
        await #expect(throws: ControlModelPlannerError.missingCloudConsent) {
            try await Self.collect(planner.lines(goal: "fixture", snapshot: Self.snapshot, recentActions: []))
        }
    }

    @Test func tryNowOfferUsesFilteredCatalog() async throws {
        let earlierApps = (0..<80).map { index in
            InstalledDesktopApplication(name: "App\(index)", bundleIdentifier: "fixture.app\(index)",
                applicationURL: URL(fileURLWithPath: "/Fixture/App\(index).app"))
        }
        let calculator = InstalledDesktopApplication(name: "Calculator", bundleIdentifier: "com.apple.calculator",
            applicationURL: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        let duplicate = InstalledDesktopApplication(name: "Calculator", bundleIdentifier: "fixture.other",
            applicationURL: URL(fileURLWithPath: "/Fixture/Calculator.app"))
        let filtered = ControlTryNowPolicy.candidateApplications(from: earlierApps + [duplicate, calculator])
        #expect(filtered == [calculator])
        let planner = ControlModelPlanner(model: try ControlPlannerModel(parsing: "ollama:fixture"), apiKey: nil,
            configuration: Self.fixtureConfiguration, installedApplications: { filtered })
        let lines = try await Self.collect(planner.lines(goal: "fixture-try-now", snapshot: Self.snapshot, recentActions: []))
        #expect(lines == [#"{"command":"open Calculator","confidence":0.95}"#, #"{"done":true}"#])
    }

    @Test func rejectsBeforeOpeningTransport() async throws {
        let model = try ControlPlannerModel(parsing: "openai:fixture")
        let neverConnect: @Sendable () -> URLSessionConfiguration = {
            Issue.record("Opened HTTP transport for a rejected request")
            return Self.fixtureConfiguration()
        }
        let protected = DesktopSnapshot(
            processIdentifier: 42, applicationName: "Fixture", windowTitle: "Sample",
            focusedRole: "AXSecureTextField", focusedValue: "redacted fixture", isProtected: true
        )
        let planner = ControlModelPlanner(
            model: model, apiKey: "fixture-key", configuration: neverConnect, installedApplications: { [] }
        )
        await #expect(throws: ControlModelPlannerError.protectedSnapshot) {
            try await Self.collect(planner.lines(goal: "fixture", snapshot: protected, recentActions: []))
        }
        for (selection, error) in [(model, ControlModelPlannerError.missingAPIKey), (.jev, .useTypedJev)] {
            let unavailable = ControlModelPlanner(
                model: selection, apiKey: " \n", configuration: neverConnect, installedApplications: { [] }
            )
            await #expect(throws: error) {
                try await Self.collect(unavailable.lines(goal: "fixture", snapshot: Self.snapshot, recentActions: []))
            }
        }
    }

    @Test(arguments: [
        (#"{"command":"click Ambiguous","confidence":0.95}"#, ControlModelPlannerError.invalidLine),
        (#"{"command":"open https://invalid.example","confidence":0.95}"#, .invalidLine),
        (#"{"command":"scroll down","confidence":0.95,"approved":true}"#, .invalidLine),
        (#"{"command":"scroll down","confidence":2}"#, .invalidLine),
        (#"{"command":"scroll down","confidence":true}"#, .invalidLine),
        (#"{"done":true,"done":true}"#, .invalidLine),
        (#"{"blocked":false}"#, .invalidLine),
        ("fixture-oversize", .streamLimit),
        ("fixture-wire-oversize", .streamLimit),
        ("fixture-truncated", .malformedStream),
        ("fixture-midstream-error", .malformedStream),
        ("fixture-redirect", .httpStatus(302)),
    ])
    func rejectsMalformedOrUntrustedOutput(input: String, error: ControlModelPlannerError) async throws {
        let planner = Self.planner(model: try .init(parsing: "openai:fixture"), key: "fixture-key")
        await #expect(throws: error) {
            try await Self.collect(planner.lines(goal: input, snapshot: Self.snapshot, recentActions: []))
        }
    }

    @Test(arguments: ControlModelPlannerTests.selections)
    func reportsOutputTokenLimitWithoutEmittingCommands(selection: String) async throws {
        let planner = Self.planner(model: try .init(parsing: selection), key: "fixture-key")
        var observed: [String] = []
        await #expect(throws: ControlModelPlannerError.outputTokenLimit) {
            for try await line in planner.lines(goal: "fixture-output-token-limit", snapshot: Self.snapshot,
                                                recentActions: []) {
                observed.append(line)
            }
        }
        #expect(observed.isEmpty)
    }

    @Test(arguments: [
        ("fixture-valid-then-malformed", ControlModelPlannerError.invalidLine),
        ("fixture-valid-then-truncated", .malformedStream),
    ])
    func keepsFirstCommandAndStopsAtLaterFailure(goal: String, error: ControlModelPlannerError) async throws {
        let planner = Self.planner(model: try .init(parsing: "openai:fixture"), key: "fixture-key")
        var observed: [String] = []
        do {
            for try await line in planner.lines(goal: goal, snapshot: Self.snapshot, recentActions: []) {
                observed.append(line)
            }
            Issue.record("Expected the stream to fail")
        } catch let failure as ControlModelPlannerError {
            #expect(failure == error)
        }
        #expect(observed == [Self.command])
    }

    @Test func cleanWireEOFCanRequestFreshObservation() async throws {
        let planner = Self.planner(model: try .init(parsing: "openai:fixture"), key: "fixture-key")
        let lines = try await Self.collect(
            planner.lines(goal: "fixture-observe-again", snapshot: Self.snapshot, recentActions: [])
        )
        #expect(lines == [Self.command])
    }

    @Test func emitsBeforeResponseEndsAndCancelsTransport() async throws {
        let planner = Self.planner(model: try .init(parsing: "openai:fixture"), key: "fixture-key")
        let stopped = FixturePlannerProtocol.cancellation.activate()
        let first = AsyncStream<String>.makeStream()
        let consumer = Task {
            var lines = planner.lines(goal: "fixture-hold", snapshot: Self.snapshot, recentActions: []).makeAsyncIterator()
            if let line = try await lines.next() { first.continuation.yield(line) }
            _ = try await lines.next()
        }
        defer { consumer.cancel() }
        let line = try await Self.first(from: first.stream)
        #expect(line == Self.command)
        consumer.cancel()
        _ = await consumer.result
        #expect(try await Self.first(from: stopped) == true)
    }

    @Test func redirectDelegateRefusesNewDestination() throws {
        let original = try #require(URL(string: "https://api.openai.com/v1/chat/completions"))
        let destination = try #require(URL(string: "https://invalid.example/"))
        let request = URLRequest(url: destination)
        let redirect = try #require(HTTPURLResponse(
            url: original, statusCode: 307, httpVersion: "HTTP/1.1",
            headerFields: ["Location": destination.absoluteString]
        ))
        let session = URLSession(configuration: Self.fixtureConfiguration())
        defer { session.invalidateAndCancel() }
        ControlPlannerNoRedirects().urlSession(
            session, task: session.dataTask(with: original), willPerformHTTPRedirection: redirect,
            newRequest: request
        ) { redirected in
            #expect(redirected == nil)
        }
    }

    private static func first<T: Sendable>(from stream: AsyncStream<T>) async throws -> T? {
        try await withThrowingTaskGroup(of: T?.self) { tasks in
            tasks.addTask { await stream.first { _ in true } }
            tasks.addTask {
                try await Task.sleep(for: .seconds(5))
                throw ControlModelPlannerError.malformedStream
            }
            defer { tasks.cancelAll() }
            return try await tasks.next() ?? nil
        }
    }

    private static func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
        var result: [String] = []
        for try await line in stream { result.append(line) }
        return result
    }

    private static func fixtureConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixturePlannerProtocol.self]
        return configuration
    }

    private static func planner(model: ControlPlannerModel, key: String?) -> ControlModelPlanner {
        .init(model: model, apiKey: key, cloudConsent: model.requiresAPIKey,
              configuration: fixtureConfiguration, installedApplications: { [] })
    }
}

private final class FixturePlannerCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<Bool>.Continuation?

    func activate() -> AsyncStream<Bool> {
        let pair = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock { continuation = pair.continuation }
        return pair.stream
    }

    func stop() {
        lock.withLock {
            continuation?.yield(true)
            continuation?.finish()
            continuation = nil
        }
    }
}

private final class FixturePlannerProtocol: URLProtocol, @unchecked Sendable {
    static let cancellation = FixturePlannerCancellation()
    private let lock = NSLock()
    private var holdsResponse = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            try sendFixture()
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        if lock.withLock({ holdsResponse }) { Self.cancellation.stop() }
    }

    private func input() throws -> [String: Any] {
        let body: Data
        if let data = request.httpBody {
            body = data
        } else {
            let stream = try #require(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            var data = Data()
            while stream.hasBytesAvailable {
                let length = stream.read(&chunk, maxLength: chunk.count)
                guard length >= 0 else { throw ControlModelPlannerError.invalidResponse }
                if length == 0 { break }
                data.append(contentsOf: chunk.prefix(length))
            }
            body = data
        }
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let content: String
        if let messages = json["messages"] as? [[String: String]] {
            content = try #require(messages.last?["content"])
        } else {
            let contents = try #require(json["contents"] as? [[String: Any]])
            let parts = try #require(contents.first?["parts"] as? [[String: String]])
            content = try #require(parts.first?["text"])
        }
        #expect(!content.contains("unsent fixture value"))
        #expect(!content.contains("undisclosed-locator"))
        return try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
    }

    private func sendFixture() throws {
        let input = try input()
        let goal = try #require(input["goal"] as? String)
        lock.withLock { holdsResponse = goal == "fixture-hold" }
        let commands = try #require(input["commands"] as? [String])
        #expect(commands.contains("click Café"))
        #expect(!commands.contains("click Ambiguous"))
        if goal == "fixture-try-now" {
            #expect(commands.contains("open Calculator"))
            #expect(!commands.contains { $0.hasPrefix("open App") })
        }
        let url = try #require(request.url)
        let isOllama = url.port == 11434
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: goal == "fixture-redirect" ? 302 : 200, httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": isOllama ? "application/x-ndjson" : "text/event-stream",
                "Location": "https://invalid.example/forbidden",
            ]
        ))
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.host == "generativelanguage.googleapis.com" {
            try sendJSON(["usageMetadata": ["promptTokenCount": 12]])
        }
        let delta: String
        switch goal {
        case "fixture-try-now": delta = #"{"command":"open Calculator","confidence":0.95}"# + "\n"
        case "fixture-success", "fixture-hold": delta = #"{"command":"click Café","confidence":0.95}"# + "\n"
        case "fixture-oversize": delta = String(repeating: "a", count: 4097)
        case "fixture-wire-oversize":
            send(Data((": " + String(repeating: "a", count: 256 * 1024)).utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        case "fixture-midstream-error":
            send(Data("data: {\"error\":{\"message\":\"fixture fault\"}}\n\n".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        case "fixture-output-token-limit":
            try sendEnd(url: url, exhausted: true)
            client?.urlProtocolDidFinishLoading(self)
            return
        case "fixture-valid-then-malformed", "fixture-valid-then-truncated", "fixture-observe-again":
            let newline = goal == "fixture-observe-again" ? "" : "\n"
            try sendDelta(#"{"command":"click Café","confidence":0.95}"# + newline, url: url)
            if goal == "fixture-valid-then-malformed" {
                try sendDelta("not JSON\n" + #"{"command":"scroll down","confidence":0.95}"# + "\n", url: url)
            } else if goal == "fixture-valid-then-truncated" {
                try sendDelta(#"{"command":"scroll"#, url: url)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            try sendEnd(url: url)
            client?.urlProtocolDidFinishLoading(self)
            return
        default: delta = goal
        }
        let midpoint = delta.index(delta.startIndex, offsetBy: delta.count / 2)
        try sendDelta(String(delta[..<midpoint]), url: url)
        try sendDelta(String(delta[midpoint...]), url: url)
        if goal == "fixture-hold" { return }
        if goal == "fixture-success" || goal == "fixture-try-now" {
            try sendDelta(#"{"done":true}"#, url: url)
        }
        if goal != "fixture-truncated" { try sendEnd(url: url) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func sendDelta(_ text: String, url: URL) throws {
        switch (url.host, url.port) {
        case ("api.anthropic.com", _):
            try sendJSON(["type": "content_block_delta", "delta": ["type": "text_delta", "text": text]])
        case ("generativelanguage.googleapis.com", _):
            try sendJSON(["candidates": [["content": ["parts": [["text": text]]]]]])
        case (_, 11434):
            try sendJSON(["message": ["content": text], "done": false], sse: false)
        default:
            try sendJSON(["choices": [["delta": ["content": text]]]])
        }
    }

    private func sendEnd(url: URL, exhausted: Bool = false) throws {
        switch (url.host, url.port) {
        case ("api.anthropic.com", _):
            try sendJSON(["type": "message_delta", "delta": ["stop_reason": exhausted ? "max_tokens" : "end_turn"]])
            try sendJSON(["type": "message_stop"])
        case ("generativelanguage.googleapis.com", _):
            try sendJSON(["candidates": [["finishReason": exhausted ? "MAX_TOKENS" : "STOP"]]])
        case (_, 11434):
            try sendJSON(["message": ["content": ""], "done": true, "done_reason": exhausted ? "length" : "stop"],
                         sse: false)
        default:
            try sendJSON(["choices": [["delta": [:], "finish_reason": exhausted ? "length" : "stop"]]])
            send(Data("data: [DONE]\r\n\r\n".utf8))
        }
    }

    private func sendJSON(_ object: [String: Any], sse: Bool = true) throws {
        let encoded = try JSONSerialization.data(withJSONObject: object)
        let frame = sse ? Data("data: ".utf8) + encoded + Data("\r\n\r\n".utf8) : encoded + Data("\n".utf8)
        let midpoint = frame.firstIndex(of: 0xC3) ?? frame.count / 2
        send(Data(frame.prefix(midpoint + 1)))
        send(Data(frame.dropFirst(midpoint + 1)))
    }

    private func send(_ data: Data) { client?.urlProtocol(self, didLoad: data) }
}
