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
              target.candidate.state.isTargetable else {
            throw SaysoError.staleTarget
        }
        try ControlAXMessaging.write(
            settingTimeout: ControlAXMessaging.applyTimeout(to: target.element),
            rejection: "Visible control rejected click"
        ) {
            AXUIElementPerformAction(target.element, kAXPressAction as CFString)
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
        expectedTitle: String? = nil, checkDispatch: ControlRunEngine.DispatchCheck = { try Task.checkCancellation() }
    ) async throws -> PointerRowActivation {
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
              target.candidate.state.isPointerTarget,
              let centre = clickableCentre(of: target.element) else {
            throw SaysoError.staleTarget
        }

        let systemWide = AXUIElementCreateSystemWide()
        switch try hitDecision(target: target.element, in: systemWide, at: centre) {
        case .covered:
            throw SaysoError.invalidAction("Visible row is covered")
        case .accessibilitySelection:
            try checkDispatch()
            _ = try select(candidateID: candidateID, application: targetApplication, expectedTitle: expectedTitle)
            return .accessibilitySelection
        case .pointer:
            break
        }

        let originalPointer = CGEvent(source: nil)?.location
        defer {
            if (try? checkDispatch()) != nil,
               let originalPointer,
               let currentPointer = CGEvent(source: nil)?.location,
               abs(currentPointer.x - centre.x) <= 1,
               abs(currentPointer.y - centre.y) <= 1 {
                CGWarpMouseCursorPosition(originalPointer)
            }
        }
        try checkDispatch()
        try postPointerMove(to: centre)
        try await Task.sleep(for: .milliseconds(50))
        try checkDispatch()

        guard expectedTitle == nil || title(for: target.element) == expectedTitle else {
            throw SaysoError.staleTarget
        }
        let wasSelected = boolAttribute(kAXSelectedAttribute as CFString, from: target.element, defaultValue: false)
        if !(try await postPointerClick(
            at: centre, target: target.element, systemWide: systemWide, checkDispatch: checkDispatch
        )) {
            try checkDispatch()
            _ = try select(candidateID: candidateID, application: targetApplication, expectedTitle: expectedTitle)
            return .accessibilitySelection
        }
        guard !wasSelected else { return .pointerWithoutSelectionEvidence }
        for _ in 0..<5 {
            try? await Task.sleep(for: .milliseconds(50))
            if boolAttribute(kAXSelectedAttribute as CFString, from: target.element, defaultValue: false) {
                return .pointerSelectionChanged
            }
        }
        return .pointerWithoutSelectionEvidence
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

    private func hitDecision(target: AXUIElement, in root: AXUIElement, at point: CGPoint) throws -> PointerRowHitDecision {
        var element: AXUIElement?
        let hit = try ControlAXMessaging.withTimeout(using: root) {
            AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &element)
        }
        guard hit == .success, let deepest = element else {
            throw SaysoError.invalidAction("Visible row no longer accepts clicks")
        }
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

    private func postPointerMove(to point: CGPoint) throws {
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else {
            throw SaysoError.unavailable("Pointer event")
        }
        event.flags = []
        ControlEventOrigin.markAsSayso(event)
        event.post(tap: .cghidEventTap)
    }

    @MainActor
    private func postPointerClick(
        at point: CGPoint, target: AXUIElement, systemWide: AXUIElement, checkDispatch: ControlRunEngine.DispatchCheck
    ) async throws -> Bool {
        switch try hitDecision(target: target, in: systemWide, at: point) {
        case .covered:
            throw SaysoError.invalidAction("Visible row changed before click")
        case .accessibilitySelection:
            return false
        case .pointer:
            break
        }
        guard let mouseDown = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: point,
            mouseButton: .left
        ), let mouseUp = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseUp,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else {
            throw SaysoError.unavailable("Pointer event")
        }
        mouseDown.flags = []
        mouseUp.flags = []
        mouseDown.setIntegerValueField(.mouseEventClickState, value: 1)
        mouseUp.setIntegerValueField(.mouseEventClickState, value: 1)
        ControlEventOrigin.markAsSayso(mouseDown)
        ControlEventOrigin.markAsSayso(mouseUp)
        try checkDispatch()
        mouseDown.post(tap: .cghidEventTap)
        // Always release a posted down, including after takeover or cancellation.
        try? await Task.sleep(for: .milliseconds(15))
        mouseUp.post(tap: .cghidEventTap)
        return true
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
