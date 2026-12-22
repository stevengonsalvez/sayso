import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

public struct DesktopElement: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let role: String
    public let title: String
    public let supportsPress: Bool
    public let supportsFocus: Bool
    public let supportsSelection: Bool
    public let supportsPointerClick: Bool

    public init(
        id: String,
        role: String,
        title: String,
        supportsPress: Bool = true,
        supportsFocus: Bool = false,
        supportsSelection: Bool = false,
        supportsPointerClick: Bool = false
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.supportsPress = supportsPress
        self.supportsFocus = supportsFocus
        self.supportsSelection = supportsSelection
        self.supportsPointerClick = supportsPointerClick
    }
}

public struct DesktopSnapshot: Codable, Equatable, Sendable {
    public let processIdentifier: Int32
    public let applicationName: String
    public let windowTitle: String
    public let focusedRole: String
    public let focusedTitle: String?
    public let focusedValue: String
    public let isProtected: Bool
    public let observations: [String]
    public let elements: [DesktopElement]

    public init(
        processIdentifier: Int32, applicationName: String, windowTitle: String,
        focusedRole: String, focusedValue: String, isProtected: Bool,
        observations: [String] = [],
        elements: [DesktopElement] = [],
        focusedTitle: String? = nil
    ) {
        self.processIdentifier = processIdentifier
        self.applicationName = applicationName
        self.windowTitle = windowTitle
        self.focusedRole = focusedRole
        self.focusedTitle = focusedTitle
        self.focusedValue = focusedValue
        self.isProtected = isProtected
        self.observations = observations
        self.elements = elements
    }

    public var fingerprint: String {
        // Capability flags bind a plan to the visible interaction method, not just its title.
        // Transient pointer visibility is rechecked immediately before an HID click.
        // Read-only observations (clocks, timers, results) are excluded so live text cannot stale a plan;
        // ControlOutcome compares them separately as effect evidence.
        let visibleControls = elements.map {
            [$0.id, $0.role, $0.title, $0.supportsPress.description, $0.supportsFocus.description, $0.supportsSelection.description]
                .joined(separator: "\u{1F}")
        }
            .joined(separator: "\u{1E}")
        return [String(processIdentifier), applicationName, windowTitle, focusedRole, focusedTitle ?? "", focusedValue, isProtected.description, visibleControls]
            .joined(separator: "|")
    }
    func verifySameInteractionSurface(as other: DesktopSnapshot) throws {
        guard !isProtected else { throw SaysoError.protectedTarget }
        guard processIdentifier == other.processIdentifier, applicationName == other.applicationName,
              windowTitle == other.windowTitle, elements == other.elements else {
            throw SaysoError.staleTarget
        }
    }
}

public enum DesktopKey: String, Codable, CaseIterable, Sendable {
    case tab
    case up
    case down
    case left
    case right
    case space
    case `return`
    case escape
    case undo
    case redo
    case closeWindow
    case goBack
    case goForward
    case nextTab
    case previousTab

    static func parse(_ value: String) -> DesktopKey? {
        switch value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "tab": .tab
        case "up", "up arrow": .up
        case "down", "down arrow": .down
        case "left", "left arrow": .left
        case "right", "right arrow": .right
        case "space", "spacebar": .space
        case "return", "enter": .return
        case "escape", "esc": .escape
        default: nil
        }
    }

    var virtualKey: CGKeyCode {
        switch self {
        case .tab: 48
        case .up: 126
        case .down: 125
        case .left: 123
        case .right: 124
        case .space: 49
        case .return: 36
        case .escape: 53
        case .undo: 6
        case .redo: 6
        case .closeWindow: 13
        case .goBack: 33
        case .goForward: 30
        case .nextTab: 48
        case .previousTab: 48
        }
    }

    var modifierFlags: CGEventFlags {
        switch self {
        case .goBack, .goForward, .undo, .closeWindow: .maskCommand
        case .redo: [.maskCommand, .maskShift]
        case .nextTab: .maskControl
        case .previousTab: [.maskControl, .maskShift]
        default: []
        }
    }

    var commandCharacter: String? {
        switch self {
        case .undo: "z"
        case .redo: "z"
        case .closeWindow: "w"
        case .goBack: "["
        case .goForward: "]"
        case .tab, .up, .down, .left, .right, .space, .return, .escape, .nextTab, .previousTab: nil
        }
    }

    func resolvedVirtualKey() async -> CGKeyCode {
        guard let commandCharacter else { return virtualKey }
        return await MainActor.run {
            Self.resolvedKeyCode(
                Self.currentLayoutKeyCode(producing: commandCharacter),
                fallback: virtualKey
            )
        }
    }

    static func keyCode(
        producing character: String,
        translated: (CGKeyCode) -> String?
    ) -> CGKeyCode? {
        let expected = character.lowercased()
        for rawKeyCode in 0 ... 127 {
            let keyCode = CGKeyCode(rawKeyCode)
            if translated(keyCode)?.lowercased() == expected { return keyCode }
        }
        return nil
    }

    static func resolvedKeyCode(_ translatedKeyCode: CGKeyCode?, fallback: CGKeyCode) -> CGKeyCode {
        translatedKeyCode ?? fallback
    }

    private static func currentLayoutKeyCode(producing character: String) -> CGKeyCode? {
        guard let inputSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let rawLayoutData = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(rawLayoutData).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layoutData) else { return nil }
        return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            keyCode(producing: character) { translatedCharacter(for: $0, layout: layout) }
        }
    }

    private static func translatedCharacter(
        for keyCode: CGKeyCode,
        layout: UnsafePointer<UCKeyboardLayout>
    ) -> String? {
        var deadKeyState: UInt32 = 0
        var actualLength = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let result = UCKeyTranslate(
            layout,
            keyCode,
            UInt16(kUCKeyActionDown),
            UInt32((cmdKey >> 8) & 0xFF),
            UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            characters.count,
            &actualLength,
            &characters
        )
        guard result == noErr, actualLength > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: actualLength)
    }
}

public struct InstalledDesktopApplication: Equatable, Sendable {
    public let name: String
    public let bundleIdentifier: String
    public let applicationURL: URL

    public init(name: String, bundleIdentifier: String, applicationURL: URL) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.applicationURL = applicationURL.standardizedFileURL
    }

    public static func available(fileManager: FileManager = .default) -> [InstalledDesktopApplication] {
        let standardDirectories = fileManager.urls(
            for: .applicationDirectory,
            in: [.userDomainMask, .localDomainMask, .systemDomainMask]
        ) + [URL(fileURLWithPath: "/System/Library/CoreServices", isDirectory: true)]
        var applications: [InstalledDesktopApplication] = []
        var seenPaths = Set<String>()

        for directory in standardDirectories {
            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let applicationURL as URL in enumerator where applicationURL.pathExtension == "app" {
                let standardizedURL = applicationURL.standardizedFileURL
                guard seenPaths.insert(standardizedURL.path).inserted,
                      let bundle = Bundle(url: standardizedURL),
                      let bundleIdentifier = bundle.bundleIdentifier else { continue }
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? standardizedURL.deletingPathExtension().lastPathComponent
                guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                applications.append(.init(name: name, bundleIdentifier: bundleIdentifier, applicationURL: standardizedURL))
            }
        }
        return applications.sorted {
            ($0.name, $0.bundleIdentifier, $0.applicationURL.path)
                < ($1.name, $1.bundleIdentifier, $1.applicationURL.path)
        }
    }

    public static func validatesLaunchTarget(
        bundleIdentifier: String,
        applicationURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let standardizedURL = applicationURL.standardizedFileURL.resolvingSymlinksInPath()
        guard standardizedURL.pathExtension.lowercased() == "app",
              (try? standardizedURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              fileManager.fileExists(atPath: standardizedURL.path) else { return false }

        let contentsInfo = standardizedURL.appendingPathComponent("Contents/Info.plist")
        let wrappedInfos = wrappedApplicationURLs(in: standardizedURL, fileManager: fileManager)
            .map { $0.appendingPathComponent("Info.plist") }

        return ([contentsInfo] + wrappedInfos).contains { infoURL in
            guard let data = try? Data(contentsOf: infoURL),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let currentBundleIdentifier = info["CFBundleIdentifier"] as? String else { return false }
            return currentBundleIdentifier == bundleIdentifier
        }
    }

    static func activationBundleURL(bundleURL: URL?, bundleIdentifier: String?) -> URL? {
        guard let bundleURL, bundleURL.isFileURL, let bundleIdentifier else { return nil }
        let applicationURL = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard validatesLaunchTarget(bundleIdentifier: bundleIdentifier, applicationURL: applicationURL) else {
            return nil
        }
        return applicationURL
    }

    public static func matchesRunningApplication(
        bundleURL: URL?,
        plannedApplicationURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let bundleURL else { return false }
        let runningURL = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let plannedURL = plannedApplicationURL.standardizedFileURL.resolvingSymlinksInPath()
        return runningURL == plannedURL || wrappedApplicationURLs(in: plannedURL, fileManager: fileManager).contains(runningURL)
    }

    private static func wrappedApplicationURLs(in applicationURL: URL, fileManager: FileManager) -> [URL] {
        let wrapperDirectory = applicationURL.appendingPathComponent("Wrapper", isDirectory: true)
        return (try? fileManager.contentsOfDirectory(
            at: wrapperDirectory,
            includingPropertiesForKeys: nil
        ))?
            .filter { $0.pathExtension.lowercased() == "app" }
            .map { $0.standardizedFileURL.resolvingSymlinksInPath() } ?? []
    }
}

