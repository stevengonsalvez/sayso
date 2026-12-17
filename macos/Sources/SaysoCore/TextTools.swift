import AppKit
import ApplicationServices
@preconcurrency import AVFoundation
import SpeakCore

struct TextOutputTargetIdentity: Equatable, Sendable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let launchDate: Date?
    /// Kernel start time of the process. Some apps (Finder) report no `launchDate`, so this is the pid-reuse fingerprint then.
    let processStartTime: Date?

    func matches(_ current: TextOutputTargetIdentity) -> Bool {
        guard let bundleIdentifier,
              let currentBundleIdentifier = current.bundleIdentifier,
              processIdentifier == current.processIdentifier,
              bundleIdentifier == currentBundleIdentifier else { return false }
        switch (launchDate, current.launchDate) {
        case let (captured?, current?):
            return captured == current
        case (nil, nil):
            guard let processStartTime, let currentProcessStartTime = current.processStartTime else { return false }
            return processStartTime == currentProcessStartTime
        default:
            return false
        }
    }

    /// The kernel's start time for `processIdentifier`, or nil when the process is gone or the lookup fails.
    static func processStartTime(of processIdentifier: pid_t) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processIdentifier]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0,
              info.kp_proc.p_pid == processIdentifier else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    /// The pid-reuse fingerprint for an app that reports no `launchDate`. Only regular (Dock) apps qualify, so background
    /// and accessory processes with no launch date (login window, authentication prompts, agents) stay refused.
    static func fallbackStartTime(for application: NSRunningApplication) -> Date? {
        guard application.launchDate == nil, application.activationPolicy == .regular else { return nil }
        return processStartTime(of: application.processIdentifier)
    }

    func allowsDelivery(
        to current: TextOutputTargetIdentity,
        isFrontmost: Bool,
        capturedFieldOwnsFocus: Bool?
    ) -> Bool {
        guard matches(current) else { return false }
        // PID-directed paste can use the current field in the captured app, or an unchanged background field.
        return isFrontmost || capturedFieldOwnsFocus != false
    }
}

enum ClipboardRestorePolicy {
    static func ownsPasteboard(expectedChangeCount: Int, currentChangeCount: Int) -> Bool {
        expectedChangeCount == currentChangeCount
    }
}

enum AppPasteFocusPolicy {
    static func allowsFallback(for error: AXError) -> Bool {
        error == .noValue || error == .attributeUnsupported
    }

    static func allowsDelivery(
        hasCurrentElement: Bool,
        isProtected: Bool,
        lookupAllowsFallback: Bool
    ) -> Bool {
        hasCurrentElement ? !isProtected : lookupAllowsFallback
    }
}

private struct FocusedElementLookup {
    let element: AXUIElement?
    let allowsAppFallback: Bool
}

enum TextInsertionVerification {
    static func matchesExpected(
        previous: String?,
        selection: TextUTF16Range?,
        inserted: String,
        current: String?
    ) -> Bool {
        guard let previous,
              let selection,
              let current,
              let region = LiveTextRegion(baseline: previous, selection: selection),
              let expected = region.value(afterReplacingWith: inserted) else { return false }
        return current == expected
    }

    static func shouldPasteAfterDirectWrite(
        setSucceeded: Bool,
        verified: Bool,
        previous: String,
        current: String?
    ) -> Bool {
        !verified && (!setSucceeded || current == previous)
    }
}

@MainActor
public final class SpeechOutput: NSObject, AVSpeechSynthesizerDelegate, ObservableObject {
    public struct Voice: Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
        public let language: String
    }

    @Published public private(set) var isSpeaking = false
    /// Fired on the main actor when an utterance finishes or is cancelled.
    public var onFinish: (@Sendable (Int) -> Void)?
    private var utteranceIDs: [ObjectIdentifier: Int] = [:]
    private var lastUtteranceID = 0
    private let synthesizer = AVSpeechSynthesizer()

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public static func availableVoices(for language: DictationLanguage) -> [Voice] {
        let voices = AVSpeechSynthesisVoice.speechVoices().map {
            Voice(id: $0.identifier, name: $0.name, language: $0.language)
        }
        guard let localeIdentifier = language.localeIdentifier,
              let languageCode = Locale(identifier: localeIdentifier).language.languageCode?.identifier else { return voices }
        return voices.filter { Locale(identifier: $0.language).language.languageCode?.identifier == languageCode }
    }

    @discardableResult
    public func speak(
        _ text: String,
        language: DictationLanguage = .english,
        voiceIdentifier: String? = nil,
        rate: Double = Double(AVSpeechUtteranceDefaultSpeechRate)
    ) -> Int {
        guard !text.isEmpty else { return 0 }
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voiceIdentifier.flatMap(AVSpeechSynthesisVoice.init(identifier:))
            ?? AVSpeechSynthesisVoice(language: language.localeIdentifier ?? Locale.current.identifier)
        utterance.rate = min(
            max(Float(rate), AVSpeechUtteranceMinimumSpeechRate),
            AVSpeechUtteranceMaximumSpeechRate
        )
        lastUtteranceID += 1
        utteranceIDs[ObjectIdentifier(utterance)] = lastUtteranceID
        synthesizer.speak(utterance)
        return lastUtteranceID
    }

    public func stop() { synthesizer.stopSpeaking(at: .immediate) }
    private func finished(_ key: ObjectIdentifier) {
        guard let id = utteranceIDs.removeValue(forKey: key) else { return }
        // A replaced utterance cancels after the new one started; only the last one ends speaking.
        if utteranceIDs.isEmpty { isSpeaking = false }
        onFinish?(id)
    }

    nonisolated public func speechSynthesizer(_: AVSpeechSynthesizer, didStart _: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = true }
    }

    nonisolated public func speechSynthesizer(_: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(key) }
    }

    nonisolated public func speechSynthesizer(_: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(key) }
    }
}

