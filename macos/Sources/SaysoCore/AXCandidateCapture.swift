import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct AXCandidateCaptureLimits: Equatable, Sendable {
    public let maximumDepth: Int
    public let maximumNodes: Int
    public let maximumCandidates: Int

    public init(maximumDepth: Int = 6, maximumNodes: Int = 300, maximumCandidates: Int = 100) {
        self.maximumDepth = max(0, maximumDepth)
        self.maximumNodes = max(1, maximumNodes)
        self.maximumCandidates = max(1, maximumCandidates)
    }
}

public enum AXCandidateCapturePolicy {
    public static func isProtected(role: String, subrole: String) -> Bool {
        role == "AXSecureTextField" || subrole == kAXSecureTextFieldSubrole as String
    }

    public static func focusedValue(_ value: String, role: String, subrole: String) -> String {
        isProtected(role: role, subrole: subrole) ? "" : value
    }

    static func controlTitle(title: String?, description: @autoclosure () -> String?) -> String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return description()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    public static func visibleObservation(
        role: String,
        value: String?,
        isProtected: Bool,
        isValueSettable: Bool = false
    ) -> String? {
        let visibleOutputRoles = [kAXStaticTextRole as String, kAXUnknownRole as String]
        guard !isProtected, !isValueSettable, visibleOutputRoles.contains(role), let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(160))
    }

    public static func includesCandidate(
        role: String,
        title: String,
        identifier: String?,
        supportsPress: Bool,
        supportsFocus: Bool,
        supportsSelection: Bool = false,
        isProtected: Bool
    ) -> Bool {
        guard !isProtected, !role.isEmpty, supportsPress || supportsFocus || supportsSelection else { return false }
        return !title.isEmpty || !(identifier?.isEmpty ?? true)
    }

    public static func defersSelectionCandidate(
        supportsPress: Bool,
        supportsFocus: Bool,
        supportsSelection: Bool
    ) -> Bool {
        supportsSelection && !supportsPress && !supportsFocus
    }

    public static func pointerHitDecision(hasInteractiveDescendant: Bool) -> PointerRowHitDecision {
        return hasInteractiveDescendant ? .accessibilitySelection : .pointer
    }

    static func visibleClip(parent: CGRect?, frame: CGRect?) -> CGRect? {
        switch (parent, frame) {
        case let (.some(parent), .some(frame)):
            parent.intersection(frame)
        case let (.some(parent), .none):
            parent
        case let (.none, frame):
            frame
        }
    }

    static func isCentreVisible(frame: CGRect, in visibleClip: CGRect?) -> Bool {
        visibleClip?.contains(CGPoint(x: frame.midX, y: frame.midY)) ?? false
    }

    static func childPaths(
        from ancestry: [Int],
        childCount: Int,
        remainingNodeCapacity: Int
    ) -> [[Int]] {
        guard remainingNodeCapacity > 0 else { return [] }
        return (0 ..< min(childCount, remainingNodeCapacity)).map { ancestry + [$0] }
    }
}

public enum PointerRowActivation: Sendable {
    case pointerSelectionChanged
    case pointerWithoutSelectionEvidence
    case accessibilitySelection
}

