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
    #expect(model.costBadge == "$0.05 in / $0.08 out per 1M tokens")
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
    let retired = Set(CloudProviderCatalog.retiredCleanupModelReplacements.keys)
    for provider in CloudProviderCatalog.all {
        for model in provider.cleanupModels {
            #expect(!retired.contains(model.id), "\(provider.id)/\(model.id) is retired")
        }
    }
    for replacement in CloudProviderCatalog.retiredCleanupModelReplacements.values {
        #expect(CloudProviderCatalog.all.contains { $0.cleanupModels.contains { $0.id == replacement } }, "\(replacement) is not listed")
    }
}

@Test func aSavedRetiredCleanupModelMovesToItsReplacement() {
    var settings = SaysoSettings()
    settings.selectedCloudCleanupModelId = "llama-3.1-8b-instant"
    settings.byokCleanupModel = "my-own-model"
    settings.migrateRetiredCleanupModels()
    #expect(settings.selectedCloudCleanupModelId == "openai/gpt-oss-20b")
    #expect(settings.byokCleanupModel == "my-own-model")
}

@Test func thePickerLabelCarriesNameSpeedAndCostInOneLine() throws {
    let model = try #require(CloudProviderCatalog.groq.cleanupModelsBySpeed.first)
    #expect(model.pickerLabel == "GPT OSS 20B  ·  ⚡ 1000 tok/s  ·  $0.17 in / $0.36 out per 1M tokens")
}

@Test func pricesShowTwoDecimalsUnlessMoreAreNeeded() {
    #expect(option("a", input: 0.8, output: 4).costBadge == "$0.80 in / $4.00 out per 1M tokens")
    #expect(option("b", input: 0.075, output: 1.32).costBadge == "$0.075 in / $1.32 out per 1M tokens")
}
