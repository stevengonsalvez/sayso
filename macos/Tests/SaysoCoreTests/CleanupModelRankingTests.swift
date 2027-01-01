import Foundation
import Testing
@testable import SaysoCore

private func option(
    _ id: String, tps: Int? = nil, tier: ModelLatencyTier = .medium, ms: Int? = nil,
    input: Double? = nil, output: Double? = nil, recommended: Bool = false
) -> CloudModelOption {
    CloudModelOption(
        id: id, displayName: id, summary: "", latencyTier: tier, estimatedLatencyMs: ms,
        isRecommended: recommended, inputPricePerMTok: input, outputPricePerMTok: output, tokensPerSecond: tps
    )
}

private func provider(_ models: [CloudModelOption]) -> CloudProvider {
    CloudProvider(
        id: "p", displayName: "P", defaultBaseURL: "https://example.test", apiKeyURL: nil,
        keychainServiceIdentifier: "p", supportedKinds: [.cleanup], transcriptionModels: [], cleanupModels: models
    )
}

@Test func cleanupModelsListFastestFirst() {
    let ranked = provider([option("slow", tps: 80), option("fast", tps: 600), option("mid", tps: 200)])
        .cleanupModelsBySpeed.map(\.id)
    #expect(ranked == ["fast", "mid", "slow"])
}

@Test func equalSpeedIsBrokenByCheaperFirst() {
    let ranked = provider([
        option("dear", tps: 300, input: 3, output: 15),
        option("cheap", tps: 300, input: 0.1, output: 0.4),
    ]).cleanupModelsBySpeed.map(\.id)
    #expect(ranked == ["cheap", "dear"])
}

@Test func modelsWithoutASpeedFigureSortAfterMeasuredOnes() {
    let ranked = provider([option("unknown", tier: .instant), option("measured", tps: 50)])
        .cleanupModelsBySpeed.map(\.id)
    #expect(ranked == ["measured", "unknown"])
}

@Test func theDefaultCleanupModelIsTheRecommendedOneElseTheFastest() {
    #expect(provider([option("a", tps: 500), option("b", tps: 100, recommended: true)]).defaultCleanupModel?.id == "b")
    #expect(provider([option("a", tps: 100), option("b", tps: 500)]).defaultCleanupModel?.id == "b")
}

@Test func speedAndCostBadgesShowTheFigures() {
    let model = option("m", tps: 480, input: 0.05, output: 0.08)
    #expect(model.speedBadge == "⚡ 480 tok/s")
    #expect(model.costBadge == "$0.05 in / $0.08 out per 1M tokens, est. Dec 2026")
    #expect(option("n", tps: 90, input: 3, output: 15).speedBadge == "90 tok/s")
    #expect(option("none").costBadge == nil)
}

// MARK: Catalog data (#184)

@Test func everyBYOKCleanupModelShowsASourcedPriceAndNoInventedLatency() {
    for provider in CloudProviderCatalog.all where !["sayso", "custom"].contains(provider.id) {
        for model in provider.cleanupModels {
            #expect(model.inputPricePerMTok != nil && model.outputPricePerMTok != nil, "\(provider.id)/\(model.id) has no price")
            #expect(!(model.figuresSource ?? "").isEmpty, "\(provider.id)/\(model.id) has no source")
            #expect(model.estimatedLatencyMs == nil, "\(provider.id)/\(model.id) carries an unsourced latency")
            #expect(model.costBadge != nil)
        }
    }
}

@Test func theGroqPickerListsFastestFirstWithPublishedSpeed() {
    let ids = CloudProviderCatalog.groq.cleanupModelsBySpeed.map(\.id)
    #expect(ids == ["openai/gpt-oss-20b", "openai/gpt-oss-120b", "qwen/qwen3.8-27b"])
    #expect(CloudProviderCatalog.groq.defaultCleanupModel?.id == "openai/gpt-oss-20b")
}

@Test func noListedCleanupModelIsOneThatWasRetired() {
    for (providerId, replacements) in CloudProviderCatalog.retiredCleanupModelReplacements {
        let listed = CloudProviderCatalog.provider(for: providerId)?.cleanupModels.map(\.id) ?? []
        for (retired, replacement) in replacements {
            #expect(!listed.contains(retired), "\(providerId)/\(retired) is retired but still listed")
            #expect(listed.contains(replacement), "\(providerId)/\(replacement) is not listed")
        }
    }
}