@MainActor
public enum TextOutput {
    public enum DeliveryResult: Equatable, Sendable {
        case delivered(TextDeliveryMethod)
        case pasteFailed(PasteFailure)

        public func checkingInsertionAccess(autoInsert: Bool, trusted: Bool) -> Self {
            guard autoInsert, !trusted, self == .delivered(.clipboard) else { return self }
            return .pasteFailed(.accessibilityRequired)
        }
    }

    public enum PasteFailure: Equatable, Sendable {
        case accessibilityRequired
        case finalTextCopiedToClipboard
        case clipboardRestored
        case clipboardChangedBeforeRestore
        case clipboardRestoreFailed
        case clipboardUnavailable

        public var userMessage: String {
            switch self {
            case .accessibilityRequired:
                return "Grant Accessibility to paste. Text copied."
            case .finalTextCopiedToClipboard:
                return "Could not paste final text. Final text copied to clipboard."
            case .clipboardRestored:
                return "Could not paste final text. Clipboard was restored."
            case .clipboardChangedBeforeRestore:
                return "Could not paste final text. Clipboard changed before Sayso could restore it."
            case .clipboardRestoreFailed:
                return "Could not paste final text. Clipboard could not be restored."
            case .clipboardUnavailable:
                return "Could not paste final text or copy it to the clipboard."
            }
        }

        public var fallbackDelivery: TextDeliveryMethod? {
            switch self {
            case .accessibilityRequired, .finalTextCopiedToClipboard:
                return .clipboard
            case .clipboardRestored, .clipboardChangedBeforeRestore, .clipboardRestoreFailed, .clipboardUnavailable:
                return nil
            }
        }
    }

    private enum PasteResult {
        case pasted
        case failed(PasteFailure)
    }

    private enum ClipboardRestoreResult {
        case restored
        case ownershipLost
        case failed
    }

    public final class Destination {
        fileprivate let field: AXUIElement?
        fileprivate let processIdentifier: pid_t
        fileprivate let applicationIdentity: TextOutputTargetIdentity
        public let bundleIdentifier: String?
        public let recordingDestination: RecordingDestination

        fileprivate init(
            field: AXUIElement?,
            processIdentifier: pid_t,
            applicationIdentity: TextOutputTargetIdentity,
            bundleIdentifier: String?,
            recordingDestination: RecordingDestination
        ) {
            self.field = field
            self.processIdentifier = processIdentifier
            self.applicationIdentity = applicationIdentity
            self.bundleIdentifier = bundleIdentifier
            self.recordingDestination = recordingDestination
        }
    }

    public enum StreamingInsertionAllowlist {
        public static let bundleIdentifiers: Set<String> = [
            "com.apple.TextEdit",
            "com.apple.Notes"
        ]

        public static func allows(bundleIdentifier: String?) -> Bool {
            guard let bundleIdentifier else { return false }
            return bundleIdentifiers.contains(bundleIdentifier)
        }

        public static func allows(processIdentifier: pid_t) -> Bool {
            let bundleID = NSRunningApplication(processIdentifier: processIdentifier)?.bundleIdentifier
            return allows(bundleIdentifier: bundleID)
        }

        public static func allows(destination: TextOutput.Destination) -> Bool {
            allows(processIdentifier: destination.recordingDestination.processIdentifier)
        }
    }

    @MainActor
    public final class LiveInsertion {
        public enum FinalizationResult: Equatable { case applied, deferred, failed }

        private let destination: Destination
        private var region: LiveTextRegion
        private var expectedSelection: TextUTF16Range
        private var isUsable = true
        public private(set) var hasWritten = false
        public private(set) var deliveryMethod: TextDeliveryMethod = .directInsertion

