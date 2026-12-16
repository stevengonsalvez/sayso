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

    private static func performInputSteps(
        _ count: Int, revalidate: (Bool) throws -> Void, pause: () async throws -> Void,
        isolation: isolated (any Actor)? = #isolation, send: (Int) -> AXDelivery
    ) async throws -> AXDelivery {
        for index in 0..<count {
            do {
                if index > 0 { try await pause() }
                try revalidate(index == 0)
                try Task.checkCancellation()
            } catch {
                if index == 0 { throw error }
                return .uncertain
            }
            switch send(index) {
            case .sent: continue
            case .unsupported: return index == 0 ? .unsupported : .uncertain
            case .uncertain: return .uncertain
            }
        }
        return .sent
    }

    static func performAXSteps(
        _ count: Int, revalidate: (Bool) throws -> Void,
        isolation: isolated (any Actor)? = #isolation,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(4)) },
        action: () -> AXError
    ) async throws -> AXDelivery {
        try await performInputSteps(count, revalidate: revalidate, pause: pause) { _ in
            switch action() {
            case .success: .sent
            case .actionUnsupported, .notImplemented: .unsupported
            default: .uncertain
            }
        }
    }

    static func performKeyPairs(
        _ pairs: [(CGEvent, CGEvent)], to destination: Destination,
        revalidate: (Bool) throws -> Void, post send: (CGEvent, Destination) -> Void = post,
        isolation: isolated (any Actor)? = #isolation,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(4)) }
    ) async throws -> AXDelivery {
        // Suspend between pairs so the main run loop can service the input tap.
        try await performInputSteps(pairs.count, revalidate: revalidate, pause: pause) { index in
            let (down, up) = pairs[index]
            send(down, destination)
            send(up, destination)
            return .sent
        }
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
        before: String?, requested: String, selection: NSRange?, read: () -> String?,
        isolation: isolated (any Actor)? = #isolation,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(40)) }
    ) async -> ControlEffect {
        guard let before, !requested.isEmpty else { return .unknown }
        let expected: String?
        if let selection {
            guard let range = Range(selection, in: before) else { return .unknown }
            expected = before.replacingCharacters(in: range, with: requested)
        } else {
            expected = nil
        }

        var readValue = false
        var sawMismatch = false
        for index in 0..<5 {
            if index > 0 {
                do { try await pause() }
                catch { return .unknown }
            }
            guard let current = read() else { continue }
            readValue = true
            guard !current.utf16.elementsEqual(before.utf16) else { continue }
            if let expected {
                if current.utf16.elementsEqual(expected.utf16) { return .observed }
            } else if confirmsInsertion(requested, into: before, after: current) {
                return .observed
            }
            sawMismatch = true
        }
        return readValue && !sawMismatch ? .notObserved : .unknown
    }

    private static func confirmsInsertion(_ requested: String, into before: String, after: String) -> Bool {
        let baseline = before.utf16
        let current = after.utf16
        let length = requested.utf16.count
        guard current.count == baseline.count + length else { return false }
        let prefix = zip(baseline, current).prefix(while: { $0.0 == $0.1 }).count
        let suffix = zip(baseline.reversed(), current.reversed()).prefix(while: { $0.0 == $0.1 }).count
        let first = baseline.count - suffix
        guard first <= prefix else { return false }
        return (after as NSString).range(
            of: requested, options: .literal, range: NSRange(location: first, length: prefix - first + length)
        ).location != NSNotFound
    }

    static func requireReleasedPointerButtons() throws {
        guard ![CGMouseButton.left, .right, .center].contains(where: {
            CGEventSource.buttonState(.hidSystemState, button: $0)
        }) else { throw SaysoError.staleTarget }
    }

    @MainActor
    static func reviewedClick(
        at point: CGPoint, mode: ControlExecutionMode, approved: Bool,
        beforeDown: @MainActor () throws -> Void,
        verifyPosting: () throws -> Void = verifyCanPost,
        post send: (CGEvent, Destination) -> Void = post
    ) throws {
        try requireReviewedPointer(mode: mode, approved: approved)
        let down = try mouse(.leftMouseDown, at: point)
        let up = try mouse(.leftMouseUp, at: point)
        try verifyPosting()
        try Task.checkCancellation()
        try beforeDown()
        send(down, .hid)
        send(up, .hid)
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
