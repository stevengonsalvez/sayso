import Foundation

public struct ControlSafetyDecision: Codable, Equatable, Sendable {
    public enum Verdict: String, Codable, Sendable {
        case allow
        case confirm
        case deny
    }

    public enum Rule: String, Codable, Sendable {
        case invalidConfidence
        case lowConfidence
        case protectedTarget
        case unsafeText
        case shellTarget
        case invalidAction
        case pointerReview
        case alwaysConfirm
        case targetNameFloor
        case localRisk
    }

    public let verdict: Verdict
    public let rule: Rule
    public let riskScore: Int?

    fileprivate init(_ verdict: Verdict, _ rule: Rule, riskScore: Int? = nil) {
        self.verdict = verdict
        self.rule = rule
        self.riskScore = riskScore
    }

    func refusal(approved: Bool) -> SaysoError? {
        switch verdict {
        case .allow: return nil
        case .confirm:
            return approved ? nil : .invalidAction("Review required before this action can run")
        case .deny:
            switch rule {
            case .invalidConfidence:
                return .invalidAction("Invalid Control confidence")
            case .lowConfidence:
                return .invalidAction("Confidence below Sayso control threshold")
            case .protectedTarget:
                return .protectedTarget
            default:
                return .invalidAction("Control safety policy denied this action")
            }
        }
    }
}

