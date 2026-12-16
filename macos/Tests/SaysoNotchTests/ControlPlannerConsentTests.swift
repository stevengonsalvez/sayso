import Testing
@testable import SaysoNotch
import SaysoCore

@MainActor
struct ControlPlannerConsentTests {
    @Test func cloudUploadRequiresExplicitConsentForActiveProvider() throws {
        let openAI = try ControlPlannerModel(parsing: "openai:fixture")
        let gemini = try ControlPlannerModel(parsing: "gemini:fixture")
        let local = try ControlPlannerModel(parsing: "ollama:fixture")
        var settings = SaysoSettings()
        settings.controlPlannerModel = "openai:fixture"
        settings.cloudConsentGranted = true
        settings.byokConsentGranted = true
        settings.voiceEditCloudConsent = true

        #expect(!SaysoAppModel.permitsControlPlannerAXUpload(openAI, settings: settings))
        settings.controlPlannerCloudConsentProvider = openAI.apiKeyServiceIdentifier
        #expect(SaysoAppModel.permitsControlPlannerAXUpload(openAI, settings: settings))
        #expect(!SaysoAppModel.permitsControlPlannerAXUpload(gemini, settings: settings))
        #expect(!SaysoAppModel.permitsControlPlannerAXUpload(local, settings: settings))
        #expect(!SaysoAppModel.permitsControlPlannerAXUpload(.jev, settings: settings))

        settings.controlPlannerModel = "openai:another-fixture"
        #expect(SaysoAppModel.permitsControlPlannerAXUpload(openAI, settings: settings))
        settings.controlPlannerModel = nil
        #expect(!SaysoAppModel.permitsControlPlannerAXUpload(openAI, settings: settings))

        settings.controlPlannerModel = "gemini:fixture"
        #expect(!SaysoAppModel.permitsControlPlannerAXUpload(openAI, settings: settings))
        #expect(!SaysoAppModel.permitsControlPlannerAXUpload(gemini, settings: settings))

        settings.controlPlannerModel = "openai:fixture"
        settings.controlPlannerCloudConsentProvider = nil
        #expect(!SaysoAppModel.permitsControlPlannerAXUpload(openAI, settings: settings))
    }
}