        public init?(destination: Destination) {
            guard destination.field != nil,
                  TextOutput.isFocused(destination),
                  StreamingInsertionAllowlist.allows(destination: destination),
                  let value = TextOutput.value(in: destination),
                  let selection = TextOutput.selectedRange(in: destination),
                  let region = LiveTextRegion(baseline: value, selection: selection) else { return nil }
            self.destination = destination
            self.region = region
            expectedSelection = selection
        }

        @discardableResult
        public func update(_ text: String) -> Bool { replace(with: text) }

        public func finalize(_ text: String) -> FinalizationResult {
            guard hasWritten else { return .deferred }
            return replace(with: text) ? .applied : .failed
        }

        public func discard() {
            guard hasWritten, let originalSelection = region.originalSelection else { return }
            if replace(with: originalSelection) { region.restore() }
        }

        @discardableResult
        private func replace(with text: String) -> Bool {
            guard isUsable,
                  let field = destination.field,
                  TextOutput.isFocused(destination),
                  let current = TextOutput.value(in: destination),
                  let currentSelection = TextOutput.selectedRange(in: destination),
                  LiveInsertionSafety.allowsReplacement(
                      currentValue: current,
                      currentSelection: currentSelection,
                      region: region,
                      expectedSelection: expectedSelection
                  ),
                  let expected = region.value(afterReplacingWith: text),
                  TextOutput.setSelectedRange(region.replacementRange, in: destination) else {
                isUsable = false
                return false
            }

            let setSucceeded = AXUIElementSetAttributeValue(
                field,
                kAXSelectedTextAttribute as CFString,
                text as CFTypeRef
            ) == .success
            if setSucceeded { Thread.sleep(forTimeInterval: 0.05) }
            let valueAfterDirectWrite = TextOutput.value(in: destination)
            if valueAfterDirectWrite != expected {
                // If direct accessibility write fails to verify, disable live streaming insertion.
                // Do not fallback to synthetic keyboard backspaces, which mangle sentences.
                isUsable = false
                return false
            }
            hasWritten = true
            guard let observedSelection = TextOutput.selectedRange(in: destination) else {
                isUsable = false
                return false
            }
            region.replace(with: text)
            expectedSelection = observedSelection
            return true
        }
    }

    private struct PendingClipboardRestore {
        let id: UUID
        let snapshot: PasteboardSnapshot
        let expectedChangeCount: Int
        let task: Task<Void, Never>
    }

    private static var pendingClipboardRestore: PendingClipboardRestore?

    public static func copy(_ text: String) -> Bool {
        cancelPendingClipboardRestore()
        return write(text, to: .general)
    }

    public static func captureDestination(targetProcessIdentifier: pid_t?) -> Destination? {
        guard let targetProcessIdentifier,
              let runningApplication = NSRunningApplication(processIdentifier: targetProcessIdentifier),
              !runningApplication.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == targetProcessIdentifier else { return nil }
        let application = AXUIElementCreateApplication(targetProcessIdentifier)
        let focused = focusedElementLookup(processIdentifier: targetProcessIdentifier)
        guard focused.element != nil || focused.allowsAppFallback else { return nil }
        let field = focused.element
        let role: String
        if let field {
            var fieldProcessIdentifier: pid_t = 0
            AXUIElementGetPid(field, &fieldProcessIdentifier)
            guard fieldProcessIdentifier == targetProcessIdentifier, !isProtected(field) else { return nil }
            role = copyAttribute(kAXRoleAttribute as CFString, from: field) as? String ?? "Unknown"
        } else {
            role = "AXApplicationPasteTarget"
        }
        let window = copyElement(kAXFocusedWindowAttribute as CFString, from: application)
        let windowTitle = window.flatMap { copyAttribute(kAXTitleAttribute as CFString, from: $0) as? String } ?? ""
        let name = runningApplication.localizedName ?? "Unknown"
        return Destination(
            field: field,
            processIdentifier: targetProcessIdentifier,
            applicationIdentity: .init(
                processIdentifier: targetProcessIdentifier,
                bundleIdentifier: runningApplication.bundleIdentifier,
                launchDate: runningApplication.launchDate,
                processStartTime: TextOutputTargetIdentity.fallbackStartTime(for: runningApplication)
            ),
            bundleIdentifier: runningApplication.bundleIdentifier,
            recordingDestination: .init(
                processIdentifier: targetProcessIdentifier,
                applicationName: name,
                fieldRole: role,
                windowTitle: windowTitle
            )
        )
    }

