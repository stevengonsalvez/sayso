import AppKit
import ApplicationServices
import Carbon
@preconcurrency import ScreenCaptureKit

@MainActor
public enum ControlWindowCapture {
    /// Resolve only the focused window of the chosen process. A geometry collision refuses the binding.
    public static func bindFocusedWindow(of application: NSRunningApplication) async throws -> ControlWindowBinding {
        let pid = application.processIdentifier
        guard !application.isTerminated, application.activationPolicy == .regular,
              let bundleID = application.bundleIdentifier,
              let start = TextOutputTargetIdentity.processStartTime(of: pid) else {
            throw ControlPerceptionError.unavailable
        }
        let windowID = try await checkAX { try focusedWindow(pid: pid).2 }
        guard TextOutputTargetIdentity.processStartTime(of: pid) == start else {
            throw ControlPerceptionError.staleWindow
        }
        return ControlWindowBinding(
            processIdentifier: pid, processStart: start, windowID: windowID, bundleIdentifier: bundleID
        )
    }

    public static func activateVisualCaptureTarget(_ binding: ControlWindowBinding) async throws {
        _ = try await inspect(binding, .identity)
        let pid = binding.processIdentifier
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            guard let app = NSRunningApplication(processIdentifier: pid), app.activate() else {
                throw ControlPerceptionError.staleWindow
            }
            for _ in 0..<8 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
                try await Task.sleep(for: .milliseconds(125))
            }
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw ControlPerceptionError.staleWindow
        }
        _ = try await inspect(binding, .identity)
    }

    static func isVisualTargetFrontmost(_ binding: ControlWindowBinding) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        return app.processIdentifier == binding.processIdentifier && app.bundleIdentifier == binding.bundleIdentifier
            && TextOutputTargetIdentity.processStartTime(of: binding.processIdentifier) == binding.processStart
    }


    static func postVisualClick(
        to reviewedWindow: ControlPerception.Window, at point: CGPoint, targetLabel _: String,
        verifyAccess: @MainActor () throws -> Void
    ) throws {
        let binding = reviewedWindow.binding
        try ControlActionEvents.reviewedClick(at: point, mode: .drive, approved: true, beforeDown: {
            try verifyAccess()
            guard !IsSecureEventInputEnabled(), isVisualTargetFrontmost(binding),
                  reviewedWindow.bounds.contains(point), topWindowMatches(reviewedWindow, at: point),
                  let window = ControlActionEvents.pointerWindow(ownedBy: binding.processIdentifier, containing: [point]),
                  window.id == binding.windowID, window.bounds == reviewedWindow.bounds else {
                throw ControlPerceptionError.staleWindow
            }
            try ControlActionEvents.requireReleasedPointerButtons()
        })
    }

    static func verifyVisualHit(
        _ window: ControlPerception.Window, at point: CGPoint, targetLabel: String
    ) async throws -> String {
        let binding = window.binding
        let pid = binding.processIdentifier
        guard window.bounds.contains(point), isVisualTargetFrontmost(binding), topWindowMatches(window, at: point) else {
            throw ControlPerceptionError.staleWindow
        }
        let verifiedLabel = try await checkAX {
            let (_, axWindow, id, bounds) = try focusedWindow(pid: pid)
            guard id == binding.windowID, bounds == window.bounds else { throw ControlPerceptionError.staleWindow }
            let systemWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemWide, 0.15)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
                  var node = hit else { throw ControlVisionError.unverifiedPoint }

            let deadline = ContinuousClock.now + .milliseconds(350)
            var matchedLabel: String?
            for _ in 0..<32 {
                guard ContinuousClock.now < deadline else { throw ControlVisionError.unverifiedPoint }
                try checkRole(node, pid: pid)
                if CFEqual(node, axWindow) {
                    guard let matchedLabel else { throw ControlVisionError.unverifiedPoint }
                    return matchedLabel
                }
                try requireNoninteractiveVisualHit(node)
                if let label = try staticTextLabel(node),
                   label.compare(targetLabel, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
                    matchedLabel = label
                }
                guard let parent = try optionalElement(kAXParentAttribute, from: node) else { break }
                node = parent
            }
            throw ControlVisionError.unverifiedPoint
        }
        guard isVisualTargetFrontmost(binding), topWindowMatches(window, at: point),
              !ControlPolicy.isDestructiveControlTitle(verifiedLabel) else {
            throw ControlVisionError.unverifiedPoint
        }
        return verifiedLabel
    }

    private nonisolated static func staticTextLabel(_ node: AXUIElement) throws -> String? {
        guard try attribute(kAXRoleAttribute, from: node) as? String == "AXStaticText" else { return nil }
        for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let value = try attribute(name, from: node) as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && trimmed.utf8.prefix(257).count <= 256 { return trimmed }
            }
        }
        return nil
    }

    private nonisolated static func requireNoninteractiveVisualHit(_ node: AXUIElement) throws {
        let passiveRoles: Set<String> = ["AXStaticText", "AXGroup", "AXLayoutArea", "AXScrollArea", "AXWebArea",
                                         "AXDocument", "AXUnknown", "AXSplitGroup"]
        guard let role = try attribute(kAXRoleAttribute, from: node) as? String, passiveRoles.contains(role) else {
            throw ControlVisionError.accessibilityTargetAvailable
        }
        var names: CFArray?
        let status = AXUIElementCopyActionNames(node, &names)
        let passiveActions: Set<String> = ["AXScrollToVisible", "AXScrollUp", "AXScrollDown", "AXScrollLeft", "AXScrollRight"]
        switch status {
        case .success:
            guard let actions = names as? [String], Set(actions).isSubset(of: passiveActions) else {
                throw ControlVisionError.accessibilityTargetAvailable
            }
        case .actionUnsupported:
            break
        default:
            throw ControlVisionError.unverifiedPoint
        }
        for name in [kAXFocusedAttribute, kAXValueAttribute, kAXSelectedAttribute] {
            var settable = DarwinBoolean(false)
            switch AXUIElementIsAttributeSettable(node, name as CFString, &settable) {
            case .success:
                if settable.boolValue { throw ControlVisionError.accessibilityTargetAvailable }
            case .attributeUnsupported:
                break
            default:
                throw ControlVisionError.unverifiedPoint
            }
        }
    }

    private static func topWindowMatches(_ window: ControlPerception.Window, at point: CGPoint) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        for info in windows {
            guard (info[kCGWindowAlpha as String] as? Double) != 0,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  bounds.contains(point) else { continue }
            return info[kCGWindowNumber as String] as? CGWindowID == window.binding.windowID
                && info[kCGWindowOwnerPID as String] as? pid_t == window.binding.processIdentifier && bounds == window.bounds
        }
        return false
    }

    static func inspect(
        _ binding: ControlWindowBinding, _ verification: ControlPerception.Verification
    ) async throws -> ControlPerception.Window {
        guard CGPreflightScreenCaptureAccess() else { throw ControlPerceptionError.screenPermissionRequired }
        let pid = binding.processIdentifier
        guard let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated,
              application.activationPolicy == .regular,
              application.bundleIdentifier == binding.bundleIdentifier,
              TextOutputTargetIdentity.processStartTime(of: pid) == binding.processStart else {
            throw ControlPerceptionError.staleWindow
        }
        let bounds = try await checkAX {
            try verifiedBounds(binding, verification: verification)
        }
        guard CGPreflightScreenCaptureAccess() else { throw ControlPerceptionError.screenPermissionRequired }
        var displays = [CGDirectDisplayID](repeating: 0, count: 2)
        var count: UInt32 = 0
        guard CGGetDisplaysWithRect(bounds, 2, &displays, &count) == .success, count == 1,
              CGDisplayBounds(displays[0]).contains(bounds),
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                      == displays[0]
              }) else { throw ControlPerceptionError.staleWindow }
        return ControlPerception.Window(
            binding: binding, bounds: bounds, displayID: displays[0], scale: screen.backingScaleFactor
        )
    }

    private static func checkAX<Value: Sendable>(
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) { try operation() }
        return try await withTaskCancellationHandler {
            let value = try await task.value
            try Task.checkCancellation()
            return value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func verifiedBounds(
        _ binding: ControlWindowBinding, verification: ControlPerception.Verification
    ) throws -> CGRect {
        let pid = binding.processIdentifier
        guard !IsSecureEventInputEnabled() else { throw ControlPerceptionError.secureInputActive }
        let (root, window, id, bounds) = try focusedWindow(pid: pid)
        guard id == binding.windowID else { throw ControlPerceptionError.staleWindow }
        let focused = try optionalElement(kAXFocusedUIElementAttribute, from: root)
        if let focused { try checkRole(focused, pid: pid) }
        if verification == .full { try checkSecureDescendants(of: window, pid: pid) }
        let (_, currentWindow, currentID, currentBounds) = try focusedWindow(pid: pid)
        let currentFocus = try optionalElement(kAXFocusedUIElementAttribute, from: root)
        guard CFEqual(currentWindow, window), currentID == id, currentBounds == bounds,
              currentFocus == focused,
              TextOutputTargetIdentity.processStartTime(of: pid) == binding.processStart else {
            throw ControlPerceptionError.staleWindow
        }
        if let currentFocus { try checkRole(currentFocus, pid: pid) }
        guard !IsSecureEventInputEnabled() else { throw ControlPerceptionError.secureInputActive }
        return bounds
    }

    static func screenshot(
        _ window: ControlPerception.Window, _ validate: @MainActor () async throws -> Void,
        _ authorize: @MainActor () throws -> Void
    ) async throws -> CGImage {
        guard CGPreflightScreenCaptureAccess() else { throw ControlPerceptionError.screenPermissionRequired }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let binding = window.binding
        guard let selected = content.windows.first(where: { $0.windowID == binding.windowID }),
              selected.isOnScreen, selected.windowLayer == 0, selected.frame == window.bounds,
              selected.owningApplication?.processID == binding.processIdentifier,
              selected.owningApplication?.bundleIdentifier == binding.bundleIdentifier else {
            throw ControlPerceptionError.staleWindow
        }
        // Freefall 0.2.0's MIT-licensed Private mode inspired fail-closed source selection.
        // https://github.com/walidboulanouar/freefall/blob/a6bd2ef7f8ec3f9546e16b10a73d0e1864678286/app/Sources/FreefallCore/CapturePlan.swift
        let filter = SCContentFilter(desktopIndependentWindow: selected)
        guard filter.contentRect.size == window.bounds.size,
              CGFloat(filter.pointPixelScale) == window.scale else {
            throw ControlPerceptionError.staleWindow
        }
        let nativeWidth = window.bounds.width * window.scale
        let nativeHeight = window.bounds.height * window.scale
        let ratio = min(1, 1024 / max(nativeWidth, nativeHeight))
        let width = max(1, Int((nativeWidth * ratio).rounded(.down)))
        let height = max(1, Int((nativeHeight * ratio).rounded(.down)))
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.preservesAspectRatio = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.showsCursor = false
        configuration.capturesAudio = false
        if #available(macOS 14.2, *) {
            configuration.includeChildWindows = false
        }

        try await validate()
        try authorize()
        // Cancelling the iterator drops a late framework callback without publishing its pixels.
        let (frames, continuation) = AsyncThrowingStream<CGImage, Error>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: .seconds(4))
            continuation.finish(throwing: ControlPerceptionError.unavailable)
        }
        defer { timeout.cancel() }
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, _ in
            if let image, image.width == width, image.height == height {
                continuation.yield(image)
                continuation.finish()
            } else {
                continuation.finish(throwing: ControlPerceptionError.unavailable)
            }
        }
        var iterator = frames.makeAsyncIterator()
        let image = try await iterator.next()
        try Task.checkCancellation()
        guard let image, CGPreflightScreenCaptureAccess() else {
            throw ControlPerceptionError.screenPermissionRequired
        }
        return image
    }

    private nonisolated static func focusedWindow(pid: pid_t) throws -> (AXUIElement, AXUIElement, CGWindowID, CGRect) {
        guard AXIsProcessTrusted() else { throw ControlPerceptionError.unavailable }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let window = try optionalElement(kAXFocusedWindowAttribute, from: root) else {
            throw ControlPerceptionError.staleWindow
        }
        AXUIElementSetMessagingTimeout(window, 0.15)
        var origin = CGPoint.zero
        var size = CGSize.zero
        let positionValue = try attribute(kAXPositionAttribute, from: window)
        let sizeValue = try attribute(kAXSizeAttribute, from: window)
        guard let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID(),
              AXValueGetValue(unsafeDowncast(positionValue, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(sizeValue, to: AXValue.self), .cgSize, &size),
              [origin.x, origin.y, size.width, size.height].allSatisfy(\.isFinite),
              size.width >= 1, size.height >= 1,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else {
            throw ControlPerceptionError.unavailable
        }
        let matches = windows.compactMap { info -> (CGWindowID, CGRect, Int)? in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  abs(bounds.minX - origin.x) <= 1, abs(bounds.minY - origin.y) <= 1,
                  abs(bounds.width - size.width) <= 1, abs(bounds.height - size.height) <= 1 else { return nil }
            return (id, bounds, info[kCGWindowSharingState as String] as? Int ?? 0)
        }
        guard matches.count == 1, let (id, bounds, sharing) = matches.first, sharing != 0 else {
            throw ControlPerceptionError.staleWindow
        }
        return (root, window, id, bounds)
    }

    private nonisolated static func checkSecureDescendants(of window: AXUIElement, pid: pid_t) throws {
        var pending = [window]
        var visited = Set<AXUIElement>()
        let deadline = ContinuousClock.now + .milliseconds(750)
        while let item = pending.popLast() {
            try Task.checkCancellation()
            guard visited.insert(item).inserted else { continue }
            guard visited.count <= 512, ContinuousClock.now < deadline else {
                throw ControlPerceptionError.verificationLimit
            }
            try checkRole(item, pid: pid)
            if let children = try attribute(kAXChildrenAttribute, from: item) {
                guard let elements = children as? [AXUIElement] else {
                    throw ControlPerceptionError.verificationUnavailable
                }
                guard pending.count + elements.count <= 512 else { throw ControlPerceptionError.verificationLimit }
                pending.append(contentsOf: elements)
            }
        }
        guard ContinuousClock.now < deadline else { throw ControlPerceptionError.verificationLimit }
    }

    private nonisolated static func checkRole(_ item: AXUIElement, pid: pid_t) throws {
        AXUIElementSetMessagingTimeout(item, 0.15)
        var owner: pid_t = 0
        guard AXUIElementGetPid(item, &owner) == .success, owner == pid,
              let role = try attribute(kAXRoleAttribute, from: item) as? String, !role.isEmpty else {
            throw ControlPerceptionError.verificationUnavailable
        }
        let subrole = try attribute(kAXSubroleAttribute, from: item) as? String ?? ""
        guard !AXCandidateCapturePolicy.isProtected(role: role, subrole: subrole) else {
            throw ControlPerceptionError.protectedContent
        }
    }

    private nonisolated static func attribute(_ name: String, from item: AXUIElement) throws -> CFTypeRef? {
        try Task.checkCancellation()
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(item, name as CFString, &value) {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        default: throw ControlPerceptionError.verificationUnavailable
        }
    }

    private nonisolated static func optionalElement(_ name: String, from item: AXUIElement) throws -> AXUIElement? {
        guard let value = try attribute(name, from: item) else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw ControlPerceptionError.verificationUnavailable
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}
