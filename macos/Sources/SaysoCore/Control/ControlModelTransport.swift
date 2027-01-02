import Foundation

struct ControlModelTransport {
    private static let outputTokenCap = 2048
    // Send low effort only to documented models whose default reasoning is higher.
    private static let openAILowEffortModels: Set<String> = [
        "o3", "o3-2025-04-16", "o3-mini", "o3-mini-2025-01-31", "o4-mini", "o4-mini-2025-04-16",
        "gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-5-2025-08-07", "gpt-5-mini-2025-08-07", "gpt-5-nano-2025-08-07",
        "gpt-5.5",
    ]

    let vendor: ControlPlannerModel.Vendor
    private let model: String
    private let apiKey: String?
    private let cloudBaseURL: String

    init(model: ControlPlannerModel, apiKey: String?, cloudConsent: Bool) throws {
        guard let name = model.model else { throw ControlModelPlannerError.useTypedJev }
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.requiresAPIKey {
            guard let key, !key.isEmpty, key.utf8.allSatisfy({ (33 ... 126).contains($0) }) else {
                throw ControlModelPlannerError.missingAPIKey
            }
        }
        if model.needsCloudConsent, !cloudConsent { throw ControlModelPlannerError.missingCloudConsent }
        self.vendor = model.vendor
        self.model = name
        self.apiKey = key
        cloudBaseURL = model.cloudProvider?.defaultBaseURL ?? ""
    }

    var isLocal: Bool { vendor == .ollama || vendor == .lmstudio }

    private var endpoint: String {
        switch vendor {
        case .jev, .chatgpt: return ""
        case .anthropic: return "\(cloudBaseURL)/messages"
        case .openai, .openrouter: return "\(cloudBaseURL)/chat/completions"
        case .gemini: return "\(cloudBaseURL)/models/\(model):streamGenerateContent?alt=sse"
        case .ollama: return "http://127.0.0.1:11434/api/chat"
        case .lmstudio: return "http://127.0.0.1:1234/v1/chat/completions"
        }
    }

    var visionDestination: String { "\(vendor.rawValue):\(model) @ \(endpoint)" }

