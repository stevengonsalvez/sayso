package ai.sayso.dictation.polish

import ai.sayso.dictation.core.ApiKeys
import ai.sayso.dictation.core.PolishProvider
import ai.sayso.dictation.core.PolishResult
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import okhttp3.Request

class AnthropicPolisher(baseUrl: String = "https://api.anthropic.com/v1") : PolishProvider {

    private val endpoint = "${PolishHttp.normalise(baseUrl)}/messages"

    override val id = "anthropic"
    override val displayName = "Anthropic"
    override val needsApiKey = true
    override val apiKeyUrl = "https://console.anthropic.com/settings/keys"
    override val supportsCustomPrompt = true
    override val models = PolishModels.anthropic

    override suspend fun polish(
        systemPrompt: String,
        userMessage: String,
        modelName: String,
        apiKey: String?,
    ): PolishResult {
        if (apiKey.isNullOrBlank()) return PolishResult.Failure(ApiKeys.missing(displayName))
        if (!ApiKeys.isSendable(apiKey)) return PolishResult.Failure(ApiKeys.UNSUPPORTED)

        val payload = buildJsonObject {
            put("model", modelName)
            // Haiku thinks unless told not to. Sonnet always thinks, so it gets low effort and
            // room for the thinking on top of the answer.
            if (modelName.startsWith("claude-sonnet")) {
                put("max_tokens", THINKING_MAX_TOKENS)
                putJsonObject("output_config") { put("effort", "low") }
            } else {
                put("max_tokens", MAX_TOKENS)
                putJsonObject("thinking") { put("type", "disabled") }
            }
            put("system", systemPrompt)
            putJsonArray("messages") {
                addJsonObject {
                    put("role", "user")
                    put("content", userMessage)
                }
            }
        }

        val request = Request.Builder()
            .url(endpoint)
            .header("x-api-key", apiKey)
            .header("anthropic-version", ANTHROPIC_VERSION)
            .post(PolishHttp.body(payload))
            .build()

        return PolishHttp.call(request) { root ->
            // A thinking block can come before the answer.
            val blocks = (root["content"] as? JsonArray).orEmpty().filterIsInstance<JsonObject>()
            PolishHttp.string(blocks.firstOrNull { PolishHttp.string(it["type"]) == "text" }?.get("text"))
        }
    }

    private companion object {
        const val MAX_TOKENS = 2048
        const val THINKING_MAX_TOKENS = 8192
        const val ANTHROPIC_VERSION = "2023-06-01"
    }
}
