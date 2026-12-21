import Foundation
import Testing
@testable import SaysoCore

@Test func newOpenAIAndAnthropicModelsGetOnlyParametersTheyAccept() throws {
    let openAI = try #require(URL(string: "https://api.openai.com/v1"))
    let anthropic = try #require(URL(string: "https://api.anthropic.com/v1"))
    let groq = try #require(URL(string: "https://api.groq.com/openai/v1"))
    #expect(ChatRequestPolicy.temperature(baseURL: anthropic, model: "claude-haiku-5-5") == nil)
    #expect(ChatRequestPolicy.temperature(baseURL: openAI, model: "gpt-6-luna") == nil)
    #expect(ChatRequestPolicy.reasoningEffort(baseURL: openAI, model: "gpt-6-luna") == "none")
    #expect(ChatRequestPolicy.temperature(baseURL: openAI, model: "gpt-4.1-mini") == 0)
    #expect(ChatRequestPolicy.reasoningEffort(baseURL: openAI, model: "gpt-4.1-mini") == nil)
    #expect(ChatRequestPolicy.temperature(baseURL: groq, model: "openai/gpt-oss-20b") == 0)
    #expect(ChatRequestPolicy.reasoningEffort(baseURL: groq, model: "openai/gpt-oss-20b") == nil)
}