extension AXCandidateCapture {
    @MainActor
    func routeText(
        _ text: String, element: DesktopElement?, application: NSRunningApplication, expectedRole: String, expectedTitle: String?,
        mode: ControlExecutionMode, revalidate: @MainActor () throws -> Void,
        checkDispatch: ControlRunEngine.DispatchCheck,
        prepareDriveFocus: @MainActor () async throws -> Void,
        revalidateAfterFocus: @MainActor () throws -> Void
    ) async throws -> (ControlExecutionMethod, ControlEffect) {
        guard !text.isEmpty, text.utf8.prefix(16_385).count <= 16_384 else {
            throw SaysoError.invalidAction("Text input must be 1 to 16,384 UTF-8 bytes")
        }
        let root = AXUIElementCreateApplication(application.processIdentifier)
        guard ControlAXMessaging.applyTimeout(to: root) else { throw SaysoError.staleTarget }
        let window = copyElement(kAXFocusedWindowAttribute as CFString, from: root)
        let field: AXUIElement
        if let element {
            guard let window,
                  let candidate = capturedCandidates(
                    in: window, processIdentifier: application.processIdentifier,
                    windowTitle: stringAttribute(kAXTitleAttribute as CFString, from: window) ?? ""
                  ).first(where: {
                    $0.candidate.id.rawValue == element.id && $0.candidate.title == element.title
                        && $0.candidate.state.isSelectable
                  }) else {
                throw SaysoError.staleTarget
            }
            field = candidate.element
        } else if let focused = copyElement(kAXFocusedUIElementAttribute as CFString, from: root) {
            field = focused
        } else {
            throw SaysoError.staleTarget
        }
        guard ControlActionEvents.ownsAXElement(field, pid: application.processIdentifier) else {
            throw SaysoError.staleTarget
        }
        let role = stringAttribute(kAXRoleAttribute as CFString, from: field) ?? ""
        try AXDesktopController.deliverToVerifiedFocus(role: role, title: title(for: field), expectedRole: expectedRole, expectedTitle: expectedTitle) {}
        let subrole = stringAttribute(kAXSubroleAttribute as CFString, from: field) ?? ""
        guard !AXCandidateCapturePolicy.isProtected(role: role, subrole: subrole) else {
            throw SaysoError.protectedTarget
        }
        guard ["AXTextField", "AXTextArea", "AXComboBox"].contains(role),
              boolAttribute(kAXEnabledAttribute as CFString, from: field, defaultValue: true),
              ControlAXMessaging.applyTimeout(to: field) else {
            throw SaysoError.invalidAction("Target cannot accept text")
        }

        func isFocused() -> Bool {
            guard let focused = copyElement(kAXFocusedUIElementAttribute as CFString, from: root) else { return false }
            return CFEqual(field, focused)
        }

        func validateField(requireFocus: Bool) throws {
            guard !application.isTerminated,
                  let window, let currentWindow = copyElement(kAXFocusedWindowAttribute as CFString, from: root),
                  CFEqual(window, currentWindow),
                  ControlActionEvents.ownsAXElement(field, pid: application.processIdentifier),
                  let currentRole = stringAttribute(kAXRoleAttribute as CFString, from: field), currentRole == role,
                  boolAttribute(kAXEnabledAttribute as CFString, from: field, defaultValue: true)
            else { throw SaysoError.staleTarget }
            guard !AXCandidateCapturePolicy.isProtected(
                role: currentRole, subrole: stringAttribute(kAXSubroleAttribute as CFString, from: field) ?? ""
            ) else { throw SaysoError.protectedTarget }
            if requireFocus {
                guard isFocused(),
                      mode != .drive || NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier
                else { throw SaysoError.staleTarget }
            }
        }

        func fieldValue() -> String? {
            guard (try? validateField(requireFocus: false)) != nil else { return nil }
            return stringAttribute(kAXValueAttribute as CFString, from: field)
        }

        func selection() -> NSRange? {
            guard let value = copyAttribute(kAXSelectedTextRangeAttribute as CFString, from: field),
                  CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            var range = CFRange(location: 0, length: 0)
            guard AXValueGetValue(value as! AXValue, .cfRange, &range),
                  range.location >= 0, range.length >= 0, range.location <= Int.max - range.length else { return nil }
            return NSRange(location: range.location, length: range.length)
        }

        let selectedText = kAXSelectedTextAttribute as CFString
        var settable = DarwinBoolean(false)
        let capability = AXUIElementIsAttributeSettable(field, selectedText, &settable)
        if capability == .success && settable.boolValue {
            try revalidate()
            let priorValue = fieldValue()
            let priorSelection = selection()
            try validateField(requireFocus: false)
            try checkDispatch()
            let result = AXUIElementSetAttributeValue(field, selectedText, text as CFString)
            switch result {
            case .success:
                let effect = await ControlActionEvents.observeTextField(
                    before: priorValue, requested: text, selection: priorSelection, read: fieldValue
                )
                return (effect == .observed ? .accessibility : .accessibilityUnconfirmed, effect)
            case .cannotComplete:
                return (.accessibilityUnconfirmed, .unknown)
            case .attributeUnsupported, .notImplemented:
                break
            default:
                throw SaysoError.invalidAction("Target rejected text")
            }
        } else if capability != .success && capability != .attributeUnsupported && capability != .notImplemented {
            throw SaysoError.staleTarget
        }

        // PID keyboard delivery follows the target application's focused field.
        guard text.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }) else { throw SaysoError.invalidAction("Targeted typing does not send control characters") }
        var chunks = [""]
        for character in text {
            let count = character.utf16.count
            guard count <= 20 else { throw SaysoError.invalidAction("Text input character is too long") }
            if chunks[chunks.count - 1].utf16.count + count > 20 { chunks.append("") }
            chunks[chunks.count - 1].append(character)
        }
        let events = try chunks.map { try ControlActionEvents.key(0, text: $0) }
        try ControlActionEvents.verifyCanPost()
        guard let window else { throw SaysoError.staleTarget }
        let mayChangeFocus = mode == .drive && element != nil
        if mode == .drive, NSWorkspace.shared.frontmostApplication?.processIdentifier != application.processIdentifier
            || mayChangeFocus && !isFocused() {
            try await prepareDriveFocus()
        }
        try revalidate()
        try ControlActionEvents.ensureTextFocus(
            mayChange: mayChangeFocus, isFocused: isFocused, requestFocus: {
                guard let currentWindow = copyElement(kAXFocusedWindowAttribute as CFString, from: root),
                      CFEqual(window, currentWindow),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier else {
                    throw SaysoError.staleTarget
                }
                try checkDispatch()
                guard AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
                    throw SaysoError.staleTarget
                }
            }, verifyChange: {
                try revalidateAfterFocus()
                guard let currentWindow = copyElement(kAXFocusedWindowAttribute as CFString, from: root),
                      CFEqual(window, currentWindow),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier else {
                    throw SaysoError.staleTarget
                }
            }
        )
        let valueBeforeKeys = fieldValue()
        let selectionBeforeKeys = selection()
        let target = ControlActionEvents.Destination.process(application.processIdentifier, window: nil)
        let delivery = try await ControlActionEvents.performKeyPairs(events, to: target, revalidate: { _ in
            try checkDispatch()
            try validateField(requireFocus: true)
            try checkDispatch()
        })
        guard delivery == .sent else { return (.pidEventUnconfirmed, .unknown) }
        let effect = await ControlActionEvents.observeTextField(
            before: valueBeforeKeys, requested: text, selection: selectionBeforeKeys, read: fieldValue
        )
        return (effect == .observed ? .pidEvent : .pidEventUnconfirmed, effect)
    }

    func scrollPoint(application: NSRunningApplication) throws -> CGPoint {
        let root = AXUIElementCreateApplication(application.processIdentifier)
        guard ControlAXMessaging.applyTimeout(to: root),
              let window = copyElement(kAXFocusedWindowAttribute as CFString, from: root),
              let point = clickableCentre(of: window), point.x.isFinite, point.y.isFinite else {
            throw SaysoError.staleTarget
        }
        return point
    }

    @MainActor
    func scrollWithAX(
        lines: Int, application: NSRunningApplication,
        revalidate: @MainActor () throws -> Void, checkDispatch: ControlRunEngine.DispatchCheck
    ) async throws -> ControlActionEvents.AXDelivery {
        let pid = application.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        guard ControlAXMessaging.applyTimeout(to: root),
              let window = copyElement(kAXFocusedWindowAttribute as CFString, from: root),
              let focused = copyElement(kAXFocusedUIElementAttribute as CFString, from: root) else {
            return .unsupported
        }
        let action = lines < 0 ? kAXIncrementAction : kAXDecrementAction
        var ancestor: AXUIElement? = focused
        for _ in 0..<Self.maximumPointerAncestors {
            guard let node = ancestor else { break }
            if let scrollbar = copyElement(kAXVerticalScrollBarAttribute as CFString, from: node),
               ControlAXMessaging.applyTimeout(to: scrollbar),
               supportsAction(action as String, on: scrollbar) {
                return try await ControlActionEvents.performAXSteps(abs(lines), revalidate: { first in
                    try checkDispatch()
                    if first { try revalidate() }
                    guard !application.isTerminated,
                          let currentWindow = copyElement(kAXFocusedWindowAttribute as CFString, from: root),
                          CFEqual(window, currentWindow),
                          let currentFocus = copyElement(kAXFocusedUIElementAttribute as CFString, from: root),
                          CFEqual(focused, currentFocus),
                          let currentScrollbar = copyElement(kAXVerticalScrollBarAttribute as CFString, from: node),
                          CFEqual(scrollbar, currentScrollbar), ControlActionEvents.ownsAXElement(scrollbar, pid: pid),
                          let role = stringAttribute(kAXRoleAttribute as CFString, from: currentFocus)
                    else { throw SaysoError.staleTarget }
                    guard !AXCandidateCapturePolicy.isProtected(
                        role: role, subrole: stringAttribute(kAXSubroleAttribute as CFString, from: currentFocus) ?? ""
                    ) else { throw SaysoError.protectedTarget }
                    try checkDispatch()
                }) {
                    AXUIElementPerformAction(scrollbar, action as CFString)
                }
            }
            ancestor = copyElement(kAXParentAttribute as CFString, from: node)
        }
        return .unsupported
    }

    @MainActor
    func routeClick(
        _ id: DesktopCandidateID, application: NSRunningApplication, expectedTitle: String? = nil,
        mode: ControlExecutionMode, approved: Bool,
        checkPointerInput: ControlRunEngine.DispatchCheck?, revalidate: @MainActor () throws -> Void
    ) async throws -> (ControlExecutionMethod, ControlEffect) {
        let target = try pointerTarget(id, application: application)
        let root = AXUIElementCreateSystemWide()
        guard expectedTitle == nil || title(for: target.element) == expectedTitle else { throw SaysoError.staleTarget }
        let hit = try hitDecision(target: target.element, in: root, at: target.point)
        try revalidate()
        switch hit {
        case .covered:
            throw SaysoError.staleTarget
        case .accessibilitySelection:
            let changed = try select(candidateID: id, application: application, expectedTitle: expectedTitle)
            return (.accessibilitySelection, changed ? .observed : .alreadySatisfied)
        case .pointer:
            try ControlActionEvents.requireReviewedPointer(mode: mode, approved: approved)
            guard let checkPointerInput,
                  let window = ControlActionEvents.pointerWindow(ownedBy: application.processIdentifier, containing: [target.point])
            else { throw SaysoError.staleTarget }
            let down = try ControlActionEvents.mouse(.leftMouseDown, at: target.point)
            let up = try ControlActionEvents.mouse(.leftMouseUp, at: target.point)
            try ControlActionEvents.verifyCanPost()
            guard try hitDecision(target: target.element, in: root, at: target.point) == .pointer else {
                throw SaysoError.staleTarget
            }
            let selected = kAXSelectedAttribute as CFString
            let wasSelected = boolAttribute(selected, from: target.element, defaultValue: false)
            try revalidate()
            let current = try pointerTarget(id, application: application)
            guard CFEqual(current.window, target.window), CFEqual(current.element, target.element),
                  current.point == target.point,
                  try hitDecision(target: current.element, in: root, at: current.point) == .pointer,
                  ControlActionEvents.pointerWindow(ownedBy: application.processIdentifier, containing: [target.point]) == window
            else { throw SaysoError.staleTarget }
            try checkPointerInput()
            try checkPointerDispatch(application)
            ControlActionEvents.post(down, to: .hid)
            ControlActionEvents.post(up, to: .hid)
            let method: ControlExecutionMethod = .pointerClick
            if !wasSelected {
                for _ in 0..<5 {
                    do { try await Task.sleep(for: .milliseconds(50)) }
                    catch { break }
                    guard !application.isTerminated else { break }
                    if boolAttribute(selected, from: target.element, defaultValue: false) {
                        return (method, .observed)
                    }
                }
            }
            return (method, .unknown)
        }
    }

    @MainActor
    func routeDrag(
        source: DesktopCandidateID, destination: DesktopCandidateID,
        application: NSRunningApplication, mode: ControlExecutionMode, approved: Bool,
        checkPointerInput: ControlRunEngine.DispatchCheck?,
        beforeDown: @MainActor () throws -> Void, afterDown: @MainActor () throws -> Void
    ) async throws -> Bool {
        try ControlActionEvents.requireReviewedPointer(mode: mode, approved: approved)
        guard source != destination, let checkPointerInput else { throw SaysoError.staleTarget }
        let start = try pointerTarget(source, application: application)
        let end = try pointerTarget(destination, application: application)
        let root = AXUIElementCreateSystemWide()
        let lift = CGPoint(
            x: start.point.x + (end.point.x - start.point.x) * 0.25,
            y: start.point.y + (end.point.y - start.point.y) * 0.25
        )
        let points = [start.point, lift, end.point]
        guard CFEqual(start.window, end.window), start.point != end.point,
              let window = ControlActionEvents.pointerWindow(ownedBy: application.processIdentifier, containing: points)
        else { throw SaysoError.staleTarget }

        func verifyTargets(held: Bool) throws {
            let currentStart = try pointerTarget(source, application: application)
            let currentEnd = try pointerTarget(destination, application: application)
            guard CFEqual(start.window, currentStart.window), CFEqual(start.window, currentEnd.window),
                  CFEqual(start.element, currentStart.element), currentStart.point == start.point,
                  CFEqual(end.element, currentEnd.element), currentEnd.point == end.point,
                  try hitDecision(target: currentStart.element, in: root, at: start.point) == .pointer,
                  try hitDecision(target: currentEnd.element, in: root, at: end.point) == .pointer,
                  try hitsWindow(start.window, in: root, at: lift),
                  ControlActionEvents.pointerWindow(ownedBy: application.processIdentifier, containing: points) == window
            else { throw SaysoError.staleTarget }
            try checkPointerInput()
            try checkPointerDispatch(application, requireReleasedButtons: !held)
        }

        try ControlActionEvents.verifyCanPost()
        // PID mouse events reached the target window without usable local coordinates.
        return try await ControlActionEvents.reviewedDrag(
            from: start.point, through: lift, to: end.point, mode: mode, approved: approved,
            beforeDown: {
                try beforeDown()
                try verifyTargets(held: false)
            },
            validateHeld: {
                try afterDown()
                try verifyTargets(held: true)
            }
        )
    }

    private func pointerTarget(
        _ id: DesktopCandidateID, application: NSRunningApplication
    ) throws -> (element: AXUIElement, point: CGPoint, window: AXUIElement) {
        let root = AXUIElementCreateApplication(application.processIdentifier)
        guard ControlAXMessaging.applyTimeout(to: root),
              let window = copyElement(kAXFocusedWindowAttribute as CFString, from: root),
              let target = capturedCandidates(
                in: window, processIdentifier: application.processIdentifier,
                windowTitle: stringAttribute(kAXTitleAttribute as CFString, from: window) ?? ""
              ).first(where: { $0.candidate.id == id && $0.candidate.state.isPointerTarget }),
              let point = clickableCentre(of: target.element),
              point.x.isFinite, point.y.isFinite else { throw SaysoError.staleTarget }
        return (target.element, point, window)
    }

    private func checkPointerDispatch(_ app: NSRunningApplication, requireReleasedButtons: Bool = true) throws {
        try Task.checkCancellation()
        guard !app.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            throw SaysoError.staleTarget
        }
        if requireReleasedButtons {
            guard ![CGMouseButton.left, .right, .center].contains(where: {
                CGEventSource.buttonState(.hidSystemState, button: $0)
            }) else { throw SaysoError.staleTarget }
        }
    }

}

