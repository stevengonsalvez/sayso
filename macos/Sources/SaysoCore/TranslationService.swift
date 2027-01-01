import Foundation
import SpeakCore

public protocol Translating: Sendable {
    func translate(_ text: String, from: DictationLanguage, to: DictationLanguage) async throws -> String
}

public enum ProviderEndpointPolicy {
    public static func allows(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if url.scheme?.lowercased() == "https" { return true }
        guard url.scheme?.lowercased() == "http" else { return false }
        return ["localhost", "127.0.0.1", "::1"].contains(host)
    }
}

public struct OpenAICompatibleTranslator: Translating {
    private let client: OpenAICompatibleChatClient

    public init(baseURL: URL, apiKey: String, model: String, session: URLSession = .shared) {
        client = .init(baseURL: baseURL, apiKey: apiKey, model: model, session: session)
    }

    public func translate(_ text: String, from: DictationLanguage, to: DictationLanguage) async throws -> String {
        guard from != to, !text.isEmpty else { return text }
        return try await client.complete(
            systemPrompt: "Translate exactly. Preserve meaning, punctuation, names, code, and line breaks. Return only translated text.",
            userPrompt: "From \(from.displayName) to \(to.displayName):\n\(text)",
            failureLabel: "Translation"
        )
    }
}

public struct OpenAICompatibleRewriter: Sendable {
    private let client: OpenAICompatibleChatClient

    public init(baseURL: URL, apiKey: String, model: String, session: URLSession = .shared) {
        client = .init(baseURL: baseURL, apiKey: apiKey, model: model, session: session)
    }

    public func rewrite(selection: String, instruction: String) async throws -> String {
        let instruction = VoiceEditPolicy.normalizedInstruction(instruction)
        guard !selection.isEmpty, !instruction.isEmpty else {
            throw SaysoError.unavailable("Voice edit instruction")
        }
        let reply = try await client.complete(
            systemPrompt: VoiceEditPolicy.systemPrompt,
            userPrompt: VoiceEditPolicy.userMessage(selection: selection, instruction: instruction),
            failureLabel: "Voice edit"
        )
        let rewrite = VoiceEditPolicy.normalizedRewrite(reply, original: selection, instruction: instruction)
        guard !rewrite.isEmpty else { throw SaysoError.unavailable("Voice edit response") }
        return rewrite
    }
}

public struct OpenAICompatibleTranscriptCleaner: Sendable {
    private let client: OpenAICompatibleChatClient

    public init(baseURL: URL, apiKey: String, model: String, session: URLSession? = nil) {
        let activeSession: URLSession
        if let session {
            activeSession = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 2.0
            config.timeoutIntervalForResource = 3.0
            activeSession = URLSession(configuration: config)
        }
        client = .init(baseURL: baseURL, apiKey: apiKey, model: model, session: activeSession)
    }

    public func clean(
        _ transcript: String,
        language: DictationLanguage,
        lexiconDirectives: [String] = [],
        lexiconContextTags: [String] = []
    ) async throws -> String {
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return transcript }
        let systemPrompt = TranscriptCleanupPolicy.systemPrompt(
            outputLanguage: language == .automatic ? nil : language.displayName,
            lexiconDirectives: lexiconDirectives,
            lexiconContextTags: lexiconContextTags
        )
        // 2s cap keeps final delivery responsive.
        let cleaned = try await withThrowingTaskGroup(of: String.self, returning: String.self) { group in
            group.addTask {
                try await client.complete(
                    systemPrompt: systemPrompt,
                    userPrompt: TranscriptCleanupPolicy.userMessage(transcript: transcript),
                    failureLabel: "Transcript cleanup"
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                try Task.checkCancellation()
                throw SaysoError.unavailable("Transcript cleanup timed out")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw SaysoError.unavailable("Transcript cleanup")
            }
            return result
        }
        let maximumLength = max(transcript.count + 32, transcript.count * 3 / 2)
        guard cleaned.count <= maximumLength else {
            throw SaysoError.unavailable("Transcript cleanup response")
        }
        return cleaned
    }
}

/// Request parameters that current-generation OpenAI and Anthropic chat endpoints reject or that
/// slow a short cleanup call. Decided by model id, since the same model is reachable through
/// OpenRouter and other hosts. Other models keep the fixed temperature of 0.
enum ChatRequestPolicy {
    /// Claude 4.7 and later reject a temperature below 1 on the OpenAI-compatible endpoint, and
    /// GPT-6 reasoning models are not guaranteed to accept one, so omit it for those.
    static func temperature(model: String) -> Int? {
        let name = bareName(model)
        return name.hasPrefix("claude-") || name.hasPrefix("gpt-6") ? nil : 0
    }

    /// GPT-6 reasons at medium effort by default, which can outlast the cleanup timeout. Only
    /// OpenAI's own endpoint takes `reasoning_effort` under that name.
    static func reasoningEffort(baseURL: URL, model: String) -> String? {
        baseURL.host()?.lowercased() == "api.openai.com" && bareName(model).hasPrefix("gpt-6") ? "none" : nil
    }

    /// "anthropic/claude-haiku-5.5" becomes "claude-haiku-5.5".
    private static func bareName(_ model: String) -> String {
        (model.split(separator: "/").last.map(String.init) ?? model).lowercased()
    }
}

/// Body of an OpenAI-compatible chat completion request. Nil fields are left out.
struct ChatCompletionRequest: Encodable {
    struct Message: Encodable { let role: String; let content: String }
    let model: String
    let messages: [Message]
    let temperature: Int?
    let reasoningEffort: String?

    private enum CodingKeys: String, CodingKey {
        case model, messages, temperature
        case reasoningEffort = "reasoning_effort"
    }
}

private struct OpenAICompatibleChatClient: Sendable {
    private let baseURL: URL
    private let apiKey: String
    private let model: String
    private let session: URLSession

    init(baseURL: URL, apiKey: String, model: String, session: URLSession) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.session = session
    }

    func complete(systemPrompt: String, userPrompt: String, failureLabel: String) async throws -> String {
        guard ProviderEndpointPolicy.allows(baseURL) else {
            throw SaysoError.unavailable("\(failureLabel) provider must use HTTPS")
        }
        let body = ChatCompletionRequest(
            model: model,
            messages: [.init(role: "system", content: systemPrompt), .init(role: "user", content: userPrompt)],
            temperature: ChatRequestPolicy.temperature(model: model),
            reasoningEffort: ChatRequestPolicy.reasoningEffort(baseURL: baseURL, model: model)
        )
        var request = URLRequest(url: baseURL.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw SaysoError.unavailable("\(failureLabel) provider")
        }
        let decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
        guard let result = decoded.choices.first?.message.content.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty else {
            throw SaysoError.unavailable("\(failureLabel) response")
        }
        return result
    }

    private struct ChatResponse: Decodable {
        struct Choice: Decodable { let message: Message }
        struct Message: Decodable { let content: String }
        let choices: [Choice]
    }
}
