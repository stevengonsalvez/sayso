import Foundation
import Testing
@testable import SaysoCore

private func body(baseURL: String, model: String) throws -> [String: Any] {
    let url = try #require(URL(string: baseURL))
    let request = ChatCompletionRequest(
        model: model,
        messages: [.init(role: "user", content: "hi")],
        temperature: ChatRequestPolicy.temperature(model: model),
        reasoningEffort: ChatRequestPolicy.reasoningEffort(baseURL: url, model: model)
    )
    let data = try JSONEncoder().encode(request)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func claudeAndGPT6OmitTemperatureOnEveryHost() throws {
    #expect(ChatRequestPolicy.temperature(model: "claude-haiku-5-5") == nil)
    #expect(ChatRequestPolicy.temperature(model: "anthropic/claude-haiku-5.5") == nil)
    #expect(ChatRequestPolicy.temperature(model: "gpt-6-luna") == nil)
    #expect(ChatRequestPolicy.temperature(model: "openai/gpt-6.1-terra") == nil)
}

@Test func otherModelsKeepTemperatureZero() {
    #expect(ChatRequestPolicy.temperature(model: "gpt-4.1-mini") == 0)
    #expect(ChatRequestPolicy.temperature(model: "openai/gpt-oss-20b") == 0)
    #expect(ChatRequestPolicy.temperature(model: "deepseek/deepseek-v4.1-flash-1214") == 0)
}

@Test func reasoningEffortIsSentOnlyToOpenAIForGPT6() throws {
    let openAI = try #require(URL(string: "https://api.openai.com/v1"))
    let openRouter = try #require(URL(string: "https://openrouter.ai/api/v1"))
    #expect(ChatRequestPolicy.reasoningEffort(baseURL: openAI, model: "gpt-6-luna") == "none")
    #expect(ChatRequestPolicy.reasoningEffort(baseURL: openAI, model: "gpt-4.1-mini") == nil)
    #expect(ChatRequestPolicy.reasoningEffort(baseURL: openRouter, model: "openai/gpt-6-luna") == nil)
}

@Test func capitalsInTheHostStillAreOpenAI() throws {
    let openAI = try body(baseURL: "HTTPS://API.OpenAI.COM/v1", model: "gpt-6-luna")
    #expect(openAI["reasoning_effort"] as? String == "none")
}

@Test func theSentBodyHasTheRightKeys() throws {
    let openAI = try body(baseURL: "https://api.openai.com/v1", model: "gpt-6-luna")
    #expect(openAI["reasoning_effort"] as? String == "none")
    #expect(openAI["temperature"] == nil)

    let viaOpenRouter = try body(baseURL: "https://openrouter.ai/api/v1", model: "anthropic/claude-haiku-5.5")
    #expect(viaOpenRouter["temperature"] == nil)
    #expect(viaOpenRouter["reasoning_effort"] == nil)

    let groq = try body(baseURL: "https://api.groq.com/openai/v1", model: "openai/gpt-oss-20b")
    #expect(groq["temperature"] as? Int == 0)
    #expect(groq["reasoning_effort"] == nil)
}