public enum DesktopApplicationResolution: Equatable, Sendable {
    case resolved(InstalledDesktopApplication)
    case ambiguous([InstalledDesktopApplication])
    case notFound
}

public enum DesktopApplicationResolver {
    public static func resolve(
        _ requestedName: String,
        in applications: [InstalledDesktopApplication]
    ) -> DesktopApplicationResolution {
        let requested = normalizedName(requestedName)
        guard !requested.isEmpty else { return .notFound }
        let requestsFilename = requestedApplicationFilename(requestedName)
        let matches = applications
            .filter { application in
                let filename = normalizedName(application.applicationURL.deletingPathExtension().lastPathComponent)
                if requestsFilename { return filename == requested }
                return normalizedName(application.name) == requested || filename == requested
            }
            .sorted {
                ($0.bundleIdentifier, $0.applicationURL.path)
                < ($1.bundleIdentifier, $1.applicationURL.path)
            }
        guard !matches.isEmpty else { return .notFound }
        return Set(matches.map(\.bundleIdentifier)).count == 1 ? .resolved(matches[0]) : .ambiguous(matches)
    }

    private static func normalizedName(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.unicodeScalars.last,
              CharacterSet.punctuationCharacters.contains(last) {
            trimmed.unicodeScalars.removeLast()
        }
        if trimmed.lowercased().hasSuffix(".app") {
            trimmed.removeLast(4)
        }
        return trimmed
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func requestedApplicationFilename(_ value: String) -> Bool {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.unicodeScalars.last,
              CharacterSet.punctuationCharacters.contains(last),
              !trimmed.lowercased().hasSuffix(".app") {
            trimmed.unicodeScalars.removeLast()
        }
        return trimmed.lowercased().hasSuffix(".app")
    }
}

public enum DesktopAction: Codable, Equatable, Sendable {
    case type(text: String, expectedFingerprint: String)
    case typeInto(elementID: String, text: String, expectedFingerprint: String)
    case open(url: URL)
    case openFolder(url: URL)
    case activate(bundleIdentifier: String)
    case activateApplication(bundleIdentifier: String, applicationURL: URL)
    case quit(bundleIdentifier: String)
    case scroll(lines: Int, expectedFingerprint: String)
    case press(elementID: String, expectedFingerprint: String)
    case focus(elementID: String, expectedFingerprint: String)
    case select(elementID: String, expectedFingerprint: String)
    case clickAt(elementID: String, expectedFingerprint: String)
    case drag(sourceElementID: String, destinationElementID: String, expectedFingerprint: String)
    case key(DesktopKey, expectedFingerprint: String)

    func activationFingerprint(in mode: ControlExecutionMode) -> String? {
        guard mode == .drive, case let .key(_, fingerprint) = self else { return nil }
        return fingerprint
    }

    /// A syntactically valid, explicit app activation target. Observe the action
    /// before transferring a multi-step command to this target.
    public var validatedNextTargetBundleIdentifier: String? {
        switch self {
        case let .activate(bundleIdentifier), let .activateApplication(bundleIdentifier, _):
            Self.validatedBundleIdentifier(bundleIdentifier)
        case .type, .typeInto, .open, .openFolder, .quit, .scroll, .press, .focus, .select, .clickAt, .drag, .key:
            nil
        }
    }

    public var mayMoveControlTarget: Bool {
        switch self {
        case .open, .openFolder, .activate, .activateApplication:
            true
        case .type, .typeInto, .quit, .scroll, .press, .focus, .select, .clickAt, .drag, .key:
            false
        }
    }

    static func validatedBundleIdentifier(_ candidate: String) -> String? {
        let identifier = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = identifier.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2,
              components.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) else {
            return nil
        }
        return identifier
    }

    public var isDestructive: Bool {
        switch self {
        case .quit:
            return true
        case .press, .clickAt, .drag, .key:
            // AX locators are opaque, and keyboard events may commit or dismiss state. Review both.
            return true
        default:
            return false
        }
    }
}

public enum ControlPlanningSource: String, Codable, Equatable, Sendable {
    case unknown
    case deterministic
    case jev
    case model
}

public enum ControlTryNowPolicy {
    public enum ReadinessIssue: Equatable, Sendable {
        case chooseControl
        case enableDesktopControl
        case accessibilityPermission
    }

    public static let expectedCommand = "open calculator"
    public static let calculatorBundleIdentifier = "com.apple.calculator"

    public static func supportsExecutionMode(_ mode: ControlExecutionMode) -> Bool {
        mode != .background
    }

    public static func acceptsTranscript(_ transcript: String) -> Bool {
        transcript.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ") == expectedCommand
    }

    public static func readinessIssue(
        mode: SaysoMode,
        desktopControlEnabled: Bool,
        accessibilityGranted: Bool
    ) -> ReadinessIssue? {
        guard mode == .control else { return .chooseControl }
        guard desktopControlEnabled else { return .enableDesktopControl }
        guard accessibilityGranted else { return .accessibilityPermission }
        return nil
    }

    public static func candidateApplications(
        from applications: [InstalledDesktopApplication]
    ) -> [InstalledDesktopApplication] {
        applications.filter { $0.bundleIdentifier == calculatorBundleIdentifier }
    }

    public static func canApprove(_ step: ControlPlanStep) -> Bool {
        guard step.planningSource == .jev || step.planningSource == .model else { return false }
        switch step.action {
        case let .activate(bundleIdentifier), let .activateApplication(bundleIdentifier, _):
            return bundleIdentifier == calculatorBundleIdentifier
        case .type, .typeInto, .open, .openFolder, .quit, .scroll, .press, .focus, .select, .clickAt, .drag, .key:
            return false
        }
    }
}

public struct ControlPlanStep: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let action: DesktopAction
    public let confidence: Double
    public let reason: String
    public let planningSource: ControlPlanningSource
    /// AX title captured with a press action. Never recover this from its opaque element ID.
    public let candidateTitle: String?
    public let requiresConfirmation: Bool

    public init(
        id: UUID = UUID(), action: DesktopAction, confidence: Double, reason: String,
        planningSource: ControlPlanningSource = .deterministic,
        candidateTitle: String? = nil,
        requiresConfirmation: Bool = false
    ) {
        self.id = id
        self.action = action
        self.confidence = confidence
        self.reason = reason
        self.planningSource = planningSource
        self.candidateTitle = candidateTitle
        self.requiresConfirmation = requiresConfirmation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        action = try container.decode(DesktopAction.self, forKey: .action)
        confidence = try container.decode(Double.self, forKey: .confidence)
        reason = try container.decode(String.self, forKey: .reason)
        planningSource = try container.decodeIfPresent(ControlPlanningSource.self, forKey: .planningSource) ?? .deterministic
        candidateTitle = try container.decodeIfPresent(String.self, forKey: .candidateTitle)
        requiresConfirmation = try container.decode(Bool.self, forKey: .requiresConfirmation)
    }
}

public enum ControlEffect: String, Codable, Equatable, Sendable {
    case observed
    case alreadySatisfied
    case notObserved
    case unknown
}

public enum ControlExecutionMethod: String, Codable, Equatable, Sendable {
    case unspecified
    case pointerClick
    case pointerDrag
    case pointerDragUnconfirmed
    case accessibilitySelection
    case accessibility
    case accessibilityUnconfirmed
    case pidEvent
    case pidEventUnconfirmed
    case workspace

    var deliveryIsUncertain: Bool {
        self == .accessibilityUnconfirmed || self == .pidEventUnconfirmed || self == .pointerDragUnconfirmed
    }
}