    func request(system: String, prompt: String, visionPNG: Data? = nil) throws -> URLRequest {
        var headers: [String: String] = [:]
        let user = ["role": "user", "content": prompt]
        let messages = [["role": "system", "content": system], user]
        var body: [String: Any] = ["model": model, "messages": messages, "stream": true]
        switch vendor {
        case .jev:
            throw ControlModelPlannerError.useTypedJev
        case .chatgpt: // Runs the Codex CLI, never HTTP.
            throw ControlModelPlannerError.invalidSelection
        case .anthropic:
            headers["x-api-key"] = apiKey
            headers["anthropic-version"] = "2023-06-01"
            body["system"] = system
            body["messages"] = [user]
            body["max_tokens"] = Self.outputTokenCap
        case .openai:
            headers["Authorization"] = apiKey.map { "Bearer \($0)" }
            body["max_completion_tokens"] = Self.outputTokenCap
            if Self.openAILowEffortModels.contains(model) { body["reasoning_effort"] = "low" }
        case .openrouter:
            headers["Authorization"] = apiKey.map { "Bearer \($0)" }
            body["max_tokens"] = Self.outputTokenCap
            body["provider"] = ["allow_fallbacks": false]
        case .gemini:
            headers["x-goog-api-key"] = apiKey
            var generationConfig: [String: Any] = ["maxOutputTokens": Self.outputTokenCap]
            switch model {
            case "gemini-2.5-flash-lite":
                generationConfig["thinkingConfig"] = ["thinkingBudget": 0]
            case "gemini-3.1-pro-preview", "gemini-3.6-flash", "gemini-3.8-flash":
                generationConfig["thinkingConfig"] = ["thinkingLevel": "low"]
            case "gemini-3.1-flash-lite", "gemini-3.5-flash-lite":
                generationConfig["thinkingConfig"] = ["thinkingLevel": "minimal"]
            default:
                // The native API reroutes the retired 2.5 Pro and Flash IDs to newer models.
                break
            }
            body = [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": [["role": "user", "parts": [["text": prompt]]]],
                "generationConfig": generationConfig,
            ]
        case .ollama:
            body["options"] = ["num_predict": Self.outputTokenCap]
        case .lmstudio:
            body["max_tokens"] = Self.outputTokenCap
            if let apiKey, !apiKey.isEmpty, apiKey.utf8.allSatisfy({ (33 ... 126).contains($0) }) {
                headers["Authorization"] = "Bearer \(apiKey)"
            }
        }
        if let visionPNG {
            try attachVisionPNG(visionPNG, system: system, prompt: prompt, body: &body)
        }
        guard let url = URL(string: endpoint) else { throw ControlModelPlannerError.invalidSelection }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(contentType, forHTTPHeaderField: "Accept")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    private func attachVisionPNG(
        _ png: Data, system: String, prompt: String, body: inout [String: Any]
    ) throws {
        let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        guard png.count <= 5 * 1024 * 1024, png.starts(with: signature) else {
            throw ControlVisionError.unavailable
        }
        let image = png.base64EncodedString()
        let systemMessage = ["role": "system", "content": system]
        let text = ["type": "text", "text": prompt]
        switch vendor {
        case .jev:
            throw ControlModelPlannerError.useTypedJev
        case .chatgpt:
            throw ControlModelPlannerError.invalidSelection
        case .anthropic:
            let source = ["type": "base64", "media_type": "image/png", "data": image]
            let content: [[String: Any]] = [text, ["type": "image", "source": source]]
            body["messages"] = [["role": "user", "content": content]]
        case .openai, .openrouter, .lmstudio:
            let content: [[String: Any]] = [
                text, ["type": "image_url", "image_url": ["url": "data:image/png;base64,\(image)"]]
            ]
            body["messages"] = [systemMessage, ["role": "user", "content": content] as [String: Any]]
        case .gemini:
            let parts: [[String: Any]] = [
                ["text": prompt], ["inlineData": ["mimeType": "image/png", "data": image]]
            ]
            body["contents"] = [["role": "user", "parts": parts]]
        case .ollama:
            body["messages"] = [systemMessage, ["role": "user", "content": prompt, "images": [image]] as [String: Any]]
        }
    }

    func validate(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw ControlModelPlannerError.invalidResponse }
        guard (200 ..< 300).contains(response.statusCode) else {
            throw ControlModelPlannerError.httpStatus(response.statusCode)
        }
        guard response.mimeType?.lowercased() == contentType else {
            throw ControlModelPlannerError.invalidResponse
        }
    }

    private var contentType: String { vendor == .ollama ? "application/x-ndjson" : "text/event-stream" }
}

final class ControlPlannerNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct ControlModelLineBuffer {
    let limit: Int
    private var bytes = Data()

    init(limit: Int) { self.limit = limit }

    mutating func append(_ byte: UInt8) throws -> String? {
        if byte == 10 { return try take() ?? "" }
        guard bytes.count < limit else { throw ControlModelPlannerError.streamLimit }
        bytes.append(byte)
        return nil
    }

    mutating func take() throws -> String? {
        guard !bytes.isEmpty else { return nil }
        if bytes.last == 13 { bytes.removeLast() }
        defer { bytes.removeAll(keepingCapacity: true) }
        guard let line = String(data: bytes, encoding: .utf8) else {
            throw ControlModelPlannerError.malformedStream
        }
        return line
    }
}

struct ControlModelWire {
    struct Delta {
        var text = ""
        var finished = false
    }

    private let vendor: ControlPlannerModel.Vendor
    private let maxEventBytes = 256 * 1024
    private var line = ControlModelLineBuffer(limit: 256 * 1024)
    private var event = ""
    private var eventSize = 0
    private(set) var finished = false

    init(vendor: ControlPlannerModel.Vendor) { self.vendor = vendor }

    mutating func append(_ byte: UInt8) throws -> Delta? {
        guard !finished, let next = try line.append(byte) else { return nil }
        let payload: String
        if vendor == .ollama {
            guard !next.isEmpty else { return nil }
            payload = next
        } else if next.isEmpty {
            guard eventSize > 0 else { return nil }
            payload = event
            event = ""
            eventSize = 0
        } else {
            let fields = next.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if fields.first == "data" {
                var value = fields.count == 2 ? fields[1] : ""
                if value.first == " " { value = value.dropFirst() }
                eventSize += value.utf8.count + 1
                guard eventSize <= maxEventBytes else { throw ControlModelPlannerError.streamLimit }
                if !event.isEmpty { event.append("\n") }
                event.append(contentsOf: value)
            }
            return nil
        }
        let delta = try decode(payload)
        finished = delta.finished
        return delta
    }

