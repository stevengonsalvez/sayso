import ApplicationServices
import CoreGraphics
import Foundation

// Targeted mouse routing and event tagging inspired by Freefall (MIT).
// https://github.com/walidboulanouar/freefall/blob/38935eb473e61f1976d1522080972f3a8f081107/app/Sources/FreefallClient/EventPoster.swift
enum ControlActionEvents {
    enum Destination: Equatable {
        case process(pid_t, window: CGWindowID?)
        case hid
    }

    enum AXDelivery: Equatable {
        case sent, unsupported, uncertain
    }

    static func performAXSteps(_ count: Int, action: () -> AXError) throws -> AXDelivery {
        for index in 0..<count {
            if Task.isCancelled {
                if index == 0 { throw CancellationError() }
                return .uncertain
            }
            switch action() {
            case .success:
                continue
            case .actionUnsupported, .notImplemented:
                return index == 0 ? .unsupported : .uncertain
            default:
                return .uncertain
            }
        }
        return .sent
    }

    static func requireReviewedPointer(mode: ControlExecutionMode, approved: Bool) throws {
        guard mode == .drive, approved else {
            throw SaysoError.invalidAction("Pointer movement requires approved Drive control.")
        }
    }

    static func post(_ event: CGEvent, to destination: Destination) {
        ControlEventOrigin.markAsSayso(event)
        switch destination {
        case let .process(pid, window):
            if let window {
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
                event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
            }
            event.postToPid(pid)
        case .hid:
            event.post(tap: .cghidEventTap)
        }
    }

    struct PointerWindow: Equatable {
        let id: CGWindowID
        let bounds: CGRect
    }

    static func window(ownedBy pid: pid_t, containing points: [CGPoint]) -> CGWindowID? {
        pointerWindow(ownedBy: pid, containing: points)?.id
    }

    static func pointerWindow(ownedBy pid: pid_t, containing points: [CGPoint]) -> PointerWindow? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let matches = windows.compactMap { window -> PointerWindow? in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  points.allSatisfy(frame.contains),
                  let id = window[kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID else { return nil }
            return PointerWindow(id: id, bounds: frame)
        }
        return matches.count == 1 ? matches.first : nil
    }

    static func key(_ key: CGKeyCode, flags: CGEventFlags = [], text: String? = nil) throws -> (CGEvent, CGEvent) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
            throw SaysoError.unavailable("Keyboard event")
        }
        down.flags = flags
        up.flags = flags
        if let text {
            let units = Array(text.utf16)
            units.withUnsafeBufferPointer { buffer in
                down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
            }
        }
        return (down, up)
    }

    static func mouse(_ type: CGEventType, at point: CGPoint) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
            throw SaysoError.unavailable("Pointer event")
        }
        event.flags = []
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return event
    }

    static func verifyCanPost() throws {
        guard CGPreflightPostEventAccess() else { throw SaysoError.permissionDenied("Post Events") }
        try Task.checkCancellation()
    }

    static func ownsAXElement(_ element: AXUIElement, pid: pid_t) -> Bool {
        var elementPID: pid_t = 0
        return AXUIElementGetPid(element, &elementPID) == .success && elementPID == pid
    }

    static func ensureTextFocus(
        mayChange: Bool, isFocused: () -> Bool, requestFocus: () throws -> Void,
        verifyChange: () throws -> Void
    ) throws {
        if isFocused() { return }
        guard mayChange else { throw SaysoError.staleTarget }
        try requestFocus()
        try verifyChange()
        guard isFocused() else { throw SaysoError.staleTarget }
    }

    static func observeTextField(
        before: String?, read: () -> String?,
        isolation: isolated (any Actor)? = #isolation,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(40)) }
    ) async -> ControlEffect {
        guard let before else { return .unknown }
        var readValue = false
        for index in 0..<5 {
            if index > 0 {
                do { try await pause() }
                catch { return .unknown }
            }
            if let current = read() {
                if current != before { return .observed }
                readValue = true
            }
        }
        return readValue ? .notObserved : .unknown
    }

    static func reviewedDrag(
        from source: CGPoint, through lift: CGPoint, to target: CGPoint,
        mode: ControlExecutionMode, approved: Bool,
        beforeDown: () throws -> Void, validateHeld: () throws -> Void,
        cursor: () -> CGPoint? = { CGEvent(source: nil)?.location },
        post send: (CGEvent, Destination) -> Void = post,
        isolation: isolated (any Actor)? = #isolation,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(16)) }
    ) async throws -> Bool {
        try requireReviewedPointer(mode: mode, approved: approved)
        let down = try mouse(.leftMouseDown, at: source)
        let release = try mouse(.leftMouseUp, at: source)
        let moves = try [mouse(.leftMouseDragged, at: lift), mouse(.leftMouseDragged, at: target)]
        try Task.checkCancellation()
        try beforeDown()
        guard let current = cursor(), current.x.isFinite, current.y.isFinite else { throw SaysoError.staleTarget }
        var lastPosted = source
        var reachedTarget = false
        send(down, .hid)
        defer {
            // Release once. After interruption, use the current cursor so cleanup does not drag it back.
            release.location = reachedTarget ? target : cursor() ?? lastPosted
            send(release, .hid)
        }
        do {
            try await sendDragSteps(moves, pause: pause, revalidate: {
                try Task.checkCancellation()
                try validateHeld()
                guard let current = cursor(), abs(current.x - lastPosted.x) <= 1,
                      abs(current.y - lastPosted.y) <= 1 else { throw SaysoError.staleTarget }
            }) { event in
                lastPosted = event.location
                send(event, .hid)
            }
            reachedTarget = true
        } catch {
            // Mouse-down may already have had an effect. Finish the hold without any fallback.
        }
        return reachedTarget
    }

    static func sendDragSteps(
        _ moves: [CGEvent], isolation: isolated (any Actor)? = #isolation,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(16)) },
        revalidate: () throws -> Void, send: (CGEvent) -> Void
    ) async throws {
        for move in moves {
            try await pause()
            try revalidate()
            send(move)
        }
        try await pause()
        try revalidate()
    }
}