@Test func everyCleanupModelTheOldCatalogListedIsMappedOrStillListed() {
    let oldCatalog: [String: [String]] = [
        "groq": ["llama-3.1-8b-instant", "llama-3.3-70b-versatile", "mixtral-8x7b-32768"],
        "openai": ["gpt-4o-mini", "gpt-4.1-mini", "gpt-4o"],
        "anthropic": ["claude-3-5-haiku-latest", "claude-3-5-sonnet-latest"],
        "deepseek": ["deepseek-chat", "deepseek-reasoner"],
        "google": ["gemini-2.0-flash"],
        "xai": ["grok-2-latest"],
        "openrouter": ["anthropic/claude-3.5-haiku"],
        "mistral": ["mistral-small-latest"],
    ]
    for (providerId, ids) in oldCatalog {
        let provider = CloudProviderCatalog.provider(for: providerId)
        for id in ids {
            let listed = provider?.cleanupModels.contains { $0.id == id } ?? false
            let mapped = CloudProviderCatalog.retiredCleanupModelReplacement(for: id, providerId: providerId) != nil
            #expect(listed || mapped, "\(providerId)/\(id) would keep being sent")
        }
    }
}

@Test func aSavedRetiredCleanupModelMovesToItsReplacement() {
    var settings = SaysoSettings()
    settings.selectedCloudCleanupModelId = "llama-3.1-8b-instant"
    settings.migrateRetiredCleanupModels()
    #expect(settings.selectedCloudCleanupModelId == "openai/gpt-oss-20b")
    #expect(settings.byokCleanupModel == "openai/gpt-oss-20b")
}

@Test func theMappingIsPerProviderSoACustomEndpointKeepsItsModelName() {
    var settings = SaysoSettings()
    settings.selectedCloudCleanupProviderId = "custom"
    settings.selectedCloudCleanupModelId = "deepseek-chat"
    settings.byokCleanupBaseURL = "https://llm.internal.example/v1"
    settings.byokCleanupModel = "deepseek-chat"
    settings.migrateRetiredCleanupModels()
    #expect(settings.selectedCloudCleanupModelId == "deepseek-chat")
    #expect(settings.byokCleanupModel == "deepseek-chat")
}

@Test func anUnlistedModelOfAFixedListProviderFallsBackToItsDefault() {
    var settings = SaysoSettings()
    settings.selectedCloudCleanupProviderId = "anthropic"
    settings.selectedCloudCleanupModelId = "claude-3-5-haiku-20241022"
    settings.byokCleanupBaseURL = CloudProviderCatalog.anthropic.defaultBaseURL
    settings.byokCleanupModel = "claude-3-5-haiku-20241022"
    settings.migrateRetiredCleanupModels()
    #expect(settings.selectedCloudCleanupModelId == "claude-haiku-5-5")
    #expect(settings.byokCleanupModel == "claude-haiku-5-5")
}

@Test func aProfileOverrideOfARetiredModelIsMigrated() {
    var settings = SaysoSettings()
    settings.dictationProfile = DictationProfile(name: "Mail", cleanupModelOverride: "gpt-4o")
    settings.dictationProfileOverrides = [
        .init(bundleIdentifier: "com.example.app", profile: DictationProfile(name: "App", cleanupModelOverride: "grok-2-latest")),
        .init(bundleIdentifier: "com.example.other", profile: DictationProfile(name: "Other", cleanupModelOverride: "my-own-model")),
    ]
    settings.migrateRetiredCleanupModels()
    #expect(settings.dictationProfile.cleanupModelOverride == "gpt-6.1-terra")
    #expect(settings.dictationProfileOverrides[0].profile.cleanupModelOverride == "grok-4.20-0309-non-reasoning")
    #expect(settings.dictationProfileOverrides[1].profile.cleanupModelOverride == "my-own-model")
}