public enum ControlSubmissionPolicy {
    public static func authorizesSubmission(in command: String) -> Bool {
        let words = command.lowercased().split { !$0.isLetter }.map(String.init)
        guard let send = words.firstIndex(of: "send") else { return false }
        if send > 0, ["the", "a", "my", "your"].contains(words[send - 1]) { return false }
        return true
    }
}

public enum ControlCycleCompletion {
    public static func shouldComplete(after action: DesktopAction, effect: ControlEffect, goal: String) -> Bool {
        guard effect == .observed else { return false }
        switch action {
        case .type, .typeInto:
            let words = Set(goal.lowercased().split { !$0.isLetter }.map(String.init))
            guard !ControlSubmissionPolicy.authorizesSubmission(in: goal),
                  !words.isDisjoint(with: ["type", "write", "enter"]) else { return false }
            return words.isDisjoint(with: ["click", "press", "select", "submit", "post", "search"])
        default:
            return false
        }
    }
}

public enum ControlOutcome {
    public static func effect(
        for action: DesktopAction,
        before: DesktopSnapshot,
        after: DesktopSnapshot?,
        externalEffect: ControlEffect = .unknown
    ) -> ControlEffect {
        func changed(_ after: DesktopSnapshot) -> Bool {
            after.fingerprint != before.fingerprint || after.observations != before.observations
        }
        switch action {
        case .type, .typeInto:
            guard let after else { return .unknown }
            return after.focusedValue != before.focusedValue ? .observed : .notObserved
        case .press:
            guard let after else { return .unknown }
            // AXPress success proves dispatch, but many controls change content outside this snapshot.
            return changed(after) ? .observed : .unknown
        case .focus:
            guard let after else { return .unknown }
            return changed(after) ? .observed : .alreadySatisfied
        case .scroll, .clickAt, .drag:
            guard let after else { return .unknown }
            return changed(after) ? .observed : .notObserved
        case .select:
            // The executor reads AXSelected after the action. Selection is intentionally absent from this fingerprint.
            return .unknown
        case .key:
            // Caret moves are absent from DesktopSnapshot.
            return after.map(changed) == true ? .observed : .unknown
        case .open, .openFolder, .activate, .activateApplication, .quit:
            return externalEffect
        }
    }

    public static func result(for action: DesktopAction, effect: ControlEffect) -> String {
        result(for: ControlAuditEntry.ActionKind(action), effect: effect)
    }

    static func result(for action: ControlAuditEntry.ActionKind, effect: ControlEffect) -> String {
        guard effect != .unknown else { return "unknown effect" }
        if effect == .alreadySatisfied {
            switch action {
            case .select, .clickAt:
                return "row already selected"
            default:
                return "target already satisfied"
            }
        }
        let observed = effect == .observed
        switch action {
        case .type, .typeInto:
            return observed ? "observed text change" : "no observed text change"
        case .press, .scroll:
            return observed ? "observed interface change" : "no observed interface change"
        case .focus:
            return observed ? "observed field focus" : "no observed field focus"
        case .select:
            return observed ? "observed row selection" : "no observed row selection"
        case .clickAt:
            return observed ? "observed pointer row action" : "no observed pointer row action"
        case .drag:
            return observed ? "observed drag effect" : "no observed drag effect"
        case .key:
            return observed ? "observed keyboard action" : "no observed keyboard effect"
        case .open:
            return observed ? "observed navigation" : "no observed navigation"
        case .openFolder:
            return observed ? "observed folder open" : "no observed folder open"
        case .activate, .activateApplication:
            return observed ? "observed target active" : "no observed target active"
        case .quit:
            return observed ? "observed process termination" : "no observed process termination"
        }
    }
}

/// What an `open` action can honestly claim from before/after document URLs.
public enum OpenNavigationOutcome: Equatable, Sendable {
    /// Handler app shows the target URL, and did not before the action.
    case navigated
    /// Target URL was already showing, so a new navigation cannot be attributed.
    case alreadyOpen
    /// Target app was already frontmost, but Accessibility exposed no current URL.
    case targetAlreadyActive
    /// Handler app moved to a different URL: a redirect, or something else.
    case differentURL(URL)
    case notObserved

    public var effect: ControlEffect {
        switch self {
        case .navigated: .observed
        case .alreadyOpen, .targetAlreadyActive, .differentURL: .unknown
        case .notObserved: .notObserved
        }
    }

    public var result: String {
        switch self {
        case .navigated: "observed navigation"
        case .alreadyOpen: "target already open, navigation not attributable"
        case .targetAlreadyActive: "target app already active, navigation not attributable"
        case .differentURL: "handler shows a different URL, navigation not attributable, possible redirect"
        case .notObserved: "no observed navigation"
        }
    }
}

public enum ControlExternalEffect {
    public static func isTargetActive(
        observedProcessIdentifier: Int32,
        targetProcessIdentifier: Int32
    ) -> Bool {
        observedProcessIdentifier == targetProcessIdentifier
    }

    public static func isProcessTerminated(
        targetProcessIdentifier: Int32,
        runningProcessIdentifiers: some Sequence<Int32>
    ) -> Bool {
        !runningProcessIdentifiers.contains(targetProcessIdentifier)
    }

    public static func openNavigation(
        targetBundleIdentifier: String,
        targetURL: URL,
        targetWasFrontmost: Bool,
        beforeURL: URL?,
        observedBundleIdentifier: String?,
        observedURL: URL?
    ) -> OpenNavigationOutcome {
        guard targetBundleIdentifier == observedBundleIdentifier else { return .notObserved }
        if targetWasFrontmost, beforeURL == nil { return .targetAlreadyActive }
        guard let observedURL else { return .notObserved }
        if let beforeURL, sameDocument(beforeURL, targetURL) { return .alreadyOpen }
        if sameDocument(observedURL, targetURL) { return .navigated }
        if let beforeURL, sameDocument(observedURL, beforeURL) { return .notObserved }
        return .differentURL(observedURL)
    }

    static func sameDocument(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let target = URLComponents(url: lhs, resolvingAgainstBaseURL: false),
              let observed = URLComponents(url: rhs, resolvingAgainstBaseURL: false) else { return false }
        return target.scheme?.lowercased() == observed.scheme?.lowercased()
            && target.host?.lowercased() == observed.host?.lowercased()
            && normalizedPath(target) == normalizedPath(observed)
            && target.port == observed.port
            && target.percentEncodedQuery == observed.percentEncodedQuery
            && target.fragment == observed.fragment
    }

    private static func normalizedPath(_ components: URLComponents) -> String {
        components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
    }
}

public struct ControlObservationResult<Snapshot: Sendable>: Sendable {
    public let snapshot: Snapshot?
    public let effectObserved: Bool
    public let attempts: Int

    public init(snapshot: Snapshot?, effectObserved: Bool, attempts: Int) {
        self.snapshot = snapshot
        self.effectObserved = effectObserved
        self.attempts = attempts
    }
}

public enum ControlObservation {
    public static func observe<Snapshot: Sendable>(
        maximumAttempts: Int = 8,
        interval: Duration = .milliseconds(125),
        capture: () async -> Snapshot?,
        hasObservedEffect: (Snapshot) -> Bool
    ) async throws -> ControlObservationResult<Snapshot> {
        let attempts = max(1, maximumAttempts)
        var latest: Snapshot?

        for attempt in 1 ... attempts {
            try Task.checkCancellation()
            if let snapshot = await capture() {
                latest = snapshot
                if hasObservedEffect(snapshot) {
                    return .init(snapshot: snapshot, effectObserved: true, attempts: attempt)
                }
            }
            if attempt < attempts, (interval > .zero) {
                try await Task.sleep(for: interval)
            }
        }
        return .init(snapshot: latest, effectObserved: false, attempts: attempts)
    }
}

public struct CalculatorControlTask: Equatable, Sendable {
    public let commands: [String]
    public let expectedResult: String

    public init(commands: [String], expectedResult: String) {
        self.commands = commands
        self.expectedResult = expectedResult
    }

    public func resultIsVisible(in observations: [String]) -> Bool {
        observations.contains { observation in
            String(observation.filter { $0.isNumber || $0 == "-" }) == expectedResult
        }
    }
}