    @discardableResult
    public static func insertOrCopy(
        _ text: String,
        destination: Destination?,
        restoreClipboardAfterPaste: Bool = true
    ) -> DeliveryResult {
        if let destination, destination.isSafeDeliveryTarget {
            if destination.isSafeDirectInsertionTarget,
               let field = destination.field,
               let previousValue = currentValue(in: destination),
               let selection = selectedRange(in: destination) {
                let setSucceeded = AXUIElementSetAttributeValue(
                    field,
                    kAXSelectedTextAttribute as CFString,
                    text as CFTypeRef
                ) == .success
                let current = currentValue(in: destination)
                let verified = TextInsertionVerification.matchesExpected(
                    previous: previousValue,
                    selection: selection,
                    inserted: text,
                    current: current
                )
                if verified { return .delivered(.directInsertion) }
                if !TextInsertionVerification.shouldPasteAfterDirectWrite(
                    setSucceeded: setSucceeded,
                    verified: verified,
                    previous: previousValue,
                    current: current
                ) {
                    return clipboardFallback(for: text)
                }
            }

            switch paste(text, into: destination, restoreClipboardAfterPaste: restoreClipboardAfterPaste) {
            case .pasted:
                return .delivered(.pidPaste)
            case let .failed(failure):
                return .pasteFailed(failure)
            }
        }

        return clipboardFallback(for: text)
    }

    public static func currentValue(in destination: Destination) -> String? {
        guard destination.isSafeDirectInsertionTarget,
              let field = destination.field,
              !isProtected(field) else { return nil }
        return copyAttribute(kAXValueAttribute as CFString, from: field) as? String
    }

    public static func isFocused(_ destination: Destination) -> Bool {
        destination.isSafeDirectInsertionTarget
    }

    public static func canPaste(into destination: Destination) -> Bool {
        destination.isSafeDeliveryTarget
    }

    private static func value(in destination: Destination) -> String? {
        guard let field = destination.field else { return nil }
        return copyAttribute(kAXValueAttribute as CFString, from: field) as? String
    }

    private static func selectedRange(in destination: Destination) -> TextUTF16Range? {
        guard let field = destination.field,
              let value = copyAttribute(kAXSelectedTextRangeAttribute as CFString, from: field),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let rangeValue = unsafeDowncast(value, to: AXValue.self)
        var range = CFRange()
        guard AXValueGetValue(rangeValue, .cfRange, &range) else { return nil }
        return .init(location: range.location, length: range.length)
    }

