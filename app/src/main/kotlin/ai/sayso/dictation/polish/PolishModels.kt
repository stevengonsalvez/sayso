package ai.sayso.dictation.polish

import ai.sayso.dictation.core.ModelSpeed.FAST
import ai.sayso.dictation.core.ModelSpeed.MEDIUM
import ai.sayso.dictation.core.PolishModel

/**
 * The cloud cleanup models, fastest first. Taken from the macOS catalog
 * (`CloudProviderCatalog.swift`), except that OpenRouter here also lists an OpenAI and a Google
 * model, so a saved choice of either stays with its vendor. Speed is relative within a provider.
 */
object PolishModels {

    val openAi = listOf(
        PolishModel("openai/gpt-6-luna", "GPT-6 Luna", FAST),
        PolishModel("openai/gpt-6.1-terra", "GPT-6.1 Terra", MEDIUM),
    )

    val anthropic = listOf(
        PolishModel("anthropic/claude-haiku-5-5", "Claude Haiku 5.5", FAST),
        PolishModel("anthropic/claude-sonnet-5-6", "Claude Sonnet 5.6", MEDIUM),
    )

    val gemini = listOf(
        PolishModel("gemini/gemini-3.5-flash-lite", "Gemini 3.5 Flash-Lite", FAST),
        PolishModel("gemini/gemini-3.8-flash", "Gemini 3.8 Flash", MEDIUM),
    )

    val groq = listOf(
        PolishModel("groq/openai/gpt-oss-20b", "GPT OSS 20B", FAST),
        PolishModel("groq/openai/gpt-oss-120b", "GPT OSS 120B", MEDIUM),
        PolishModel("groq/qwen/qwen3.8-27b", "Qwen 3.8 27B (Preview)", MEDIUM),
    )

    val openRouter = listOf(
        PolishModel("openrouter/anthropic/claude-haiku-5.5", "Claude Haiku 5.5", FAST),
        PolishModel("openrouter/openai/gpt-6-luna", "GPT-6 Luna", FAST),
        PolishModel("openrouter/google/gemini-3.5-flash-lite", "Gemini 3.5 Flash-Lite", FAST),
        PolishModel("openrouter/deepseek/deepseek-v4.1-flash-1214", "DeepSeek V4.1 Flash", FAST),
    )

    /** Every id this app used to offer, and what a saved choice of it becomes. */
    val retired = mapOf(
        "openai/gpt-4.1-mini" to "openai/gpt-6-luna",
        "openai/gpt-4.1-nano" to "openai/gpt-6-luna",
        "openai/gpt-4o-mini" to "openai/gpt-6-luna",
        "anthropic/claude-haiku-4-5" to "anthropic/claude-haiku-5-5",
        "anthropic/claude-sonnet-4-5" to "anthropic/claude-sonnet-5-6",
        "gemini/gemini-2.5-flash" to "gemini/gemini-3.5-flash-lite",
        "gemini/gemini-2.5-flash-lite" to "gemini/gemini-3.5-flash-lite",
        "groq/llama-3.3-70b-versatile" to "groq/openai/gpt-oss-120b",
        "groq/llama-3.1-8b-instant" to "groq/openai/gpt-oss-20b",
        "openrouter/anthropic/claude-haiku-4.5" to "openrouter/anthropic/claude-haiku-5.5",
        "openrouter/openai/gpt-4.1-mini" to "openrouter/openai/gpt-6-luna",
        "openrouter/google/gemini-2.5-flash" to "openrouter/google/gemini-3.5-flash-lite",
    )

    private val byProvider =
        listOf(openAi, anthropic, gemini, groq, openRouter).associateBy { it.first().providerId }

    /**
     * The id to use for a saved choice: a retired id becomes its replacement, and an unknown id of
     * a cloud provider becomes that provider's first model. OpenRouter lists several vendors, so an
     * unknown id there becomes the first model of the same vendor, and is returned unchanged (no
     * model found, cleanup skipped) when the list has none. Other ids are returned unchanged.
     */
    fun current(savedId: String): String {
        val id = retired[savedId] ?: savedId
        val models = byProvider[id.substringBefore('/')] ?: return id
        if (models.any { it.id == id }) return id
        if (models !== openRouter) return models.first().id
        val vendor = id.split('/').takeIf { it.size > 2 }?.get(1) ?: return id
        return models.firstOrNull { it.id.split('/')[1] == vendor }?.id ?: id
    }
}