public enum ControlPlanner {
    private static func planDrag(_ operands: String, in snapshot: DesktopSnapshot) throws -> ControlPlanStep {
        let titles = operands.lowercased().components(separatedBy: " to ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard titles.count == 2, titles.allSatisfy({ !$0.isEmpty }) else {
            throw SaysoError.invalidAction("Use 'drag source title to destination title'.")
        }
        func resolve(_ title: String) throws -> DesktopElement {
            let matches = snapshot.elements.filter {
                $0.supportsPointerClick && $0.title.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
            guard matches.count == 1, let element = matches.first else {
                throw SaysoError.invalidAction("Drag endpoints need unique visible row titles.")
            }
            return element
        }
        let source = try resolve(titles[0])
        let destination = try resolve(titles[1])
        guard source.id != destination.id else {
            throw SaysoError.invalidAction("Drag endpoints must be different rows.")
        }
        return .init(
            action: .drag(sourceElementID: source.id, destinationElementID: destination.id, expectedFingerprint: snapshot.fingerprint),
            confidence: 0.85,
            reason: "Drag \(source.title) to \(destination.title) (interruption may select the source)",
            requiresConfirmation: true
        )
    }

    public static func commands(
        from command: String,
        maximumSteps: Int = ControlSessionLimits().maxActions
    ) throws -> [String] {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SaysoError.invalidAction("Say a control command.") }
        if trimmed.lowercased().hasPrefix("type ") { return [trimmed] }
        if let calculation = calculatorTask(from: trimmed) {
            guard calculation.commands.count <= max(1, maximumSteps) else {
                throw SaysoError.invalidAction("Control supports at most \(max(1, maximumSteps)) steps per command.")
            }
            return calculation.commands
        }
        let normalized = trimmed.lowercased()
        guard !normalized.hasPrefix("then "), !normalized.hasSuffix(" then") else {
            throw SaysoError.invalidAction("Separate control steps with a command on both sides of 'then'.")
        }
        var commands: [String] = []
        var remaining = trimmed[...]
        while let separator = remaining.range(of: " then ", options: .caseInsensitive) {
            let current = remaining[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !current.isEmpty else {
                throw SaysoError.invalidAction("Separate control steps with a command on both sides of 'then'.")
            }
            commands.append(current)
            remaining = remaining[separator.upperBound...]
            if remaining.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("type ") {
                break
            }
        }
        let tail = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tail.isEmpty else {
            throw SaysoError.invalidAction("Separate control steps with a command on both sides of 'then'.")
        }
        commands.append(tail)
        guard commands.allSatisfy({ !$0.isEmpty }) else {
            throw SaysoError.invalidAction("Separate control steps with a command on both sides of 'then'.")
        }
        guard commands.count <= max(1, maximumSteps) else {
            throw SaysoError.invalidAction("Control supports at most \(max(1, maximumSteps)) steps per command.")
        }
        return commands
    }

    public static func calculatorTask(from command: String) -> CalculatorControlTask? {
        let normalized = command
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
        let prefixes = ["open calculator and find ", "open calculator and calculate "]
        guard let prefix = prefixes.first(where: normalized.hasPrefix) else { return nil }
        let expression = String(normalized.dropFirst(prefix.count))
        let separators = [" times ", " multiplied by ", " x ", "×"]
        guard let separator = separators.compactMap({ expression.range(of: $0) }).min(by: {
            $0.lowerBound < $1.lowerBound
        }) else { return nil }
        guard let left = calculatorDigits(String(expression[..<separator.lowerBound])),
              let right = calculatorDigits(String(expression[separator.upperBound...])) else { return nil }
        guard let leftValue = Int(left), let rightValue = Int(right) else { return nil }
        let product = leftValue.multipliedReportingOverflow(by: rightValue)
        guard !product.overflow else { return nil }
        let commands = ["open Calculator"]
            + left.map { "click \($0)" }
            + ["click Multiply"]
            + right.map { "click \($0)" }
            + ["click Equals"]
        return CalculatorControlTask(commands: commands, expectedResult: String(product.partialValue))
    }

    private static func calculatorDigits(_ operand: String) -> String? {
        let trimmed = operand.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber), Int(trimmed) != nil { return trimmed }
        guard !trimmed.contains(" ") else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.numberStyle = .spellOut
        guard let number = formatter.number(from: trimmed),
              number.doubleValue >= 0,
              number.doubleValue == Double(number.intValue) else { return nil }
        return String(number.intValue)
    }

    enum ExactClickError: Error, Equatable {
        case noMatch
        case staticLabelOnly
        case ambiguousPress
        case ambiguousPointer
        case unsupported
    }