public enum PointerRowHitDecision: Equatable, Sendable {
    case pointer
    case accessibilitySelection
    case covered
}

public final class AXCandidateCapture: @unchecked Sendable {
    public let limits: AXCandidateCaptureLimits
    private static let maximumPointerAncestors = 32

    public init(limits: AXCandidateCaptureLimits = .init()) {
        self.limits = limits
    }

    public func capture(application targetApplication: NSRunningApplication? = nil) throws -> DesktopCandidateSnapshot {
        guard AXIsProcessTrusted() else { throw SaysoError.permissionDenied("Accessibility") }
        guard let app = targetApplication ?? NSWorkspace.shared.frontmostApplication else {
            throw SaysoError.unavailable("Frontmost application")
        }

        let application = AXUIElementCreateApplication(app.processIdentifier)
        let window = copyElement(kAXFocusedWindowAttribute as CFString, from: application)
        let windowTitle = window.flatMap { stringAttribute(kAXTitleAttribute as CFString, from: $0) } ?? ""
        let captured = window.map {
            capturedCandidates(in: $0, processIdentifier: app.processIdentifier, windowTitle: windowTitle)
        } ?? []
        let observations = window.map { capturedObservations(in: $0) } ?? []

        return DesktopCandidateSnapshot(
            processIdentifier: app.processIdentifier,
            applicationName: app.localizedName ?? "Unknown",
            windowTitle: windowTitle,
            candidates: captured.map(\.candidate),
            observations: observations
        )
    }