    private static func setSelectedRange(_ range: TextUTF16Range, in destination: Destination) -> Bool {
        guard let field = destination.field else { return false }
        var value = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &value) else { return false }
        return AXUIElementSetAttributeValue(
            field,
            kAXSelectedTextRangeAttribute as CFString,
            rangeValue
        ) == .success
    }

    private static func clipboardFallback(for text: String) -> DeliveryResult {
        copy(text) ? .delivered(.clipboard) : .pasteFailed(.clipboardUnavailable)
    }

    private static func paste(
        _ text: String,
        into destination: Destination,
        restoreClipboardAfterPaste: Bool
    ) -> PasteResult {
        guard destination.isSafeDeliveryTarget else {
            return .failed(copy(text) ? .finalTextCopiedToClipboard : .clipboardUnavailable)
        }
        guard CGPreflightPostEventAccess() else {
            return .failed(copy(text) ? .accessibilityRequired : .clipboardUnavailable)
        }
        let pasteboard = NSPasteboard.general
        let snapshot = clipboardSnapshotForPaste(
            on: pasteboard,
            restoreClipboardAfterPaste: restoreClipboardAfterPaste
        )
        guard write(text, to: pasteboard) else {
            return .failed(
                restoreFailure(
                    snapshot,
                    afterWritingFinalTextWithChangeCount: pasteboard.changeCount,
                    restoreClipboardAfterPaste: restoreClipboardAfterPaste,
                    finalTextIsOnClipboard: false,
                    pasteboard: pasteboard
                )
            )
        }
        let pasteboardChangeCount = pasteboard.changeCount

        guard let source = CGEventSource(stateID: .combinedSessionState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            return .failed(
                restoreFailure(
                    snapshot,
                    afterWritingFinalTextWithChangeCount: pasteboardChangeCount,
                    restoreClipboardAfterPaste: restoreClipboardAfterPaste,
                    finalTextIsOnClipboard: true,
                    pasteboard: pasteboard
                )
            )
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        guard destination.isSafeDeliveryTarget else {
            return .failed(.finalTextCopiedToClipboard)
        }
        keyDown.postToPid(destination.processIdentifier)
        keyUp.postToPid(destination.processIdentifier)
        if let snapshot {
            scheduleRestore(snapshot, whenPasteboardChangeCountIs: pasteboardChangeCount, to: pasteboard)
        }
        return .pasted
    }

    private static func applyKeyboardStreamingEdit(
        _ edit: KeyboardStreamingEdit,
        to destination: Destination
    ) -> Bool {
        guard destination.isSafeDirectInsertionTarget else { return false }
        guard !edit.isNoOp else { return true }
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return false }

        for _ in 0..<edit.selectionCount {
            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 123, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 123, keyDown: false) else { return false }
            keyDown.flags = .maskShift
            keyUp.flags = .maskShift
            keyDown.postToPid(destination.processIdentifier)
            keyUp.postToPid(destination.processIdentifier)
        }
        if edit.selectionCount > 0 { Thread.sleep(forTimeInterval: 0.01) }

        if edit.replacement.isEmpty {
            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: false) else { return false }
            keyDown.postToPid(destination.processIdentifier)
            keyUp.postToPid(destination.processIdentifier)
            return true
        }
        if case .pasted = paste(edit.replacement, into: destination, restoreClipboardAfterPaste: true) {
            return true
        }
        return false
    }

    private static func write(_ text: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    private static func restoreFailure(
        _ snapshot: PasteboardSnapshot?,
        afterWritingFinalTextWithChangeCount changeCount: Int,
        restoreClipboardAfterPaste: Bool,
        finalTextIsOnClipboard: Bool,
        pasteboard: NSPasteboard
    ) -> PasteFailure {
        // No paste event reached the target. Preserve the final transcript instead of restoring it away.
        if finalTextIsOnClipboard { return .finalTextCopiedToClipboard }
        guard restoreClipboardAfterPaste else {
            return .clipboardUnavailable
        }
        switch restore(snapshot, whenPasteboardChangeCountIs: changeCount, to: pasteboard) {
        case .restored:
            return .clipboardRestored
        case .ownershipLost:
            return .clipboardChangedBeforeRestore
        case .failed:
            return .clipboardRestoreFailed
        }
    }

    private static func clipboardSnapshotForPaste(
        on pasteboard: NSPasteboard,
        restoreClipboardAfterPaste: Bool
    ) -> PasteboardSnapshot? {
        let pending = cancelPendingClipboardRestore()
        guard restoreClipboardAfterPaste else { return nil }
        if let pending,
           ClipboardRestorePolicy.ownsPasteboard(
            expectedChangeCount: pending.expectedChangeCount,
            currentChangeCount: pasteboard.changeCount
           ) {
            return pending.snapshot
        }
        return PasteboardSnapshot(reading: pasteboard)
    }

    @discardableResult
    private static func cancelPendingClipboardRestore() -> PendingClipboardRestore? {
        let pending = pendingClipboardRestore
        pending?.task.cancel()
        pendingClipboardRestore = nil
        return pending
    }

    private static func restore(
        _ snapshot: PasteboardSnapshot?,
        whenPasteboardChangeCountIs expectedChangeCount: Int,
        to pasteboard: NSPasteboard
    ) -> ClipboardRestoreResult {
        guard let snapshot else { return .failed }
        guard ClipboardRestorePolicy.ownsPasteboard(
                expectedChangeCount: expectedChangeCount,
                currentChangeCount: pasteboard.changeCount
              ) else { return .ownershipLost }
        return snapshot.restore(to: pasteboard) ? .restored : .failed
    }

    private static func scheduleRestore(
        _ snapshot: PasteboardSnapshot,
        whenPasteboardChangeCountIs expectedChangeCount: Int,
        to pasteboard: NSPasteboard
    ) {
        let id = UUID()
        let task = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(750))
            } catch {
                return
            }
            guard let pending = pendingClipboardRestore, pending.id == id else { return }
            pendingClipboardRestore = nil
            _ = restore(snapshot, whenPasteboardChangeCountIs: expectedChangeCount, to: pasteboard)
        }
        pendingClipboardRestore = .init(
            id: id,
            snapshot: snapshot,
            expectedChangeCount: expectedChangeCount,
            task: task
        )
    }

    private struct PasteboardSnapshot {
        let items: [NSPasteboardItem]

        init(reading pasteboard: NSPasteboard) {
            items = (pasteboard.pasteboardItems ?? []).map { source in
                let copy = NSPasteboardItem()
                for type in source.types {
                    if let data = source.data(forType: type) {
                        copy.setData(data, forType: type)
                    }
                }
                return copy
            }
        }

        func restore(to pasteboard: NSPasteboard) -> Bool {
            pasteboard.clearContents()
            guard !items.isEmpty else { return true }
            return pasteboard.writeObjects(items)
        }
    }

    private static func isProtected(_ element: AXUIElement) -> Bool {
        let role = copyAttribute(kAXRoleAttribute as CFString, from: element) as? String ?? ""
        let subrole = copyAttribute(kAXSubroleAttribute as CFString, from: element) as? String ?? ""
        return AXCandidateCapturePolicy.isProtected(role: role, subrole: subrole)
    }

    private static func copyAttribute(_ attribute: CFString, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value
    }

    private static func copyElement(_ attribute: CFString, from element: AXUIElement) -> AXUIElement? {
        guard let value = copyAttribute(attribute, from: element),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}

