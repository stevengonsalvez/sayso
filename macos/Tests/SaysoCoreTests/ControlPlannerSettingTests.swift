import Foundation
import Testing
@testable import SaysoCore

struct ControlPlannerSettingTests {
    @Test func legacySettingsLeavePlannerUnset() throws {
        let settings = try JSONDecoder().decode(SaysoSettings.self, from: Data(#"{"desktopControlEnabled":true}"#.utf8))
        #expect(settings.desktopControlEnabled)
        #expect(settings.controlPlannerModel == nil)
    }

    @Test func storesVendorModelAndPreservesUnsupportedStrings() throws {
        for selection in ["ollama:qwen2.5:3b", "openrouter:fixture/model", "unknown:fixture", ""] {
            var settings = SaysoSettings()
            settings.controlPlannerModel = selection
            let data = try JSONEncoder().encode(settings)
            #expect(try JSONDecoder().decode(SaysoSettings.self, from: data).controlPlannerModel == selection)
        }
    }

    @Test func malformedStoredValueCannotDefaultToJev() throws {
        for invalid in ["null", "false", "42", "[]"] {
            let data = Data("{\"desktopControlEnabled\":true,\"controlPlannerModel\":\(invalid)}".utf8)
            let settings = try JSONDecoder().decode(SaysoSettings.self, from: data)
            #expect(settings.desktopControlEnabled)
            #expect(settings.controlPlannerModel == "")
        }
    }
}