    public func press(candidateID: DesktopCandidateID, application targetApplication: NSRunningApplication, expectedTitle: String? = nil) throws {
        guard try performPress(candidateID: candidateID, application: targetApplication, expectedTitle: expectedTitle) else {
            throw SaysoError.invalidAction("The effect of AX press is unknown")
        }
    }

    func performPress(candidateID: DesktopCandidateID, application targetApplication: NSRunningApplication, expectedTitle: String? = nil) throws -> Bool {
        guard AXIsProcessTrusted() else { throw SaysoError.permissionDenied("Accessibility") }
        let application = AXUIElementCreateApplication(targetApplication.processIdentifier)
        guard let window = copyElement(kAXFocusedWindowAttribute as CFString, from: application) else {
            throw SaysoError.staleTarget
        }
        let windowTitle = stringAttribute(kAXTitleAttribute as CFString, from: window) ?? ""
        guard let target = capturedCandidates(
            in: window,
            processIdentifier: targetApplication.processIdentifier,
            windowTitle: windowTitle
        ).first(where: { $0.candidate.id == candidateID }),
              expectedTitle == nil || target.candidate.title == expectedTitle, target.candidate.state.isTargetable else {
            throw SaysoError.staleTarget
        }
        guard ControlAXMessaging.applyTimeout(to: target.element) else { throw SaysoError.staleTarget }
        try Task.checkCancellation()
        switch AXUIElementPerformAction(target.element, kAXPressAction as CFString) {
        case .success:
            return true
        case .cannotComplete:
            return false
        default:
            throw SaysoError.invalidAction("Visible control rejected click")
        }
    }