@Test func thePickerLabelCarriesNameSpeedAndCostInOneLine() throws {
    let model = try #require(CloudProviderCatalog.groq.cleanupModelsBySpeed.first)
    #expect(model.pickerLabel == "GPT OSS 20B  ·  ⚡ 1000 tok/s  ·  $0.17 in / $0.36 out per 1M tokens, est. Dec 2026")
}

@Test func pricesShowTwoDecimalsUnlessMoreAreNeeded() {
    #expect(option("a", input: 0.8, output: 4).costBadge == "$0.80 in / $4.00 out per 1M tokens, est. Dec 2026")
    #expect(option("b", input: 0.075, output: 1.32).costBadge == "$0.075 in / $1.32 out per 1M tokens, est. Dec 2026")
}

@Test func savedRetiredTranslationAndVoiceEditModelsMoveToTheirReplacements() {
    let openAI = CloudProviderCatalog.retiredCleanupModelReplacements["openai", default: [:]]
    #expect(Set(openAI.keys) == ["gpt-4o-mini", "gpt-4.1-mini", "gpt-4o"])
    for (old, new) in openAI {
        var settings = SaysoSettings()
        settings.byokTranslationModel = old
        settings.byokRewriteModel = old
        settings.migrateRetiredCleanupModels()
        #expect(settings.byokTranslationModel == new, "\(old)")
        #expect(settings.byokRewriteModel == new, "\(old)")
    }
}

@Test func aCustomEndpointKeepsItsTranslationAndVoiceEditModelNames() {
    var settings = SaysoSettings()
    settings.byokBaseURL = "https://llm.internal.example/v1"
    settings.byokTranslationModel = "gpt-4.1-mini"
    settings.byokRewriteModel = "gpt-4o"
    settings.migrateRetiredCleanupModels()
    #expect(settings.byokTranslationModel == "gpt-4.1-mini")
    #expect(settings.byokRewriteModel == "gpt-4o")
}

private let openAIBase = CloudProviderCatalog.openAI.defaultBaseURL
private let sameOpenAIAddresses = [openAIBase + "/", "  \(openAIBase) ", " \(openAIBase)/\n",
    "https://api.openai.com:443/v1", "HTTPS://API.OpenAI.COM/v1"]

private let otherAddresses = [
    openAIBase + "/proxy/", "https://api.openai.com:8443/v1", "https://api.openai.com/V1",
    "http://api.openai.com/v1", openAIBase + "?region=eu", openAIBase + "#eu",
    "https://user@api.openai.com/v1", "api.openai.com/v1", ""]

@Test(arguments: sameOpenAIAddresses)
func aSlashOrSpacesRoundTheAddressStillMigrateTranslationAndVoiceEdit(address: String) {
    var settings = SaysoSettings()
    settings.byokBaseURL = address
    settings.byokTranslationModel = "gpt-4.1-mini"
    settings.byokRewriteModel = "gpt-4.1-mini"
    settings.migrateRetiredCleanupModels()
    #expect(settings.byokTranslationModel == "gpt-6-luna")
    #expect(settings.byokRewriteModel == "gpt-6-luna")
}

@Test(arguments: sameOpenAIAddresses)
func aSlashOrSpacesRoundTheAddressStillMigrateTheCleanupModel(address: String) {
    var settings = SaysoSettings()
    settings.selectedCloudCleanupProviderId = "openai"
    settings.byokCleanupBaseURL = address
    settings.byokCleanupModel = "gpt-4.1-mini"
    settings.migrateRetiredCleanupModels()
    #expect(settings.byokCleanupModel == "gpt-6-luna")
}

@Test(arguments: otherAddresses)
func anotherAddressKeepsEveryModelName(address: String) {
    var settings = SaysoSettings()
    settings.selectedCloudCleanupProviderId = "openai"
    settings.byokBaseURL = address
    settings.byokCleanupBaseURL = address
    settings.byokTranslationModel = "gpt-4.1-mini"
    settings.byokRewriteModel = "gpt-4.1-mini"
    settings.byokCleanupModel = "gpt-4.1-mini"
    settings.migrateRetiredCleanupModels()
    #expect(settings.byokTranslationModel == "gpt-4.1-mini")
    #expect(settings.byokRewriteModel == "gpt-4.1-mini")
    #expect(settings.byokCleanupModel == "gpt-4.1-mini")
}