struct KeyboardStreamingEdit: Equatable {
    let selectionCount: Int
    let replacement: String

    var isNoOp: Bool { selectionCount == 0 && replacement.isEmpty }

    static func between(current: String, target: String) -> Self {
        let diff = StreamingTextReconciler.diff(from: current, to: target)
        let boundary = String.Index(utf16Offset: diff.replaceLocationUTF16, in: current)
        return .init(selectionCount: current[boundary...].count, replacement: diff.replacement)
    }
}

public struct TextUTF16Range: Codable, Equatable, Sendable {
    public let location: Int
    public let length: Int

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }

    public var end: Int { location + length }
}

public struct LiveTextRegion: Equatable, Sendable {
    public let baseline: String
    public let selection: TextUTF16Range
    public private(set) var insertedText = ""
    private var hasReplacedSelection = false

    public init?(baseline: String, selection: TextUTF16Range) {
        guard Self.nsRange(in: baseline, at: selection) != nil else { return nil }
        self.baseline = baseline
        self.selection = selection
    }

    public var expectedValue: String? {
        hasReplacedSelection ? replacingBaseline(with: insertedText) : baseline
    }

    public var originalSelection: String? {
        guard let range = Self.nsRange(in: baseline, at: selection) else { return nil }
        return (baseline as NSString).substring(with: range)
    }

    public func matches(_ currentValue: String) -> Bool {
        currentValue == expectedValue
    }

    public mutating func replace(with text: String) {
        insertedText = text
        hasReplacedSelection = true
    }

    public mutating func restore() {
        insertedText = ""
        hasReplacedSelection = false
    }

    public func rangeForInsertedText() -> TextUTF16Range {
        .init(location: selection.location, length: insertedText.utf16.count)
    }

    public var replacementRange: TextUTF16Range {
        hasReplacedSelection ? rangeForInsertedText() : selection
    }

    public func value(afterReplacingWith text: String) -> String? {
        replacingBaseline(with: text)
    }

    private func replacingBaseline(with text: String) -> String? {
        guard let range = Self.nsRange(in: baseline, at: selection) else { return nil }
        return (baseline as NSString).replacingCharacters(in: range, with: text)
    }

    private static func nsRange(in value: String, at range: TextUTF16Range) -> NSRange? {
        let utf16Count = value.utf16.count
        guard range.location >= 0,
              range.length >= 0,
              range.location <= utf16Count,
              range.length <= utf16Count - range.location else { return nil }
        let start = String.Index(utf16Offset: range.location, in: value)
        let end = String.Index(utf16Offset: range.location + range.length, in: value)
        guard start.samePosition(in: value.unicodeScalars) != nil,
              end.samePosition(in: value.unicodeScalars) != nil else { return nil }
        return .init(location: range.location, length: range.length)
    }
}

public enum LiveInsertionSafety {
    public static func allowsReplacement(
        currentValue: String,
        currentSelection: TextUTF16Range,
        region: LiveTextRegion,
        expectedSelection: TextUTF16Range
    ) -> Bool {
        region.matches(currentValue) && currentSelection == expectedSelection
    }
}

public struct SelectedTextEditAnchor: Equatable, Sendable {
    public let selectedText: String
    public let range: TextUTF16Range

    public init?(value: String, range: TextUTF16Range) {
        guard let selectedText = Self.substring(in: value, at: range) else { return nil }
        self.selectedText = selectedText
        self.range = range
    }

    public func stillMatches(value: String, range: TextUTF16Range) -> Bool {
        self.range == range && Self.substring(in: value, at: range) == selectedText
    }

    public func replacing(with text: String, in value: String) -> String? {
        guard stillMatches(value: value, range: range),
              let range = Self.nsRange(in: value, at: range) else { return nil }
        return (value as NSString).replacingCharacters(in: range, with: text)
    }

    private static func substring(in value: String, at range: TextUTF16Range) -> String? {
        guard let range = nsRange(in: value, at: range) else { return nil }
        return (value as NSString).substring(with: range)
    }

    private static func nsRange(in value: String, at range: TextUTF16Range) -> NSRange? {
        let utf16Count = value.utf16.count
        guard range.location >= 0,
              range.length > 0,
              range.location <= utf16Count,
              range.length <= utf16Count - range.location
        else { return nil }
        let start = String.Index(utf16Offset: range.location, in: value)
        let end = String.Index(utf16Offset: range.location + range.length, in: value)
        guard start.samePosition(in: value.unicodeScalars) != nil,
              end.samePosition(in: value.unicodeScalars) != nil else { return nil }
        return .init(location: range.location, length: range.length)
    }
}

