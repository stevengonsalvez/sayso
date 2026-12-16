import Foundation
import Testing
@testable import SaysoCore

@Suite struct DesktopControlSettingTests {
    @Test func defaultsOffAndPersistsBothChoices() throws {
        #expect(!SaysoSettings().desktopControlEnabled)
        let older = Data("{\"mode\":\"dictation\"}".utf8)
        #expect(try !JSONDecoder().decode(SaysoSettings.self, from: older).desktopControlEnabled)
        let defaults = try #require(UserDefaults(suiteName: "DesktopControlSettingTests.\(UUID().uuidString)"))
        let store = UserDefaultsSettingsStore(defaults: defaults)
        var settings = store.load()
        #expect(!settings.desktopControlEnabled)
        settings.desktopControlEnabled = true
        store.save(settings)
        #expect(UserDefaultsSettingsStore(defaults: defaults).load().desktopControlEnabled)
        settings.desktopControlEnabled = false
        store.save(settings)
        #expect(!UserDefaultsSettingsStore(defaults: defaults).load().desktopControlEnabled)
    }
}
