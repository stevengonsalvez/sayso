import Foundation

public struct ControlAuditEntry: Codable, Equatable, Identifiable, Sendable {
    public enum ActionKind: String, Codable, Sendable {
        case type, typeInto, open, openFolder, activate, activateApplication, quit
        case scroll, press, focus, select, clickAt, drag, key

        init(_ action: DesktopAction) {
            switch action {
            case .type: self = .type
            case .typeInto: self = .typeInto
            case .open: self = .open
            case .openFolder: self = .openFolder
            case .activate: self = .activate
            case .activateApplication: self = .activateApplication
            case .quit: self = .quit
            case .scroll: self = .scroll
            case .press: self = .press
            case .focus: self = .focus
            case .select: self = .select
            case .clickAt: self = .clickAt
            case .drag: self = .drag
            case .key: self = .key
            }
        }
    }

    public let id: UUID
    public let timestamp: Date
    public let actionKind: ActionKind
    public let effect: ControlEffect
    public let planningSource: ControlPlanningSource
    public let executionMethod: ControlExecutionMethod
    public let decision: ControlSafetyDecision?
    public let dispatchFailed: Bool
    public let result: String
    private let decisionOnly: Bool

    public init(
        step: ControlPlanStep, effect: ControlEffect,
        executionMethod: ControlExecutionMethod = .unspecified,
        decision: ControlSafetyDecision? = nil, result: String
    ) {
        id = UUID()
        timestamp = .now
        actionKind = .init(step.action)
        self.effect = effect
        planningSource = step.planningSource
        self.executionMethod = executionMethod
        self.decision = decision
        dispatchFailed = false
        self.result = result
        decisionOnly = false
    }

    init(step: ControlPlanStep, decision: ControlSafetyDecision, dispatchFailed: Bool = false) {
        id = UUID()
        timestamp = .now
        actionKind = .init(step.action)
        effect = .unknown
        planningSource = step.planningSource
        executionMethod = .unspecified
        self.decision = decision
        self.dispatchFailed = dispatchFailed
        result = dispatchFailed ? Self.failureResult : Self.decisionResult(decision.verdict)
        decisionOnly = true
    }

    enum VisualClickOutcome {
        case review, posted, failed
    }

    init(visualDecision decision: ControlSafetyDecision?, outcome: VisualClickOutcome) {
        id = UUID()
        timestamp = .now
        actionKind = .clickAt
        effect = .unknown
        planningSource = .model
        executionMethod = outcome == .posted ? .pointerClick : .unspecified
        self.decision = decision
        dispatchFailed = outcome == .failed
        decisionOnly = outcome != .posted
        result = switch outcome {
        case .review: decision.map { Self.decisionResult($0.verdict) } ?? "Unknown review outcome"
        case .posted: ControlOutcome.result(for: ActionKind.clickAt, effect: .unknown)
        case .failed: Self.failureResult
        }
    }

    private static let failureResult = "Control dispatch failed"

    private static func decisionResult(_ verdict: ControlSafetyDecision.Verdict) -> String {
        switch verdict {
        case .allow: "Allowed by Control policy"
        case .confirm: "Control review required"
        case .deny: "Denied by Control policy"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, actionKind, action, effect, planningSource, executionMethod, decision, result, decisionOnly
        case dispatchFailed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        if let kind = try container.decodeIfPresent(ActionKind.self, forKey: .actionKind) {
            actionKind = kind
        } else {
            actionKind = .init(try container.decode(DesktopAction.self, forKey: .action))
        }
        // Legacy rows without typed outcomes remain readable without inferring an effect from prose.
        effect = try container.decodeIfPresent(ControlEffect.self, forKey: .effect) ?? .unknown
        planningSource = try container.decodeIfPresent(ControlPlanningSource.self, forKey: .planningSource) ?? .unknown
        executionMethod = try container.decodeIfPresent(ControlExecutionMethod.self, forKey: .executionMethod) ?? .unspecified
        decision = try container.decodeIfPresent(ControlSafetyDecision.self, forKey: .decision)
        dispatchFailed = try container.decodeIfPresent(Bool.self, forKey: .dispatchFailed) ?? false
        result = try container.decode(String.self, forKey: .result)
        decisionOnly = try container.decodeIfPresent(Bool.self, forKey: .decisionOnly) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(actionKind, forKey: .actionKind)
        try container.encode(effect, forKey: .effect)
        try container.encode(planningSource, forKey: .planningSource)
        try container.encode(executionMethod, forKey: .executionMethod)
        try container.encodeIfPresent(decision, forKey: .decision)
        if dispatchFailed {
            try container.encode(true, forKey: .dispatchFailed)
            try container.encode(true, forKey: .decisionOnly)
            try container.encode(Self.failureResult, forKey: .result)
        } else if decisionOnly, let decision {
            try container.encode(Self.decisionResult(decision.verdict), forKey: .result)
            try container.encode(true, forKey: .decisionOnly)
        } else {
            // Redirect results and legacy prose can contain URLs or other desktop text.
            try container.encode(ControlOutcome.result(for: actionKind, effect: effect), forKey: .result)
        }
    }
}
