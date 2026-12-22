import Foundation
import SaysoCore

// Offline speech replay inspired by Freefall's test_voice_e2e.py (MIT, see macos/LICENSES.md).
// Speech selects one test scenario. It never supplies a desktop action or an approval.
public enum FixtureVoiceCommand {
    static let prompts = [
        "happy": "Complete the fixture and calculator sequence",
        "deny": "Deny the final fixture action",
        "cancel": "Cancel the fixture sequence",
        "takeover": "Pause for user takeover",
        "double-escape": "Stop the fixture with double escape",
        "app-switch": "Switch apps during the fixture sequence",
        "stale-element": "Replace the fixture button",
        "clarification": "Clarify the fixture choice",
    ]

    static func match(_ transcript: String) throws -> String {
        let words = transcript.lowercased().split { $0.isWhitespace || $0.isPunctuation }.joined(separator: " ")
        guard let match = prompts.first(where: { $0.value.lowercased() == words }) else {
            throw SaysoError.invalidAction("Unrecognized fixture request. No scenario started.")
        }
        return match.key
    }

    @MainActor
    public static func recognize(file: URL) async throws -> String {
        let transcript = try await FileTranscriber.transcribe(fileURL: file, language: .english, route: .local)
        return try match(transcript.text)
    }
}
