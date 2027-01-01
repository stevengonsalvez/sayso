package ai.sayso.dictation.polish

import ai.sayso.dictation.core.ApiKeys
import ai.sayso.dictation.core.PolishModel
import ai.sayso.dictation.core.PolishProvider
import ai.sayso.dictation.core.PolishResult
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import okhttp3.Request

/** Any `/chat/completions` endpoint: OpenAI, Groq, OpenRouter. */
class OpenAiCompatPolisher(
    override val id: String,
    override val displayName: String,
    override val models: List<PolishModel>,
    override val apiKeyUrl: String?,
    baseUrl: String,
) : PolishProvider {

    private val endpoint = "${PolishHttp.normalise(baseUrl)}/chat/completions"

    override val needsApiKey = true
    override val supportsCustomPrompt = true

    /**
     * Sampling and reasoning parameters, which differ by model and host. A short cleanup should
     * not wait for reasoning, and current Claude and GPT-6 models do not take a temperature.
     */
    private fun JsonObjectBuilder.requestRules(modelName: String) {
        val name = modelName.substringAfterLast('/')
        // Through OpenRouter, Google's model cannot switch reasoning off and gets no temperature.
        val routedGoogle = id == "openrouter" && modelName.startsWith("google/")
        if (!name.startsWith("claude-") && !name.startsWith("gpt-6") && !routedGoogle) put("temperature", 0)
        when {
            // OpenRouter takes one `reasoning` object for every upstream model.
            id == "openrouter" -> putJsonObject("reasoning") { put("effort", if (routedGoogle) "minimal" else "none") }
            id == "openai" && name.startsWith("gpt-6") -> put("reasoning_effort", "none")
            // GPT-OSS cannot switch reasoning off on Groq; low is the least it takes.
            id == "groq" && name.startsWith("gpt-oss") -> {
                put("reasoning_effort", "low")
                put("include_reasoning", false)
            }
            id == "groq" && name.startsWith("qwen") -> put("reasoning_effort", "none")
        }
    }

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
            putJsonArray("messages") {
                addJsonObject {
                    put("role", "system")
                    put("content", systemPrompt)
                }
                addJsonObject {
                    put("role", "user")
                    put("content", userMessage)
                }
            }
            requestRules(modelName)
        }

        val request = Request.Builder()
            .url(endpoint)
            .header("Authorization", "Bearer $apiKey")
            .post(PolishHttp.body(payload))
            .build()

        return PolishHttp.call(request) { root ->
            val message = PolishHttp.firstObject(root["choices"])?.get("message")
            PolishHttp.string((message as? JsonObject)?.get("content"))
        }
    }
}

fun OpenAiPolisher(baseUrl: String = "https://api.openai.com/v1") = OpenAiCompatPolisher(
    id = "openai",
    displayName = "OpenAI",
    models = PolishModels.openAi,
    apiKeyUrl = "https://platform.openai.com/api-keys",
    baseUrl = baseUrl,
)

fun GroqPolisher(baseUrl: String = "https://api.groq.com/openai/v1") = OpenAiCompatPolisher(
    id = "groq",
    displayName = "Groq",
    models = PolishModels.groq,
    apiKeyUrl = "https://console.groq.com/keys",
    baseUrl = baseUrl,
)

fun OpenRouterPolisher(baseUrl: String = "https://openrouter.ai/api/v1") = OpenAiCompatPolisher(
    id = "openrouter",
    displayName = "OpenRouter",
    models = PolishModels.openRouter,
    apiKeyUrl = "https://openrouter.ai/keys",
    baseUrl = baseUrl,
)
