import Foundation

/// A realtime session can propose a task. Only explicit submission releases it to Control.
/// Live preview inspired by Freefall 0.2.0 (MIT), https://github.com/walidboulanouar/freefall.
public struct ControlLiveVoicePreview: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, starting, listening, review, running
    }

    public private(set) var phase: Phase = .idle
    public private(set) var text = ""
    private var session: UUID?
    private var proposal: ControlRealtimeProposal?

    public init() {}

    public mutating func begin(enabled: Bool, microphoneConsent: Bool) -> UUID? {
        guard enabled, microphoneConsent, phase == .idle else { return nil }
        let id = UUID()
        session = id
        phase = .starting
        return id
    }

    public func isCurrent(_ id: UUID) -> Bool { session == id }

    public mutating func started(_ id: UUID) {
        guard isCurrent(id), phase == .starting else { return }
        phase = .listening
    }

    public mutating func feedback(_ value: String, session id: UUID) {
        guard isCurrent(id), phase == .listening else { return }
        text = value
    }

    public mutating func offer(_ task: ControlRealtimeProposal, session id: UUID) {
        guard isCurrent(id), phase == .listening, ControlRealtimeProposal.acceptsGoal(task.goal) else { return }
        proposal = task
        text = task.goal
        phase = .review
    }

    public mutating func decline() -> ControlRealtimeProposal? {
        guard phase == .review else { return nil }
        return clearTurn()
    }

    @discardableResult
    public mutating func cancel() -> Bool? {
        guard phase != .idle else { return nil }
        let ownsControlRun = phase == .running
        self = .init()
        return ownsControlRun
    }

    public mutating func submit() -> ControlRealtimeProposal? {
        guard phase == .review else { return nil }
        phase = .running
        return proposal
    }

    public mutating func settled() -> ControlRealtimeProposal? {
        guard phase == .running else { return nil }
        return clearTurn()
    }

    private mutating func clearTurn() -> ControlRealtimeProposal? {
        let task = proposal
        proposal = nil
        text = ""
        phase = .listening
        return task
    }
}
