package ai.sayso.dictation.polish

import ai.sayso.dictation.core.ModelSpeed
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PolishModelsTest {

    private val registry = PolishRegistry()
    private val cloud = registry.providers.filter { it.needsApiKey }

    /** Every cloud id the app offered before this list. */
    private val removed = listOf(
        "openai/gpt-4.1-mini",
        "openai/gpt-4.1-nano",
        "openai/gpt-4o-mini",
        "anthropic/claude-haiku-4-5",
        "anthropic/claude-sonnet-4-5",
        "gemini/gemini-2.5-flash",
        "gemini/gemini-2.5-flash-lite",
        "groq/llama-3.3-70b-versatile",
        "groq/llama-3.1-8b-instant",
        "openrouter/anthropic/claude-haiku-4.5",
        "openrouter/openai/gpt-4.1-mini",
        "openrouter/google/gemini-2.5-flash",
    )

    @Test
    fun `every removed id maps to a model in the list of the same provider`() {
        for (id in removed) {
            val replacement = PolishModels.retired.getValue(id)
            assertTrue(id, registry.find(replacement) != null)
            assertEquals(id, id.substringBefore('/'), replacement.substringBefore('/'))
            assertEquals(id, replacement, PolishModels.current(id))
            assertFalse(id, registry.find(id) != null)
        }
    }

    @Test
    fun `a retired openrouter id stays with its vendor`() {
        for (id in removed.filter { it.startsWith("openrouter/") }) {
            assertEquals(id, id.split('/')[1], PolishModels.current(id).split('/')[1])
        }
    }

    @Test
    fun `an unknown id of a cloud provider falls back to its first model`() {
        for (provider in cloud.filter { it.id != "openrouter" }) {
            assertEquals(provider.models.first().id, PolishModels.current("${provider.id}/no-such-model"))
        }
    }

    @Test
    fun `an unknown openrouter id stays with its vendor`() {
        for (model in PolishModels.openRouter) {
            val vendor = model.id.split('/')[1]
            val first = PolishModels.openRouter.first { it.id.split('/')[1] == vendor }
            assertEquals(vendor, first.id, PolishModels.current("openrouter/$vendor/no-such-model"))
        }
    }

    @Test
    fun `an unknown openrouter id of a vendor not in the list is left unresolved`() {
        for (id in listOf("openrouter/mistralai/no-such-model", "openrouter/no-such-model")) {
            assertEquals(id, PolishModels.current(id))
            assertTrue(id, registry.find(id) == null)
        }
    }

    @Test
    fun `current and non cloud ids are left alone`() {
        val ids = registry.allModels().map { it.id } + listOf("rules/basic", "local-slm/other", "mystery/model")
        for (id in ids) assertEquals(id, PolishModels.current(id))
    }

    @Test
    fun `each cloud list starts with a fast model and is ordered by speed`() {
        assertEquals(5, cloud.size)
        for (provider in cloud) {
            val speeds = provider.models.map { checkNotNull(it.speed) { it.id } }
            assertEquals(provider.id, ModelSpeed.FAST, speeds.first())
            assertEquals(provider.id, speeds.sorted(), speeds)
        }
    }
}