@MainActor
public enum SelectedTextEdit {
    public enum ApplyResult: Equatable {
        case replaced
        case replacementUnverified
        case noRewrite
        case copiedToClipboard(String)

        public var userMessage: String {
            switch self {
            case .replaced: "Selection rewritten."
            case .replacementUnverified: "Replacement may have been applied. Check the selected field before continuing."
            case .noRewrite: "No rewrite was returned."
            case let .copiedToClipboard(reason): "\(reason) Rewrite copied to clipboard."
            }
        }
    }

    public final class Capture {
        public let selectedText: String
        public let targetProcessIdentifier: pid_t
        fileprivate let field: AXUIElement
        fileprivate let processIdentifier: pid_t
        fileprivate let applicationIdentity: TextOutputTargetIdentity
        fileprivate let anchor: SelectedTextEditAnchor

        fileprivate init(
            field: AXUIElement,
            processIdentifier: pid_t,
            applicationIdentity: TextOutputTargetIdentity,
            anchor: SelectedTextEditAnchor
        ) {
            self.field = field
            self.processIdentifier = processIdentifier
            targetProcessIdentifier = processIdentifier
            self.applicationIdentity = applicationIdentity
            self.anchor = anchor
            selectedText = anchor.selectedText
        }
    }

    public static func capture() -> Capture? {
        guard AXIsProcessTrusted(),
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !application.isTerminated else { return nil }
        let root = AXUIElementCreateApplication(application.processIdentifier)
        guard let field = copyElement(kAXFocusedUIElementAttribute as CFString, from: root) else { return nil }
        let role = copyAttribute(kAXRoleAttribute as CFString, from: field) as? String ?? ""
        let subrole = copyAttribute(kAXSubroleAttribute as CFString, from: field) as? String ?? ""
        guard !AXCandidateCapturePolicy.isProtected(role: role, subrole: subrole) else { return nil }
        var fieldProcessIdentifier: pid_t = 0
        AXUIElementGetPid(field, &fieldProcessIdentifier)
        guard fieldProcessIdentifier == application.processIdentifier else { return nil }
        guard let value = copyAttribute(kAXValueAttribute as CFString, from: field) as? String,
              let range = selectedRange(in: field),
              let anchor = SelectedTextEditAnchor(value: value, range: range) else { return nil }
        let identity = TextOutputTargetIdentity(
            processIdentifier: application.processIdentifier,
            bundleIdentifier: application.bundleIdentifier,
            launchDate: application.launchDate,
            processStartTime: TextOutputTargetIdentity.fallbackStartTime(for: application)
        )
        return .init(
            field: field,
            processIdentifier: application.processIdentifier,
            applicationIdentity: identity,
            anchor: anchor
        )
    }

    public static func replace(_ rewrite: String, in capture: Capture) -> ApplyResult {
        guard !rewrite.isEmpty else { return .noRewrite }
        guard let application = NSRunningApplication(processIdentifier: capture.processIdentifier),
              !application.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == capture.processIdentifier,
              capture.applicationIdentity.matches(.init(
                  processIdentifier: application.processIdentifier,
                  bundleIdentifier: application.bundleIdentifier,
                  launchDate: application.launchDate,
                  processStartTime: TextOutputTargetIdentity.fallbackStartTime(for: application)
              )),
              let focused = copyElement(
                  kAXFocusedUIElementAttribute as CFString,
                  from: AXUIElementCreateApplication(capture.processIdentifier)
              ),
              CFEqual(focused, capture.field),
              let currentValue = copyAttribute(kAXValueAttribute as CFString, from: capture.field) as? String,
              let currentRange = selectedRange(in: capture.field),
              capture.anchor.stillMatches(value: currentValue, range: currentRange)
        else {
            return copy(rewrite, reason: "Selection changed.")
        }
        let role = copyAttribute(kAXRoleAttribute as CFString, from: capture.field) as? String ?? ""
        let subrole = copyAttribute(kAXSubroleAttribute as CFString, from: capture.field) as? String ?? ""
        guard !AXCandidateCapturePolicy.isProtected(role: role, subrole: subrole) else {
            return copy(rewrite, reason: "Protected field.")
        }
        guard let expected = capture.anchor.replacing(with: rewrite, in: currentValue) else {
            return copy(rewrite, reason: "Selection changed.")
        }
        guard AXUIElementSetAttributeValue(capture.field, kAXSelectedTextAttribute as CFString, rewrite as CFTypeRef) == .success else {
            return copy(rewrite, reason: "Could not replace selection.")
        }
        return (copyAttribute(kAXValueAttribute as CFString, from: capture.field) as? String) == expected
            ? .replaced
            : .replacementUnverified
    }

