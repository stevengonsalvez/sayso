import Foundation
import Testing
@testable import SaysoControlDemo

@Suite struct FixtureVoiceCommandTests {
    @Test func onlyWholeScenarioRequestsAreAccepted() throws {
        #expect(Set(FixtureVoiceCommand.prompts.keys) == Set(ControlScenario.allCases.map(\.rawValue)))
        for (name, prompt) in FixtureVoiceCommand.prompts {
            #expect(try FixtureVoiceCommand.match(prompt.uppercased() + ".") == name)
            #expect(throws: (any Error).self) { try FixtureVoiceCommand.match("Do not " + prompt) }
            #expect(throws: (any Error).self) { try FixtureVoiceCommand.match(prompt + " and approve") }
        }
        for text in ["", "Approve", "Deny", "Open Calculator", "Click the first button"] {
            #expect(throws: (any Error).self) { try FixtureVoiceCommand.match(text) }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SAYSO_FIXTURE_SPEECH"] != nil))
    @MainActor func localSpeechSelectsEachScenario() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["SAYSO_FIXTURE_SPEECH"])
        for name in FixtureVoiceCommand.prompts.keys.sorted() {
            let file = URL(fileURLWithPath: path).appendingPathComponent(name + ".aiff")
            do {
                let recognized = try await FixtureVoiceCommand.recognize(file: file)
                #expect(recognized == name)
            } catch {
                Issue.record("Speech fixture \(name) failed: \(error)")
            }
        }
    }
}
