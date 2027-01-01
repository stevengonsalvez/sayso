import Foundation

/// State of the onboarding "Start Test" card. A test is owned by one recording
/// session; a result or failure from any other session is ignored. Every way a
/// test can end leaves either a transcript or a readable failure, never silence.
public struct OnboardingTestState: Equatable, Sendable {
    public private(set) var sessionID: UUID?
    public private(set) var transcriptID: UUID?
    public private(set) var transcriptText: String?
    public private(set) var failure: String?

    public init() {}

    public var isActive: Bool { sessionID != nil }

    public static let genericFailure = "The test could not start. Try again."
    public static let noSpeechFailure = "No speech was heard. Check your microphone, then try again."

    public func owns(_ session: UUID?) -> Bool {
        guard let sessionID else { return false }
        return sessionID == session
    }

    /// A new run clears the previous transcript and failure.
    public mutating func begin(session: UUID) {
        sessionID = session
        transcriptID = nil
        transcriptText = nil
        failure = nil
    }

    /// A start that never produced a session, such as a rejected request.
    public mutating func reject(_ message: String?) {
        guard !isActive else { return }
        failure = Self.readable(message)
    }

    public mutating func complete(transcriptID: UUID, text: String) {
        sessionID = nil
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            self.transcriptID = nil
            transcriptText = nil
            failure = Self.noSpeechFailure
            return
        }
        self.transcriptID = transcriptID
        transcriptText = text
        failure = nil
    }

    /// Ends the run owned by `session`. A failure message is kept for the card;
    /// a plain cancel leaves it empty.
    public mutating func end(session: UUID?, failure message: String? = nil, failed: Bool = false) {
        guard owns(session) else { return }
        sessionID = nil
        failure = failed ? Self.readable(message) : nil
    }

    /// Clears a finished result when the onboarding page reopens. A live run is kept.
    public mutating func reset() {
        guard !isActive else { return }
        transcriptID = nil
        transcriptText = nil
        failure = nil
    }

    static func readable(_ message: String?) -> String {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? genericFailure : trimmed
    }
}
