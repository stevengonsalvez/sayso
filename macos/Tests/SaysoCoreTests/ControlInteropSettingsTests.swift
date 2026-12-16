import Foundation
import Testing
@testable import SaysoCore

@Suite("Control local access settings")
struct ControlInteropSettingsTests {
    @Test func localAccessDefaultsOffAndPersists() throws {
        let defaults = SaysoSettings()
        #expect(!defaults.controlLocalAccessEnabled)
        let decoded = try JSONDecoder().decode(SaysoSettings.self, from: Data("{}".utf8))
        #expect(!decoded.controlLocalAccessEnabled)
        var enabled = defaults
        enabled.controlLocalAccessEnabled = true
        let roundTrip = try JSONDecoder().decode(SaysoSettings.self, from: JSONEncoder().encode(enabled))
        #expect(roundTrip.controlLocalAccessEnabled)
    }
}