    private func decode(_ payload: String) throws -> Delta {
        typealias Object = [String: Any]
        if [.openai, .openrouter, .lmstudio].contains(vendor), payload == "[DONE]" {
            return .init(finished: true)
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? Object,
              object["error"] == nil else { throw ControlModelPlannerError.malformedStream }
        switch vendor {
        case .jev:
            throw ControlModelPlannerError.useTypedJev
        case .chatgpt:
            throw ControlModelPlannerError.invalidSelection
        case .openai, .openrouter, .lmstudio:
            guard let choices = object["choices"] as? [Object], choices.count <= 1 else {
                throw ControlModelPlannerError.malformedStream
            }
            guard let choice = choices.first else { return .init() } // Usage-only frame.
            if let reason = choice["finish_reason"] as? String {
                if reason == "length" { throw ControlModelPlannerError.outputTokenLimit }
                guard reason == "stop" else { throw ControlModelPlannerError.malformedStream }
            }
            guard let delta = choice["delta"] as? Object,
                  delta["tool_calls"] == nil, delta["function_call"] == nil,
                  delta["refusal"] == nil || delta["refusal"] is NSNull else {
                throw ControlModelPlannerError.malformedStream
            }
            return .init(text: try text(delta["content"]))
        case .anthropic:
            switch object["type"] as? String {
            case "message_stop": return .init(finished: true)
            case "ping", "message_start", "content_block_stop": return .init()
            case "message_delta":
                guard let delta = object["delta"] as? Object,
                      let reason = delta["stop_reason"] as? String else {
                    throw ControlModelPlannerError.malformedStream
                }
                if reason == "max_tokens" { throw ControlModelPlannerError.outputTokenLimit }
                guard ["end_turn", "stop_sequence"].contains(reason) else {
                    throw ControlModelPlannerError.malformedStream
                }
                return .init()
            case "content_block_start":
                guard let block = object["content_block"] as? Object,
                      block["type"] as? String == "text" else {
                    throw ControlModelPlannerError.malformedStream
                }
                return .init(text: try text(block["text"]))
            case "content_block_delta":
                guard let delta = object["delta"] as? Object,
                      delta["type"] as? String == "text_delta", let text = delta["text"] as? String else {
                    throw ControlModelPlannerError.malformedStream
                }
                return .init(text: text)
            case "error", nil: throw ControlModelPlannerError.malformedStream
            default: return .init() // Anthropic can add event types independently of the client.
            }
        case .gemini:
            let feedback = object["promptFeedback"] as? Object
            guard feedback?["blockReason"] == nil else { throw ControlModelPlannerError.malformedStream }
            let candidates = object["candidates"] as? [Object]
            if (object["candidates"] == nil || candidates?.isEmpty == true),
               feedback != nil || object["usageMetadata"] is Object {
                return .init()
            }
            guard let candidates, candidates.count == 1,
                  let candidate = candidates.first else { throw ControlModelPlannerError.malformedStream }
            let reason = candidate["finishReason"] as? String
            if reason == "MAX_TOKENS" { throw ControlModelPlannerError.outputTokenLimit }
            guard reason == nil || reason == "STOP" else { throw ControlModelPlannerError.malformedStream }
            let content = candidate["content"] as? Object
            let parts = content?["parts"] as? [Object] ?? []
            let visibleText = try parts.filter { $0["thought"] as? Bool != true }.map { part in
                guard let text = part["text"] as? String else { throw ControlModelPlannerError.malformedStream }
                return text
            }.joined()
            return .init(text: visibleText, finished: reason == "STOP")
        case .ollama:
            guard let done = object["done"] as? Bool, let message = object["message"] as? Object,
                  message["tool_calls"] == nil,
                  let content = message["content"] as? String else {
                throw ControlModelPlannerError.malformedStream
            }
            if done {
                let reason = object["done_reason"] as? String
                if reason == "length" { throw ControlModelPlannerError.outputTokenLimit }
                guard reason == "stop" else { throw ControlModelPlannerError.malformedStream }
            }
            return .init(text: content, finished: done)
        }
    }

    private func text(_ value: Any?) throws -> String {
        if value == nil || value is NSNull { return "" }
        guard let value = value as? String else { throw ControlModelPlannerError.malformedStream }
        return value
    }
}