// Ordered checks and the target-name floor are adapted from Freefall (MIT), see macos/LICENSES.md.
public enum ControlPolicy {
    public static let minimumConfidence = 0.60
    private static let reviewScore = 60
    private static let maximumTextBytes = 16_384
    private static let maximumNameBytes = 512
    private static let shellApplications: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
        "co.zeit.hyper", "dev.warp.Warp-Preview"
    ]
    private static let unsafeShellText = try! NSRegularExpression(
        pattern: #"\brm\s+-(?:[a-z]*r[a-z]*f|[a-z]*f[a-z]*r)|\b(?:sudo|mkfs)\b|\bdd\s+if\s*=|:\s*\(\s*\)\s*\{|\b(?:curl|wget)[^|]*\|\s*(?:/\S*/)?(?:ba|z|da|fi)?sh\b|\b(?:diskutil\s+erase\w*|csrutil\s+disable)\b"#,
        options: .caseInsensitive
    )
    private static let destructiveWords: Set<String> = [
        "quit", "close", "delete", "remove", "trash", "empty", "discard", "clear", "erase",
        "archive", "uninstall", "revoke", "deactivate", "cancel", "reset",
        "send", "resend", "reply", "forward", "submit", "post", "share", "publish",
        "pay", "purchase", "order", "transfer", "book", "confirm", "approve"
    ]
    private static let destructiveStems = [
        "delet", "remov", "clos", "clear", "empt", "eras", "archiv", "uninstall", "revok",
        "deactivat", "cancel", "reset", "send", "resend", "repl", "forward", "submi", "post",
        "shar", "publish", "pay", "purchas", "order", "transfer", "book", "confirm", "approv", "unsend"
    ]
    private static let destructiveSuffixes: Set<String> = ["", "s", "es", "d", "ed", "ing", "ion", "ation", "al", "ment", "led", "ted", "red", "ied", "ies", "ting", "tted"]

    static func hasValidConfidence(_ confidence: Double) -> Bool {
        confidence.isFinite && (0 ... 1).contains(confidence)
    }

    public static func evaluate(
        _ step: ControlPlanStep, snapshot: DesktopSnapshot? = nil, bundleIdentifier: String? = nil,
        mode: ControlExecutionMode? = nil
    ) -> ControlSafetyDecision {
        // Hard denials precede every review rule and apply even to an approved step.
        guard hasValidConfidence(step.confidence) else { return .init(.deny, .invalidConfidence) }
        if snapshot?.isProtected == true { return .init(.deny, .protectedTarget) }

        var enteredText: String?
        switch step.action {
        case let .type(text, _):
            enteredText = text
        case let .typeInto(_, text, _):
            enteredText = text
        case let .open(url):
            guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil else {
                return .init(.deny, .invalidAction)
            }
        case let .scroll(lines, _):
            guard Int32(exactly: lines) != nil else { return .init(.deny, .invalidAction) }
        default:
            break
        }
        if let enteredText, isUnsafeText(enteredText) { return .init(.deny, .unsafeText) }
        if let bundleIdentifier, shellApplications.contains(bundleIdentifier),
           enteredText != nil || step.action.isReturnKey {
            return .init(.deny, .shellTarget)
        }

        guard step.confidence >= minimumConfidence else { return .init(.deny, .lowConfidence) }
        switch step.action {
        case .clickAt, .drag: return .init(.confirm, .pointerReview)
        case .press where mode == .background: return .init(.confirm, .alwaysConfirm)
        case .quit, .key(.closeWindow, _), .key(.undo, _), .key(.redo, _):
            return .init(.confirm, .alwaysConfirm)
        default: break
        }
        if step.requiresConfirmation || enteredText?.unicodeScalars.contains(where: {
            CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }) == true {
            return .init(.confirm, .alwaysConfirm)
        }

        let target = target(of: step.action, in: snapshot)
        let score: Int
        switch step.action {
        case .type, .typeInto:
            score = target.role == "AXComboBox" || snapshot != nil && (target.role ?? "").isEmpty ? reviewScore : 25
        case .press, .select:
            score = (snapshot != nil && (target.name ?? "").isEmpty) || (step.candidateTitle ?? "").isEmpty ? reviewScore : 25
        case .key:
            score = reviewScore
        default:
            score = 0
        }

        // A low score or a benign planner label cannot clear the actual target's name floor.
        if [target.name, step.candidateTitle].compactMap({ $0 }).contains(where: isRiskyName) {
            return .init(.confirm, .targetNameFloor, riskScore: score)
        }
        return .init(score >= reviewScore ? .confirm : .allow, .localRisk, riskScore: score)
    }

    // A visual point carries observed AX evidence and exact human review rather than model confidence.
    static func evaluateVisualClick(verifiedTargetName: String) -> ControlSafetyDecision {
        guard !verifiedTargetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .init(.deny, .invalidAction)
        }
        if isRiskyName(verifiedTargetName) { return .init(.deny, .targetNameFloor) }
        return .init(.confirm, .pointerReview)
    }

    private static func target(of action: DesktopAction, in snapshot: DesktopSnapshot?) -> (name: String?, role: String?) {
        switch action {
        case .type, .key(.return, _), .key(.space, _):
            return (snapshot?.focusedTitle, snapshot?.focusedRole)
        case let .typeInto(id, _, _), let .press(id, _), let .select(id, _), let .focus(id, _), let .clickAt(id, _):
            let element = snapshot?.elements.first { $0.id == id }
            return (element?.title, element?.role)
        default:
            return (nil, nil)
        }
    }

    public static func canAutoRun(_ step: ControlPlanStep) -> Bool {
        evaluate(step).verdict == .allow
    }

    public static func requiresConfirmation(_ step: ControlPlanStep) -> Bool {
        evaluate(step).verdict != .allow
    }

    /// Text and UI interactions require the target app to be active.
    public static func requiresActiveTarget(for action: DesktopAction) -> Bool {
        switch action {
        case .type, .typeInto, .scroll, .press, .focus, .select, .clickAt, .drag, .key:
            true
        case .open, .openFolder, .activate, .activateApplication, .quit:
            false
        }
    }

    public static func isDestructiveControlTitle(_ title: String) -> Bool {
        nameWords(title).contains { word in
            destructiveWords.contains(word) || word == "sent"
                || destructiveStems.contains { stem in
                    word.hasPrefix(stem) && destructiveSuffixes.contains(String(word.dropFirst(stem.count)))
                }
        }
    }

    private static func isRiskyName(_ title: String) -> Bool {
        if title.utf8.prefix(maximumNameBytes + 1).count > maximumNameBytes { return true }
        if isDestructiveControlTitle(title) { return true }
        let words = nameWords(title)
        let sensitivePairs: Set<String> = ["sign in", "log in", "security code", "card number", "recovery key"]
        return !Set(words).isDisjoint(with: ["password", "passcode", "credential", "credentials", "cvv", "cvc", "otp"])
            || zip(words, words.dropFirst()).contains { sensitivePairs.contains($0.0 + " " + $0.1) }
    }

    private static func nameWords(_ title: String) -> [String] {
        let separated = title.replacingOccurrences(
            of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression
        )
        return separated.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static func isUnsafeText(_ text: String) -> Bool {
        if text.utf8.prefix(maximumTextBytes + 1).count > maximumTextBytes { return true }
        let normalized = text.replacingOccurrences(of: "${IFS}", with: " ")
            .replacingOccurrences(of: "$IFS", with: " ")
            .replacingOccurrences(of: #"\\(?=[A-Za-z0-9])"#, with: "", options: .regularExpression)
        return unsafeShellText.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) != nil
    }
}

private extension DesktopAction {
    var isReturnKey: Bool {
        if case .key(.return, _) = self { return true }
        return false
    }
}
