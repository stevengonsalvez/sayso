/// Mode semantics adapted from Freefall's MIT-licensed protocol.
/// https://github.com/walidboulanouar/freefall/blob/38935eb473e61f1976d1522080972f3a8f081107/protocol/README.md
public enum ControlExecutionMode: String, Codable, CaseIterable, Sendable {
    case dryRun = "dry-run"
    case background
    case drive
    case guide

    public var title: String {
        switch self {
        case .dryRun: "Dry-run"
        case .background: "Background"
        case .drive: "Drive"
        case .guide: "Guide"
        }
    }

    func allowsPlanning(for action: DesktopAction) -> Bool {
        self != .background || allowsDispatch(for: action)
    }

    public func allowsDispatch(for action: DesktopAction) -> Bool {
        switch self {
        case .dryRun, .guide:
            return false
        case .background:
            switch action {
            case .type, .typeInto, .press, .scroll, .select, .key:
                return true
            case .focus, .clickAt, .drag, .open, .openFolder, .activate, .activateApplication, .quit:
                return false
            }
        case .drive:
            return true
        }
    }

    func requiresReview(for step: ControlPlanStep) -> Bool {
        if self == .background, case .press = step.action { return true }
        return ControlPolicy.requiresConfirmation(step)
    }
}