    public func focus(candidateID: DesktopCandidateID, application targetApplication: NSRunningApplication, expectedTitle: String? = nil) throws {
        guard AXIsProcessTrusted() else { throw SaysoError.permissionDenied("Accessibility") }
        let application = AXUIElementCreateApplication(targetApplication.processIdentifier)
        guard let window = copyElement(kAXFocusedWindowAttribute as CFString, from: application) else {
            throw SaysoError.staleTarget
        }
        let windowTitle = stringAttribute(kAXTitleAttribute as CFString, from: window) ?? ""
        guard let target = capturedCandidates(
            in: window,
            processIdentifier: targetApplication.processIdentifier,
            windowTitle: windowTitle
        ).first(where: { $0.candidate.id == candidateID }),
              expectedTitle == nil || target.candidate.title == expectedTitle,
              target.candidate.state.isSelectable else {
            throw SaysoError.staleTarget
        }
        try ControlAXMessaging.write(
            settingTimeout: ControlAXMessaging.applyTimeout(to: target.element),
            rejection: "Visible field rejected focus"
        ) {
            AXUIElementSetAttributeValue(target.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
    }

    public func select(candidateID: DesktopCandidateID, application targetApplication: NSRunningApplication, expectedTitle: String? = nil) throws -> Bool {
        guard AXIsProcessTrusted() else { throw SaysoError.permissionDenied("Accessibility") }
        let application = AXUIElementCreateApplication(targetApplication.processIdentifier)
        guard let window = copyElement(kAXFocusedWindowAttribute as CFString, from: application) else {
            throw SaysoError.staleTarget
        }
        let windowTitle = stringAttribute(kAXTitleAttribute as CFString, from: window) ?? ""
        guard let target = capturedCandidates(
            in: window,
            processIdentifier: targetApplication.processIdentifier,
            windowTitle: windowTitle
        ).first(where: { $0.candidate.id == candidateID }),
              expectedTitle == nil || target.candidate.title == expectedTitle,
              target.candidate.state.isSelectionTarget else {
            throw SaysoError.staleTarget
        }
        guard !boolAttribute(kAXSelectedAttribute as CFString, from: target.element, defaultValue: false) else {
            return false
        }
        try ControlAXMessaging.write(
            settingTimeout: ControlAXMessaging.applyTimeout(to: target.element),
            rejection: "Visible row rejected selection",
            verify: { boolAttribute(kAXSelectedAttribute as CFString, from: target.element, defaultValue: false) }
        ) {
            AXUIElementSetAttributeValue(target.element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        }
        return true
    }

    /// Clicks only an exact, still-visible row whose centre resolves back to that row.
    @MainActor
    public func click(
        candidateID: DesktopCandidateID, application targetApplication: NSRunningApplication,
        expectedTitle: String? = nil, approved: Bool = false,
        checkDispatch: ControlRunEngine.DispatchCheck = { try Task.checkCancellation() },
        checkPointerInput: ControlRunEngine.DispatchCheck? = nil
    ) async throws -> PointerRowActivation {
        guard AXIsProcessTrusted() else { throw SaysoError.permissionDenied("Accessibility") }
        let (method, effect) = try await routeClick(
            candidateID, application: targetApplication, expectedTitle: expectedTitle,
            mode: .drive, approved: approved, checkPointerInput: checkPointerInput, revalidate: checkDispatch
        )
        if method == .accessibilitySelection { return .accessibilitySelection }
        return effect == .observed ? .pointerSelectionChanged : .pointerWithoutSelectionEvidence
    }

    private struct CapturedCandidate {
        let candidate: DesktopCandidate
        let element: AXUIElement
    }

    private func capturedCandidates(
        in root: AXUIElement,
        processIdentifier: Int32,
        windowTitle: String
    ) -> [CapturedCandidate] {
        struct PendingNode {
            let element: AXUIElement
            let ancestry: [Int]
            let depth: Int
            let visibleClip: CGRect?
        }

        var pending = [PendingNode(element: root, ancestry: [], depth: 0, visibleClip: frame(of: root))]
        var index = 0
        var visited = 0
        var captured = [CapturedCandidate]()
        var deferredSelectionCandidates = [CapturedCandidate]()

        while index < pending.count,
              visited < limits.maximumNodes,
              captured.count < limits.maximumCandidates {
            let node = pending[index]
            index += 1
            visited += 1
            let nodeFrame = frame(of: node.element)
            let visibleClip = AXCandidateCapturePolicy.visibleClip(parent: node.visibleClip, frame: nodeFrame)

            let role = stringAttribute(kAXRoleAttribute as CFString, from: node.element) ?? ""
            let subrole = stringAttribute(kAXSubroleAttribute as CFString, from: node.element) ?? ""
            let protected = AXCandidateCapturePolicy.isProtected(role: role, subrole: subrole)
            if protected { continue }

            let identifier = stringAttribute(kAXIdentifierAttribute as CFString, from: node.element)
            let title = title(for: node.element)
            let supportsPress = supportsAction(kAXPressAction as String, on: node.element)
            let supportsFocus = attributeIsSettable(kAXFocusedAttribute as CFString, on: node.element)
            let supportsSelection = [kAXRowRole as String, kAXCellRole as String].contains(role)
                && attributeIsSettable(kAXSelectedAttribute as CFString, on: node.element)
            let hasClickableFrame = supportsSelection && nodeFrame.map {
                AXCandidateCapturePolicy.isCentreVisible(frame: $0, in: visibleClip)
            } == true
            let isEnabled = boolAttribute(kAXEnabledAttribute as CFString, from: node.element, defaultValue: true)

            if AXCandidateCapturePolicy.includesCandidate(
                role: role,
                title: title,
                identifier: identifier,
                supportsPress: supportsPress,
                supportsFocus: supportsFocus,
                supportsSelection: supportsSelection,
                isProtected: protected
            ) {
                let candidate = DesktopCandidate(
                    id: .init(
                        processIdentifier: processIdentifier,
                        windowTitle: windowTitle,
                        role: role,
                        identifier: identifier,
                        ancestry: node.ancestry
                    ),
                    role: role,
                    title: title,
                    identifier: identifier,
                    state: .init(
                        isEnabled: isEnabled,
                        supportsPress: supportsPress,
                        supportsFocus: supportsFocus,
                        supportsSelection: supportsSelection,
                        supportsPointerClick: hasClickableFrame,
                        isProtected: false
                    )
                )
                let capturedCandidate = CapturedCandidate(candidate: candidate, element: node.element)
                if AXCandidateCapturePolicy.defersSelectionCandidate(
                    supportsPress: supportsPress,
                    supportsFocus: supportsFocus,
                    supportsSelection: supportsSelection
                ) {
                    deferredSelectionCandidates.append(capturedCandidate)
                } else {
                    captured.append(capturedCandidate)
                }
            }

            guard node.depth < limits.maximumDepth else { continue }
            let children = copyAttribute(kAXChildrenAttribute as CFString, from: node.element) as? [AXUIElement] ?? []
            let remaining = limits.maximumNodes - visited - (pending.count - index)
            let paths = AXCandidateCapturePolicy.childPaths(
                from: node.ancestry,
                childCount: children.count,
                remainingNodeCapacity: remaining
            )
            pending += zip(children, paths).map { child, ancestry in
                PendingNode(element: child, ancestry: ancestry, depth: node.depth + 1, visibleClip: visibleClip)
            }
        }

        let remaining = limits.maximumCandidates - captured.count
        if remaining > 0 {
            captured.append(contentsOf: deferredSelectionCandidates.prefix(remaining))
        }
        return captured
    }

    private func capturedObservations(in root: AXUIElement) -> [String] {
        struct PendingNode {
            let element: AXUIElement
            let depth: Int
        }

        let windowFrame = frame(of: root)
        var pending = [PendingNode(element: root, depth: 0)]
        var index = 0
        var visited = 0
        var observations: [String] = []
        var seen: Set<String> = []

        while index < pending.count, visited < limits.maximumNodes, observations.count < 40 {
            let node = pending[index]
            index += 1
            visited += 1
            let nodeFrame = frame(of: node.element)
            let role = stringAttribute(kAXRoleAttribute as CFString, from: node.element) ?? ""
            let subrole = stringAttribute(kAXSubroleAttribute as CFString, from: node.element) ?? ""
            let isProtected = AXCandidateCapturePolicy.isProtected(role: role, subrole: subrole)
            if nodeFrame.map({ AXCandidateCapturePolicy.isCentreVisible(frame: $0, in: windowFrame) }) == true,
               let observation = AXCandidateCapturePolicy.visibleObservation(
                   role: role,
                   value: stringAttribute(kAXValueAttribute as CFString, from: node.element),
                   isProtected: isProtected,
                   isValueSettable: attributeIsSettable(kAXValueAttribute as CFString, on: node.element)
               ), seen.insert(observation).inserted {
                observations.append(observation)
            }

            guard !isProtected, node.depth < limits.maximumDepth + 2 else { continue }
            let children = copyAttribute(kAXChildrenAttribute as CFString, from: node.element) as? [AXUIElement] ?? []
            let remaining = limits.maximumNodes - visited - (pending.count - index)
            pending += children.prefix(max(0, remaining)).map {
                PendingNode(element: $0, depth: node.depth + 1)
            }
        }
        return observations
    }

    func title(for element: AXUIElement) -> String {
        AXCandidateCapturePolicy.controlTitle(
            title: stringAttribute(kAXTitleAttribute as CFString, from: element),
            description: stringAttribute(kAXDescriptionAttribute as CFString, from: element)
        )
    }

    private func supportsAction(_ action: String, on element: AXUIElement) -> Bool {
        var names: CFArray?
        guard ControlAXMessaging.applyTimeout(to: element),
              AXUIElementCopyActionNames(element, &names) == .success else { return false }
        return (names as? [String] ?? []).contains(action)
    }

    private func attributeIsSettable(_ attribute: CFString, on element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return ControlAXMessaging.applyTimeout(to: element)
            && AXUIElementIsAttributeSettable(element, attribute, &settable) == .success && settable.boolValue
    }

    private func boolAttribute(_ attribute: CFString, from element: AXUIElement, defaultValue: Bool) -> Bool {
        (copyAttribute(attribute, from: element) as? NSNumber)?.boolValue ?? defaultValue
    }

    private func stringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        (copyAttribute(attribute, from: element) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func copyAttribute(_ attribute: CFString, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard ControlAXMessaging.applyTimeout(to: element),
              AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value
    }

    private func copyElement(_ attribute: CFString, from element: AXUIElement) -> AXUIElement? {
        guard let value = copyAttribute(attribute, from: element),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func clickableCentre(of element: AXUIElement) -> CGPoint? {
        guard let frame = frame(of: element) else { return nil }
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func hitElement(in root: AXUIElement, at point: CGPoint) throws -> AXUIElement {
        var element: AXUIElement?
        let hit = try ControlAXMessaging.withTimeout(using: root) {
            AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &element)
        }
        guard hit == .success, let deepest = element else {
            throw SaysoError.invalidAction("Visible row no longer accepts clicks")
        }
        return deepest
    }

    private func hitsWindow(_ window: AXUIElement, in root: AXUIElement, at point: CGPoint) throws -> Bool {
        var node = try hitElement(in: root, at: point)
        if let hitWindow = copyElement(kAXWindowAttribute as CFString, from: node) {
            return CFEqual(window, hitWindow)
        }
        for _ in 0..<Self.maximumPointerAncestors {
            if CFEqual(window, node) { return true }
            guard let parent = copyElement(kAXParentAttribute as CFString, from: node) else { break }
            node = parent
        }
        return false
    }

    private func hitDecision(target: AXUIElement, in root: AXUIElement, at point: CGPoint) throws -> PointerRowHitDecision {
        let deepest = try hitElement(in: root, at: point)
        guard !CFEqual(deepest, target) else { return .pointer }

        var ancestor = deepest
        var hasInteractiveDescendant = false
        for _ in 0..<Self.maximumPointerAncestors {
            hasInteractiveDescendant = hasInteractiveDescendant
                || supportsAction(kAXPressAction as String, on: ancestor)
                || attributeIsSettable(kAXFocusedAttribute as CFString, on: ancestor)
            guard let parent = copyElement(kAXParentAttribute as CFString, from: ancestor) else { break }
            if CFEqual(parent, target) {
                return AXCandidateCapturePolicy.pointerHitDecision(
                    hasInteractiveDescendant: hasInteractiveDescendant
                )
            }
            ancestor = parent
        }
        return .covered
    }

    private func pointAttribute(_ attribute: CFString, from element: AXUIElement) -> CGPoint? {
        guard let value = copyAttribute(attribute, from: element),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    private func sizeAttribute(_ attribute: CFString, from element: AXUIElement) -> CGSize? {
        guard let value = copyAttribute(attribute, from: element),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let position = pointAttribute(kAXPositionAttribute as CFString, from: element),
              let size = sizeAttribute(kAXSizeAttribute as CFString, from: element),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: position, size: size)
    }
}
