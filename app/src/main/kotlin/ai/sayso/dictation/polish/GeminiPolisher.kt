package ai.sayso.dictation.polish

import ai.sayso.dictation.core.ApiKeys
import ai.sayso.dictation.core.PolishProvider
import ai.sayso.dictation.core.PolishResult
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import okhttp3.Request

class GeminiPolisher(baseUrl: String = "https://generativelanguage.googleapis.com/v1beta") : PolishProvider {

    private val base = PolishHttp.normalise(baseUrl)

    override val id = "gemini"
    override val displayName = "Google Gemini"
    override val needsApiKey = true
    override val apiKeyUrl = "https://aistudio.google.com/app/apikey"
    override val supportsCustomPrompt = true
    override val models = PolishModels.gemini

    override suspend fun polish(
        systemPrompt: String,
        userMessage: String,
        modelName: String,
        apiKey: String?,
    ): PolishResult {
        if (apiKey.isNullOrBlank()) return PolishResult.Failure(ApiKeys.missing(displayName))
        if (!ApiKeys.isSendable(apiKey)) return PolishResult.Failure(ApiKeys.UNSUPPORTED)

        val payload = buildJsonObject {
            putJsonObject("systemInstruction") {
                putJsonArray("parts") { addJsonObject { put("text", systemPrompt) } }
            }
            putJsonArray("contents") {
                addJsonObject {
                    put("role", "user")
                    putJsonArray("parts") { addJsonObject { put("text", userMessage) } }
                }
            }
            // Gemini 3 has deprecated temperature. Ask for the least thinking each model allows.
            putJsonObject("generationConfig") {
                putJsonObject("thinkingConfig") {
                    put("thinkingLevel", if (modelName.contains("flash-lite")) "minimal" else "low")
                }
            }
        }

        val request = Request.Builder()
            .url("$base/models/$modelName:generateContent")
            .header("x-goog-api-key", apiKey)
            .post(PolishHttp.body(payload))
            .build()

        return PolishHttp.call(request) { root ->
            val content = PolishHttp.firstObject(root["candidates"])?.get("content") as? JsonObject
            val parts = (content?.get("parts") as? JsonArray).orEmpty().filterIsInstance<JsonObject>()
            parts.filter { (it["thought"] as? JsonPrimitive)?.booleanOrNull != true }
                .mapNotNull { PolishHttp.string(it["text"]) }
                .joinToString("")
        }
    }
}