    static func exactClickAction(named title: String, in snapshot: DesktopSnapshot) throws -> DesktopAction {
        let matches = snapshot.elements.filter {
            $0.title.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        guard !matches.isEmpty else { throw ExactClickError.noMatch }
        let presses = matches.filter(\.supportsPress)
        guard presses.count <= 1 else { throw ExactClickError.ambiguousPress }
        if let button = presses.first {
            return .press(elementID: button.id, expectedFingerprint: snapshot.fingerprint)
        }
        let pointers = matches.filter(\.supportsPointerClick)
        guard pointers.count <= 1 else { throw ExactClickError.ambiguousPointer }
        guard let row = pointers.first else {
            let isStaticLabel = matches.allSatisfy {
                $0.role == "AXStaticText" && !$0.supportsPress && !$0.supportsFocus && !$0.supportsSelection
            }
            throw isStaticLabel ? ExactClickError.staticLabelOnly : ExactClickError.unsupported
        }
        return .clickAt(elementID: row.id, expectedFingerprint: snapshot.fingerprint)
    }

    public static func plan(
        command: String,
        snapshot: DesktopSnapshot,
        installedApplications: [InstalledDesktopApplication]? = nil
    ) throws -> ControlPlanStep {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.lowercased()
        if normalized.hasPrefix("scroll ") {
            let words = normalized.split(separator: " ")
            if words.count == 4, (words[3] == "line" || words[3] == "lines") {
                guard let count = Int(words[2]), (1 ... 100).contains(count), words[1] == "up" || words[1] == "down" else {
                    throw SaysoError.invalidAction("Scroll counts must be 1 to 100 lines.")
                }
                let lines = words[1] == "up" ? count : -count
                return .init(
                    action: .scroll(lines: lines, expectedFingerprint: snapshot.fingerprint),
                    confidence: 0.90,
                    reason: "Exact scroll command"
                )
            }
        }
        if normalized == "scroll down" || normalized == "scroll down a bit" {
            return .init(action: .scroll(lines: -6, expectedFingerprint: snapshot.fingerprint), confidence: 0.90, reason: "Exact scroll command")
        }
        if normalized == "scroll up" || normalized == "scroll up a bit" {
            return .init(action: .scroll(lines: 6, expectedFingerprint: snapshot.fingerprint), confidence: 0.90, reason: "Exact scroll command")
        }
        if normalized == "go back" {
            return .init(
                action: .key(.goBack, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Go back",
                requiresConfirmation: true
            )
        }
        if normalized == "go forward" {
            return .init(
                action: .key(.goForward, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Go forward",
                requiresConfirmation: true
            )
        }
        if normalized == "next tab" {
            return .init(
                action: .key(.nextTab, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Next tab",
                requiresConfirmation: true
            )
        }
        if normalized == "previous tab" {
            return .init(
                action: .key(.previousTab, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Previous tab",
                requiresConfirmation: true
            )
        }
        if normalized == "undo" {
            return .init(
                action: .key(.undo, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Undo",
                requiresConfirmation: true
            )
        }
        if normalized == "redo" {
            return .init(
                action: .key(.redo, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Redo",
                requiresConfirmation: true
            )
        }
        if normalized == "close window" {
            return .init(
                action: .key(.closeWindow, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Close window",
                requiresConfirmation: true
            )
        }
        if normalized.hasPrefix("drag ") {
            return try planDrag(String(trimmed.dropFirst(5)), in: snapshot)
        }
        if normalized.hasPrefix("type ") {
            let text = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { throw SaysoError.invalidAction("Say what to type after 'type'.") }
            return .init(action: .type(text: text, expectedFingerprint: snapshot.fingerprint), confidence: 0.90, reason: "Exact type command")
        }
        if normalized.hasPrefix("press ") {
            let keyName = String(trimmed.dropFirst(6))
            guard let key = DesktopKey.parse(keyName) else {
                throw SaysoError.invalidAction("Press supports: tab, arrows, space, return, or escape.")
            }
            return .init(
                action: .key(key, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Press \(key.rawValue)",
                requiresConfirmation: true
            )
        }
        if normalized.hasPrefix("open ") {
            let target = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else {
                throw SaysoError.invalidAction("Say an http address or exact installed application name after 'open'.")
            }
            if target.lowercased() == "folder" {
                throw SaysoError.invalidAction("Open folder requires a path.")
            }
            if target.lowercased().hasPrefix("folder ") {
                return try folderOpenPlan(
                    path: String(target.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                )
            }
            if let url = httpURL(target) {
                return .init(action: .open(url: url), confidence: 0.80, reason: "Explicit web address")
            }
            let applications = installedApplications ?? InstalledDesktopApplication.available()
            if case .notFound = DesktopApplicationResolver.resolve(target, in: applications), looksLikeUnsupportedWebAddress(target) {
                throw SaysoError.invalidAction("Open web addresses must include http:// or https://.")
            }
            return try namedApplicationPlan(
                requestedName: target,
                applications: applications
            )
        }
        if normalized.hasPrefix("switch to ") {
            let target = String(trimmed.dropFirst(10)).trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else {
                throw SaysoError.invalidAction("Say an exact installed application name after 'switch to'.")
            }
            return try namedApplicationPlan(
                requestedName: target,
                applications: installedApplications ?? InstalledDesktopApplication.available()
            )
        }
        if normalized.hasPrefix("click ") {
            let title = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            let action: DesktopAction
            do {
                action = try exactClickAction(named: title, in: snapshot)
            } catch ExactClickError.ambiguousPress {
                throw SaysoError.invalidAction("Click commands need one visible control with an exact title.")
            } catch ExactClickError.noMatch {
                throw SaysoError.invalidAction("Click commands need one visible control with an exact title.")
            } catch {
                throw SaysoError.invalidAction("Click commands need one visible selectable row with an exact title.")
            }
            let reason: String
            let id: String
            switch action {
            case let .press(elementID, _): (reason, id) = ("Exact visible control", elementID)
            case let .clickAt(elementID, _): (reason, id) = ("Exact visible row", elementID)
            default: throw SaysoError.invalidAction("Expected a visible click target.")
            }
            return .init(action: action, confidence: 0.85, reason: reason,
                         candidateTitle: snapshot.elements.first { $0.id == id }?.title)
        }
        if normalized.hasPrefix("select ") {
            let title = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            let matches = snapshot.elements.filter {
                $0.supportsSelection
                    && $0.title.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
            guard matches.count == 1, let element = matches.first else {
                throw SaysoError.invalidAction("Select commands need one visible selectable row with an exact title.")
            }
            return .init(
                action: .select(elementID: element.id, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Exact visible row",
                candidateTitle: element.title
            )
        }
        if normalized.hasPrefix("focus ") {
            let title = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            let matches = snapshot.elements.filter {
                $0.supportsFocus
                    && $0.title.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
            guard matches.count == 1, let element = matches.first else {
                throw SaysoError.invalidAction("Focus commands need one visible focusable field with an exact title.")
            }
            return .init(
                action: .focus(elementID: element.id, expectedFingerprint: snapshot.fingerprint),
                confidence: 0.85,
                reason: "Exact visible field"
            )
        }
        if normalized.hasPrefix("activate "), let identifier = bundleIdentifier(from: trimmed, prefix: 9) {
            return .init(action: .activate(bundleIdentifier: identifier), confidence: 0.80, reason: "Exact bundle identifier")
        }
        if normalized.hasPrefix("quit ") {
            let target = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else {
                throw SaysoError.invalidAction("Say an exact installed application name or bundle identifier after 'quit'.")
            }
            if let identifier = bundleIdentifier(from: trimmed, prefix: 5) {
                return .init(action: .quit(bundleIdentifier: identifier), confidence: 0.70, reason: "Exact bundle identifier")
            }
            return try namedApplicationQuitPlan(
                requestedName: target,
                applications: installedApplications ?? InstalledDesktopApplication.available()
            )
        }
        throw SaysoError.invalidAction("Control supports: type, press key, undo or redo, close window, go back or forward, next or previous tab, click, focus, or select an exact visible title, scroll, open an https URL, exact installed app, or explicit folder path, switch to an installed app, activate bundle ID, or quit an installed app.")
    }

    public static func requiresInstalledApplicationCatalog(for command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.lowercased()
        if normalized.hasPrefix("open ") {
            let target = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if target.lowercased().hasPrefix("folder ") { return false }
            return !target.isEmpty && httpURL(target) == nil && !target.contains("://")
        }
        if normalized.hasPrefix("switch to ") {
            return !String(trimmed.dropFirst(10)).trimmingCharacters(in: .whitespaces).isEmpty
        }
        if normalized.hasPrefix("quit ") {
            let target = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            return !target.isEmpty && bundleIdentifier(from: trimmed, prefix: 5) == nil
        }
        return false
    }

    private static func namedApplicationPlan(
        requestedName: String,
        applications: [InstalledDesktopApplication]
    ) throws -> ControlPlanStep {
        switch DesktopApplicationResolver.resolve(requestedName, in: applications) {
        case let .resolved(application):
            return .init(
                action: .activateApplication(
                    bundleIdentifier: application.bundleIdentifier,
                    applicationURL: application.applicationURL
                ),
                confidence: 0.85,
                reason: "Launch \(application.name) at \(application.applicationURL.path)",
                requiresConfirmation: true
            )
        case .notFound:
            throw SaysoError.invalidAction("No installed application exactly named '\(requestedName)'.")
        case let .ambiguous(applications):
            let filenames = Set(applications.map { $0.applicationURL.lastPathComponent })
                .sorted()
                .joined(separator: " or ")
            throw SaysoError.invalidAction("More than one installed application is named '\(requestedName)'. Say an exact unique .app filename: \(filenames), or remove a duplicate.")
        }
    }

    private static func folderOpenPlan(path: String) throws -> ControlPlanStep {
        guard path.hasPrefix("/") || path.hasPrefix("~") else {
            throw SaysoError.invalidAction("Open folder requires an absolute path or ~/ path.")
        }
        let folderURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SaysoError.invalidAction("No folder exists at '\(path)'.")
        }
        guard let resourceValues = try? folderURL.resourceValues(forKeys: [.isPackageKey]), resourceValues.isPackage != true else {
            throw SaysoError.invalidAction("Open folder does not launch app or package bundles.")
        }
        return .init(
            action: .openFolder(url: folderURL), confidence: 0.85,
            reason: "Explicit folder path", planningSource: .deterministic
        )
    }

    private static func namedApplicationQuitPlan(
        requestedName: String,
        applications: [InstalledDesktopApplication]
    ) throws -> ControlPlanStep {
        switch DesktopApplicationResolver.resolve(requestedName, in: applications) {
        case let .resolved(application):
            return .init(
                action: .quit(bundleIdentifier: application.bundleIdentifier),
                confidence: 0.70,
                reason: "Quit \(application.name)",
                requiresConfirmation: true
            )
        case .notFound:
            throw SaysoError.invalidAction("No installed application exactly named '\(requestedName)'.")
        case let .ambiguous(applications):
            let filenames = Set(applications.map { $0.applicationURL.lastPathComponent })
                .sorted()
                .joined(separator: " or ")
            throw SaysoError.invalidAction("More than one installed application is named '\(requestedName)'. Say an exact unique .app filename: \(filenames), or remove a duplicate.")
        }
    }

    private static func httpURL(_ value: String) -> URL? {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else { return nil }
        return url
    }

    private static func looksLikeUnsupportedWebAddress(_ value: String) -> Bool {
        if URL(string: value)?.scheme != nil { return true }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.contains(where: \.isWhitespace)
            && trimmed.contains(".")
            && !trimmed.lowercased().hasSuffix(".app")
    }

    private static func bundleIdentifier(from command: String, prefix: Int) -> String? {
        DesktopAction.validatedBundleIdentifier(String(command.dropFirst(prefix)))
    }
}

public actor ControlAuditStore {
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public init(fileManager: FileManager = .default) {
        let root = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SaysoNotch", isDirectory: true)
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        fileURL = root.appendingPathComponent("control-audit.json")
    }

    public func entries() -> [ControlAuditEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([ControlAuditEntry].self, from: data)) ?? []
    }

    public func append(_ entry: ControlAuditEntry) {
        var values = entries()
        values.insert(entry, at: 0)
        if values.count > 500 { values.removeLast(values.count - 500) }
        guard let data = try? JSONEncoder().encode(values) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

public final class AXDesktopController: @unchecked Sendable {
    private let candidateCapture = AXCandidateCapture()
    private static let observationAttempts = 8
    private static let observationInterval = Duration.milliseconds(125)

    public init() {}

    public func capture(application targetApplication: NSRunningApplication? = nil) throws -> DesktopSnapshot {
        guard AXIsProcessTrusted() else { throw SaysoError.permissionDenied("Accessibility") }
        guard let app = targetApplication ?? NSWorkspace.shared.frontmostApplication else {
            throw SaysoError.unavailable("Frontmost application")
        }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        let focused = copyElement(kAXFocusedUIElementAttribute as CFString, from: application)
        let window = copyElement(kAXFocusedWindowAttribute as CFString, from: application)
        let focusedRole = focused.flatMap { copyAttribute(kAXRoleAttribute as CFString, from: $0) as? String } ?? ""
        let focusedSubrole = focused.flatMap { copyAttribute(kAXSubroleAttribute as CFString, from: $0) as? String } ?? ""
        let isProtected = AXCandidateCapturePolicy.isProtected(role: focusedRole, subrole: focusedSubrole)
        let focusedValue = isProtected ? "" : (focused.flatMap { copyAttribute(kAXValueAttribute as CFString, from: $0) as? String } ?? "")
        let candidateSnapshot = try candidateCapture.capture(application: app)
        return DesktopSnapshot(
            processIdentifier: app.processIdentifier,
            applicationName: app.localizedName ?? "Unknown",
            windowTitle: window.flatMap { copyAttribute(kAXTitleAttribute as CFString, from: $0) as? String } ?? "",
            focusedRole: focusedRole,
            focusedValue: AXCandidateCapturePolicy.focusedValue(
                focusedValue,
                role: focusedRole,
                subrole: focusedSubrole
            ),
            isProtected: isProtected,
            observations: candidateSnapshot.observations,
            elements: candidateSnapshot.candidates.filter {
                $0.state.isTargetable || $0.state.isSelectable || $0.state.isSelectionTarget
            }.map {
                DesktopElement(
                    id: $0.id.rawValue,
                    role: $0.role,
                    title: $0.title,
                    supportsPress: $0.state.supportsPress,
                    supportsFocus: $0.state.supportsFocus,
                    supportsSelection: $0.state.supportsSelection,
                    supportsPointerClick: $0.state.supportsPointerClick
                )
            },
            focusedTitle: isProtected ? nil : focused.map { candidateCapture.title(for: $0) }
        )
    }

    @MainActor
    public func execute(
        _ step: ControlPlanStep,
        approved: Bool = false,
        targetApplication: NSRunningApplication? = nil,
        audit: ControlAuditStore? = nil,
        checkDispatch: ControlRunEngine.DispatchCheck = { try Task.checkCancellation() },
        checkPointerInput: ControlRunEngine.DispatchCheck? = nil,
        mode: ControlExecutionMode
    ) async throws -> ControlAuditEntry {
        try checkDispatch()
        guard mode.allowsDispatch(for: step.action) else {
            throw SaysoError.invalidAction("Action unavailable in \(mode.title) mode.")
        }
        if mode == .background, targetApplication?.isTerminated != false {
            throw SaysoError.staleTarget
        }
        func assess(_ snapshot: DesktopSnapshot?, bundleIdentifier: String?, checkReview: Bool) async throws -> ControlSafetyDecision {
            let decision = ControlPolicy.evaluate(step, snapshot: snapshot, bundleIdentifier: bundleIdentifier, mode: mode)
            if let error = decision.refusal(approved: approved || !checkReview) {
                await audit?.append(.init(step: step, decision: decision))
                try checkDispatch()
                throw error
            }
            return decision
        }

        let target = targetApplication ?? NSWorkspace.shared.frontmostApplication
        _ = try await assess(nil, bundleIdentifier: target?.bundleIdentifier, checkReview: false)
        guard let target else { throw SaysoError.unavailable("Frontmost application") }
        let virtualKey: CGKeyCode?
        if case let .key(key, _) = step.action {
            virtualKey = await key.resolvedVirtualKey()
        } else {
            virtualKey = nil
        }
        let bundleIdentifier = target.bundleIdentifier
        let before = try await Self.prepareForDispatch(checkDispatch: checkDispatch) {
            try await captureForDispatch(application: target)
        }
        let decision = try await assess(before, bundleIdentifier: bundleIdentifier, checkReview: true)
        try checkDispatch()
        @MainActor func revalidate(_ fingerprint: String) throws {
            try checkDispatch()
            guard !target.isTerminated, before.fingerprint == fingerprint else { throw SaysoError.staleTarget }
            _ = try verify(before, targetApplication: target)
            try checkDispatch()
        }

        @MainActor func revalidateAfterFocusChange() throws {
            try checkDispatch()
            guard !target.isTerminated else { throw SaysoError.staleTarget }
            let current = try capture(application: target)
            try current.verifySameInteractionSurface(as: before)
            try checkDispatch()
        }

        if let fingerprint = step.action.activationFingerprint(in: mode) {
            try revalidate(fingerprint)
            try await Self.prepareForDispatch(checkDispatch: checkDispatch) {
                try await activateInteractionTarget(
                    processIdentifier: before.processIdentifier, applicationName: before.applicationName,
                    checkDispatch: checkDispatch
                )
            }
            try revalidate(fingerprint)
        }
        try checkDispatch()
        guard !target.isTerminated else { throw SaysoError.staleTarget }
        do {
            return try await dispatch(
                step, approved: approved, target: target, mode: mode, before: before, decision: decision, virtualKey: virtualKey,
                revalidate: revalidate, revalidateAfterFocusChange: revalidateAfterFocusChange,
                checkDispatch: checkDispatch, checkPointerInput: checkPointerInput
            )
        } catch let interruption as ControlRunEngine.DispatchInterrupted {
            throw interruption
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await audit?.append(.init(step: step, decision: decision, dispatchFailed: true))
            throw error
        }
    }

    // A stale preflight result must not outrank takeover. Writes stay outside this boundary.
    @MainActor
    static func prepareForDispatch<Result: Sendable>(
        checkDispatch: ControlRunEngine.DispatchCheck, _ prepare: @MainActor () async throws -> Result
    ) async throws -> Result {
        try checkDispatch()
        let result: Result
        do {
            result = try await prepare()
        } catch {
            try checkDispatch()
            throw error
        }
        try checkDispatch()
        return result
    }

    @MainActor
    private func dispatch(
        _ step: ControlPlanStep, approved: Bool, target: NSRunningApplication, mode: ControlExecutionMode,
        before: DesktopSnapshot, decision: ControlSafetyDecision, virtualKey: CGKeyCode?,
        revalidate: @MainActor (String) throws -> Void,
        revalidateAfterFocusChange: @MainActor () throws -> Void,
        checkDispatch: ControlRunEngine.DispatchCheck, checkPointerInput: ControlRunEngine.DispatchCheck?
    ) async throws -> ControlAuditEntry {
        var targetProcessIdentifier: Int32?
        var openTargetBundleIdentifier: String?
        var openTargetWasFrontmost = false
        var openBeforeURL: URL?
        var directObservation: ActionObservation?
        var executionMethod: ControlExecutionMethod = .unspecified

        @MainActor func type(_ text: String, into element: DesktopElement?, fingerprint: String) async throws {
            let (method, effect) = try await candidateCapture.routeText(
                text, element: element, application: target,
                expectedRole: element?.role ?? before.focusedRole,
                expectedTitle: element?.title ?? before.focusedTitle, mode: mode,
                revalidate: { try revalidate(fingerprint) }, checkDispatch: checkDispatch,
                prepareDriveFocus: {
                    try revalidate(fingerprint)
                    try await Self.prepareForDispatch(checkDispatch: checkDispatch) {
                        try await activateInteractionTarget(
                            processIdentifier: before.processIdentifier, applicationName: before.applicationName,
                            checkDispatch: checkDispatch
                        )
                    }
                },
                revalidateAfterFocus: revalidateAfterFocusChange
            )
            executionMethod = method
            let after = Task.isCancelled ? nil : try? capture(application: target)
            directObservation = .init(snapshot: after, action: step.action, effect: effect)
        }

        try checkDispatch()
        switch step.action {
        case let .type(text, fingerprint):
            try await type(text, into: nil, fingerprint: fingerprint)
        case let .typeInto(id, text, fingerprint):
            guard let element = before.elements.first(where: { $0.id == id }) else { throw SaysoError.staleTarget }
            try await type(text, into: element, fingerprint: fingerprint)
        case let .open(url):
            guard let targetApplicationURL = NSWorkspace.shared.urlForApplication(toOpen: url),
                  let targetBundleIdentifier = Bundle(url: targetApplicationURL)?.bundleIdentifier else {
                throw SaysoError.unavailable("Application for \(url.host ?? url.absoluteString)")
            }
            if let frontmost = NSWorkspace.shared.frontmostApplication,
               frontmost.bundleIdentifier == targetBundleIdentifier {
                openTargetWasFrontmost = true
                openBeforeURL = documentURL(in: frontmost)
            }
            guard NSWorkspace.shared.open(url) else {
                throw SaysoError.unavailable("Open \(url.host ?? url.absoluteString)")
            }
            executionMethod = .workspace
            openTargetBundleIdentifier = targetBundleIdentifier
        case let .openFolder(url):
            let folderURL = url.standardizedFileURL.resolvingSymlinksInPath()
            let resourceValues = try? folderURL.resourceValues(forKeys: [.isPackageKey])
            var isDirectory = ObjCBool(false)
            guard folderURL.isFileURL,
                  FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  let resourceValues,
                  resourceValues.isPackage != true,
                  NSWorkspace.shared.open(folderURL) else {
                throw SaysoError.unavailable("Open folder")
            }
        case let .activate(bundleIdentifier):
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
                throw SaysoError.unavailable(bundleIdentifier)
            }
            targetProcessIdentifier = app.processIdentifier
            guard await activate(app) else { throw SaysoError.unavailable("Activate application") }
            executionMethod = .workspace
        case let .activateApplication(bundleIdentifier, applicationURL):
            let standardizedURL = applicationURL.standardizedFileURL.resolvingSymlinksInPath()
            guard InstalledDesktopApplication.validatesLaunchTarget(
                bundleIdentifier: bundleIdentifier,
                applicationURL: standardizedURL
            ) else {
                throw SaysoError.unavailable("Installed application changed")
            }
            let app: NSRunningApplication
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
                .first(where: {
                    InstalledDesktopApplication.matchesRunningApplication(
                        bundleURL: $0.bundleURL,
                        plannedApplicationURL: standardizedURL
                    )
                }) {
                app = running
                guard await activate(running) else { throw SaysoError.unavailable("Activate application") }
            } else {
                app = try await launchApplication(at: standardizedURL)
            }
            targetProcessIdentifier = app.processIdentifier
            executionMethod = .workspace
        case let .quit(bundleIdentifier):
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
                throw SaysoError.unavailable(bundleIdentifier)
            }
            targetProcessIdentifier = app.processIdentifier
            app.terminate()
        case let .scroll(lines, fingerprint):
            try revalidate(fingerprint)
            guard (-100...100).contains(lines), lines != 0 else {
                throw SaysoError.invalidAction("Scroll counts must be 1 to 100 lines.")
            }
            let axDelivery = try await candidateCapture.scrollWithAX(
                lines: lines, application: target, revalidate: { try revalidate(fingerprint) }, checkDispatch: checkDispatch
            )
            if axDelivery != .unsupported {
                executionMethod = axDelivery == .uncertain ? .accessibilityUnconfirmed : .accessibility
                if axDelivery == .uncertain {
                    directObservation = .init(snapshot: nil, action: step.action, effect: .unknown)
                }
                break
            }
            let point = try candidateCapture.scrollPoint(application: target)
            guard let count = Int32(exactly: lines), count != 0,
                  let window = ControlActionEvents.window(ownedBy: target.processIdentifier, containing: [point]),
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: count, wheel2: 0, wheel3: 0) else {
                throw SaysoError.unavailable("Targeted scroll")
            }
            event.location = point
            event.flags = []
            try ControlActionEvents.verifyCanPost()
            try revalidate(fingerprint)
            guard try candidateCapture.scrollPoint(application: target) == point,
                  ControlActionEvents.window(ownedBy: target.processIdentifier, containing: [point]) == window else {
                throw SaysoError.staleTarget
            }
            try checkDispatch()
            ControlActionEvents.post(event, to: .process(target.processIdentifier, window: window))
            executionMethod = .pidEvent
        case let .press(elementID, fingerprint):
            try revalidate(fingerprint)
            guard let element = before.elements.first(where: { $0.id == elementID }) else { throw SaysoError.staleTarget }
            if try candidateCapture.performPress(candidateID: .init(rawValue: elementID), application: target, expectedTitle: element.title) {
                executionMethod = .accessibility
            } else {
                executionMethod = .accessibilityUnconfirmed
                directObservation = .init(snapshot: nil, action: step.action, effect: .unknown)
            }
        case let .focus(elementID, fingerprint):
            try revalidate(fingerprint)
            guard let element = before.elements.first(where: { $0.id == elementID }) else { throw SaysoError.staleTarget }
            try candidateCapture.focus(candidateID: .init(rawValue: elementID), application: target, expectedTitle: element.title)
            executionMethod = .accessibility
        case let .select(elementID, fingerprint):
            try revalidate(fingerprint)
            guard let element = before.elements.first(where: { $0.id == elementID }) else { throw SaysoError.staleTarget }
            let changed = try candidateCapture.select(candidateID: .init(rawValue: elementID), application: target, expectedTitle: element.title)
            executionMethod = .accessibilitySelection
            directObservation = .init(
                snapshot: try? capture(application: target),
                action: step.action,
                effect: changed ? .observed : .alreadySatisfied
            )
        case let .clickAt(elementID, fingerprint):
            guard let element = before.elements.first(where: { $0.id == elementID }) else { throw SaysoError.staleTarget }
            let (method, effect) = try await candidateCapture.routeClick(
                .init(rawValue: elementID), application: target, expectedTitle: element.title,
                mode: mode, approved: approved, checkPointerInput: checkPointerInput
            ) {
                try revalidate(fingerprint)
            }
            executionMethod = method
            if effect != .unknown {
                directObservation = .init(snapshot: try? capture(application: target), action: step.action, effect: effect)
            }
        case let .drag(source, destination, fingerprint):
            let completed = try await candidateCapture.routeDrag(
                source: .init(rawValue: source), destination: .init(rawValue: destination), application: target,
                mode: mode, approved: approved, checkPointerInput: checkPointerInput,
                beforeDown: { try revalidate(fingerprint) }, afterDown: revalidateAfterFocusChange
            )
            executionMethod = completed ? .pointerDrag : .pointerDragUnconfirmed
            if !completed { directObservation = .init(snapshot: nil, action: step.action, effect: .unknown) }
        case let .key(key, fingerprint):
            guard let virtualKey else { throw SaysoError.staleTarget }
            let (down, up) = try ControlActionEvents.key(virtualKey, flags: key.modifierFlags)
            try ControlActionEvents.verifyCanPost()
            try revalidate(fingerprint)
            if mode == .drive, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
                throw SaysoError.staleTarget
            }
            let destination = ControlActionEvents.Destination.process(target.processIdentifier, window: nil)
            ControlActionEvents.post(down, to: destination)
            ControlActionEvents.post(up, to: destination)
            executionMethod = .pidEvent
        }

        // Dispatch already happened. Cancellation during observation still leaves an audit entry.
        let observation: ActionObservation
        if let directObservation {
            observation = directObservation
        } else {
            do {
                observation = try await observeEffect(
                    for: step.action,
                    before: before,
                    targetApplication: target,
                    targetProcessIdentifier: targetProcessIdentifier,
                    openTargetBundleIdentifier: openTargetBundleIdentifier,
                    openTargetWasFrontmost: openTargetWasFrontmost,
                    openBeforeURL: openBeforeURL
                )
            } catch is CancellationError {
                observation = .init(snapshot: nil, action: step.action, effect: .unknown)
            }
        }
        return ControlAuditEntry(
            step: step,
            effect: observation.effect,
            executionMethod: executionMethod,
            decision: decision,
            result: observation.result
        )
    }

    // Keep potentially blocking AX reads off the input monitor's run loop.
    private func captureForDispatch(application: NSRunningApplication?) async throws -> DesktopSnapshot {
        try capture(application: application)
    }

    public func verify(
        _ snapshot: DesktopSnapshot,
        targetApplication: NSRunningApplication? = nil
    ) throws -> DesktopSnapshot {
        let current = try capture(application: targetApplication)
        guard !current.isProtected else { throw SaysoError.protectedTarget }
        guard current.fingerprint == snapshot.fingerprint else { throw SaysoError.staleTarget }
        return current
    }

    public func requireUnresolvedVisualTarget(_ label: String, binding: ControlWindowBinding) throws {
        let pid = binding.processIdentifier
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.bundleIdentifier == binding.bundleIdentifier,
              TextOutputTargetIdentity.processStartTime(of: pid) == binding.processStart else {
            throw ControlVisionError.staleReview
        }
        let snapshot = try capture(application: app)
        guard !snapshot.isProtected else { throw SaysoError.protectedTarget }
        do {
            _ = try ControlPlanner.exactClickAction(named: label, in: snapshot)
        } catch ControlPlanner.ExactClickError.noMatch, ControlPlanner.ExactClickError.staticLabelOnly {
            return
        } catch {
            throw ControlVisionError.accessibilityTargetUnresolved
        }
        throw ControlVisionError.accessibilityTargetAvailable
    }

    static func deliverToVerifiedFocus<Result>(
        role: String, title: String, expectedRole: String, expectedTitle: String?, deliver: () throws -> Result
    ) throws -> Result {
        guard role == expectedRole, title == (expectedTitle ?? "") else { throw SaysoError.staleTarget }
        return try deliver()
    }

    @MainActor
    private func activateInteractionTarget(
        processIdentifier: Int32,
        applicationName: String,
        checkDispatch: ControlRunEngine.DispatchCheck
    ) async throws {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier { return }
        guard let target = NSRunningApplication(processIdentifier: processIdentifier), !target.isTerminated else {
            throw SaysoError.staleTarget
        }
        try checkDispatch()
        let activated = await activate(target)
        try checkDispatch()
        guard activated else {
            throw SaysoError.unavailable("Activate \(applicationName)")
        }
        guard try await observesActivation(of: processIdentifier) else {
            throw SaysoError.unavailable("Activate \(applicationName)")
        }
    }

    private func observesActivation(of processIdentifier: Int32) async throws -> Bool {
        let observation = try await ControlObservation.observe(
            maximumAttempts: Self.observationAttempts,
            interval: Self.observationInterval,
            capture: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            hasObservedEffect: { $0 == processIdentifier }
        )
        return observation.effectObserved
    }

    /// Cooperative activation ignores `NSRunningApplication.activate()` from an inactive regular app such as Sayso.
    /// Launch Services activation is honoured, and it reopens a window for a running app that has none.
    @MainActor
    private func activate(_ app: NSRunningApplication) async -> Bool {
        guard !app.isTerminated else { return false }
        guard let bundleURL = InstalledDesktopApplication.activationBundleURL(
            bundleURL: app.bundleURL,
            bundleIdentifier: app.bundleIdentifier
        ) else { return app.activate() }
        return (try? await launchApplication(at: bundleURL))?.processIdentifier == app.processIdentifier
    }

    @MainActor
    private func launchApplication(at applicationURL: URL) async throws -> NSRunningApplication {
        try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.openApplication(
                at: applicationURL,
                configuration: .init()
            ) { application, error in
                if let application {
                    continuation.resume(returning: application)
                } else {
                    continuation.resume(throwing: error ?? SaysoError.unavailable(applicationURL.lastPathComponent))
                }
            }
        }
    }

    private struct ActionObservation {
        let snapshot: DesktopSnapshot?
        let effect: ControlEffect
        let result: String

        init(snapshot: DesktopSnapshot?, action: DesktopAction, effect: ControlEffect) {
            self.snapshot = snapshot
            self.effect = effect
            result = ControlOutcome.result(for: action, effect: effect)
        }

        init(snapshot: DesktopSnapshot?, effect: ControlEffect, result: String) {
            self.snapshot = snapshot
            self.effect = effect
            self.result = result
        }

        init(snapshot: DesktopSnapshot?, open outcome: OpenNavigationOutcome) {
            self.snapshot = snapshot
            effect = outcome.effect
            result = outcome.result
        }
    }

    private struct OpenObservation: Sendable {
        let snapshot: DesktopSnapshot
        let bundleIdentifier: String?
        let documentURL: URL?
    }

    private func observeEffect(
        for action: DesktopAction,
        before: DesktopSnapshot,
        targetApplication: NSRunningApplication?,
        targetProcessIdentifier: Int32?,
        openTargetBundleIdentifier: String?,
        openTargetWasFrontmost: Bool,
        openBeforeURL: URL?
    ) async throws -> ActionObservation {
        switch action {
        case .type, .typeInto, .press, .focus, .scroll, .clickAt, .drag, .key:
            let observation = try await ControlObservation.observe(
                maximumAttempts: Self.observationAttempts,
                interval: Self.observationInterval,
                capture: { [weak self] () async -> DesktopSnapshot? in
                    guard let self else { return nil }
                    do { return try self.capture(application: targetApplication) }
                    catch { return nil }
                },
                hasObservedEffect: { after in
                    ControlOutcome.effect(for: action, before: before, after: after) == .observed
                }
            )
            return .init(
                snapshot: observation.snapshot,
                action: action,
                effect: ControlOutcome.effect(for: action, before: before, after: observation.snapshot)
            )

        case .select, .openFolder:
            return .init(snapshot: nil, action: action, effect: .unknown)

        case let .open(url):
            // Redirects and already-open targets settle as unknown, never as observed.
            func openOutcome(_ after: OpenObservation?) -> OpenNavigationOutcome {
                guard let openTargetBundleIdentifier, let after else { return .notObserved }
                return ControlExternalEffect.openNavigation(
                    targetBundleIdentifier: openTargetBundleIdentifier,
                    targetURL: url,
                    targetWasFrontmost: openTargetWasFrontmost,
                    beforeURL: openBeforeURL,
                    observedBundleIdentifier: after.bundleIdentifier,
                    observedURL: after.documentURL
                )
            }
            let observation = try await ControlObservation.observe(
                maximumAttempts: Self.observationAttempts,
                interval: Self.observationInterval,
                capture: { [weak self] () async -> OpenObservation? in
                    guard let self,
                          let application = NSWorkspace.shared.frontmostApplication,
                          let snapshot = try? self.capture(application: application) else { return nil }
                    return .init(
                        snapshot: snapshot,
                        bundleIdentifier: application.bundleIdentifier,
                        documentURL: self.documentURL(in: application)
                    )
                },
                hasObservedEffect: { after in
                    let outcome = openOutcome(after)
                    return outcome == .navigated || outcome == .alreadyOpen
                }
            )
            return .init(snapshot: observation.snapshot?.snapshot, open: openOutcome(observation.snapshot))

        case .activate, .activateApplication:
            let observation = try await ControlObservation.observe(
                maximumAttempts: Self.observationAttempts,
                interval: Self.observationInterval,
                capture: { [weak self] () async -> DesktopSnapshot? in
                    guard let self else { return nil }
                    do { return try self.capture() }
                    catch { return nil }
                },
                hasObservedEffect: { after in
                    guard let targetProcessIdentifier else { return false }
                    return ControlExternalEffect.isTargetActive(
                        observedProcessIdentifier: after.processIdentifier,
                        targetProcessIdentifier: targetProcessIdentifier
                    )
                }
            )
            return .init(
                snapshot: observation.snapshot,
                action: action,
                effect: observation.effectObserved ? .observed : .notObserved
            )

        case .quit:
            let observation = try await ControlObservation.observe(
                maximumAttempts: Self.observationAttempts,
                interval: Self.observationInterval,
                capture: {
                    NSWorkspace.shared.runningApplications.map(\.processIdentifier)
                },
                hasObservedEffect: { runningProcessIdentifiers in
                    guard let targetProcessIdentifier else { return false }
                    return ControlExternalEffect.isProcessTerminated(
                        targetProcessIdentifier: targetProcessIdentifier,
                        runningProcessIdentifiers: runningProcessIdentifiers
                    )
                }
            )
            return .init(snapshot: nil, action: action, effect: observation.effectObserved ? .observed : .notObserved)
        }
    }

    private func documentURL(in application: NSRunningApplication) -> URL? {
        let root = AXUIElementCreateApplication(application.processIdentifier)
        let focused = copyElement(kAXFocusedUIElementAttribute as CFString, from: root)
        let window = copyElement(kAXFocusedWindowAttribute as CFString, from: root)
        return focused.flatMap(documentURL)
            ?? window.flatMap(documentURL)
            ?? window.flatMap(firstDocumentURL)
    }

    private func firstDocumentURL(in root: AXUIElement) -> URL? {
        var pending = [root]
        var visited = 0
        while let element = pending.popLast(), visited < 300 {
            visited += 1
            if let url = documentURL(from: element) { return url }
            let children = copyAttribute(kAXChildrenAttribute as CFString, from: element) as? [AXUIElement] ?? []
            pending.append(contentsOf: children.reversed())
        }
        return nil
    }

    private func documentURL(from element: AXUIElement) -> URL? {
        guard (copyAttribute(kAXRoleAttribute as CFString, from: element) as? String) == "AXWebArea" else { return nil }
        return urlAttribute(from: element)
    }

    private func urlAttribute(from element: AXUIElement) -> URL? {
        guard let value = copyAttribute(kAXURLAttribute as CFString, from: element) else { return nil }
        return value as? URL ?? (value as? String).flatMap(URL.init(string:))
    }

    private func copyAttribute(_ attribute: CFString, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard ControlAXMessaging.applyTimeout(to: element),
              AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value
    }

    private func copyElement(_ attribute: CFString, from element: AXUIElement) -> AXUIElement? {
        guard let value = copyAttribute(attribute, from: element) else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}