    private static func copy(_ text: String, reason: String) -> ApplyResult {
        _ = TextOutput.copy(text)
        return .copiedToClipboard(reason)
    }

    private static func selectedRange(in element: AXUIElement) -> TextUTF16Range? {
        guard let value = copyAttribute(kAXSelectedTextRangeAttribute as CFString, from: element),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let rangeValue = unsafeDowncast(value, to: AXValue.self)
        var range = CFRange()
        guard AXValueGetType(rangeValue) == .cfRange,
              AXValueGetValue(rangeValue, .cfRange, &range) else { return nil }
        return .init(location: range.location, length: range.length)
    }

    private static func copyAttribute(_ attribute: CFString, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value
    }

    private static func copyElement(_ attribute: CFString, from element: AXUIElement) -> AXUIElement? {
        guard let value = copyAttribute(attribute, from: element),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}

@MainActor
private extension TextOutput.Destination {
    var isSafeDirectInsertionTarget: Bool {
        guard let field,
              let currentIdentity = TextOutput.runningApplicationIdentity(processIdentifier: processIdentifier),
              applicationIdentity.matches(currentIdentity) else { return false }
        var fieldProcessIdentifier: pid_t = 0
        guard AXUIElementGetPid(field, &fieldProcessIdentifier) == .success,
              fieldProcessIdentifier == processIdentifier,
              let focusedField = TextOutput.focusedElementLookup(processIdentifier: processIdentifier).element,
              !TextOutput.isProtected(focusedField) else { return false }
        return CFEqual(field, focusedField)
    }

    var isSafeDeliveryTarget: Bool {
        guard let currentIdentity = TextOutput.runningApplicationIdentity(processIdentifier: processIdentifier) else {
            return false
        }
        let capturedFieldOwnsFocus: Bool?
        if let field {
            var fieldProcessIdentifier: pid_t = 0
            guard AXUIElementGetPid(field, &fieldProcessIdentifier) == .success,
                  fieldProcessIdentifier == processIdentifier else { return false }
            let focused = TextOutput.focusedElementLookup(processIdentifier: processIdentifier)
            if let focusedField = focused.element {
                var focusedProcessIdentifier: pid_t = 0
                guard AXUIElementGetPid(focusedField, &focusedProcessIdentifier) == .success,
                      focusedProcessIdentifier == processIdentifier,
                      !TextOutput.isProtected(focusedField) else { return false }
                capturedFieldOwnsFocus = CFEqual(field, focusedField)
            } else {
                guard focused.allowsAppFallback else { return false }
                capturedFieldOwnsFocus = nil
            }
        } else {
            let focused = TextOutput.focusedElementLookup(processIdentifier: processIdentifier)
            if let currentField = focused.element {
                var focusedProcessIdentifier: pid_t = 0
                guard AXUIElementGetPid(currentField, &focusedProcessIdentifier) == .success,
                      focusedProcessIdentifier == processIdentifier else { return false }
            }
            guard AppPasteFocusPolicy.allowsDelivery(
                    hasCurrentElement: focused.element != nil,
                    isProtected: focused.element.map(TextOutput.isProtected) ?? false,
                    lookupAllowsFallback: focused.allowsAppFallback
                  ) else { return false }
            capturedFieldOwnsFocus = nil
        }
        return applicationIdentity.allowsDelivery(
            to: currentIdentity,
            isFrontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier,
            capturedFieldOwnsFocus: capturedFieldOwnsFocus
        )
    }
}

private extension TextOutput {
    static func runningApplicationIdentity(processIdentifier: pid_t) -> TextOutputTargetIdentity? {
        guard let application = NSRunningApplication(processIdentifier: processIdentifier), !application.isTerminated else {
            return nil
        }
        return .init(
            processIdentifier: application.processIdentifier,
            bundleIdentifier: application.bundleIdentifier,
            launchDate: application.launchDate,
            processStartTime: TextOutputTargetIdentity.fallbackStartTime(for: application)
        )
    }

    static func focusedElementLookup(processIdentifier: pid_t) -> FocusedElementLookup {
        let application = AXUIElementCreateApplication(processIdentifier)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            application,
            kAXFocusedUIElementAttribute as CFString,
            &value
        )
        guard error == .success else {
            return .init(element: nil, allowsAppFallback: AppPasteFocusPolicy.allowsFallback(for: error))
        }
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return .init(element: nil, allowsAppFallback: false)
        }
        return .init(element: unsafeDowncast(value, to: AXUIElement.self), allowsAppFallback: false)
    }
}
