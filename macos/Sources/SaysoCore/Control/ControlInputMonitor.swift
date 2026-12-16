import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SpeakHotKeys

/// Listen-only tap and double-Escape design inspired by Freefall (MIT),
/// Copyright (c) 2026 Freefall contributors, revision 38935eb473e6.
@MainActor
public final class ControlInputMonitor {
    public enum Signal: Equatable {
        case takeover
        case emergencyCancel
        case unavailable
    }

    private static let types: [CGEventType] = [
        .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
    ]
    private let onSignal: (Signal) -> Void
    private let awaitingUserDecision: () -> Bool
    private let clarificationHotKey: () -> HotKey?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var input = ControlInputClassifier()

    public init(
        awaitingUserDecision: @escaping () -> Bool,
        clarificationHotKey: @escaping () -> HotKey?,
        onSignal: @escaping (Signal) -> Void
    ) {
        self.awaitingUserDecision = awaitingUserDecision
        self.clarificationHotKey = clarificationHotKey
        self.onSignal = onSignal
    }

    public func start() -> Bool {
        guard tap == nil else { return true }
        guard CGPreflightListenEventAccess() else { return false }
        let mask = Self.types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: Self.receive,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return true
    }

    public func requireActivePointerInput() throws {
        guard let tap, CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap),
              CGPreflightListenEventAccess() else {
            onSignal(.unavailable)
            throw SaysoError.unavailable("Control cancelled because input monitoring stopped.")
        }
    }

    public func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        input = ControlInputClassifier()
    }

    private static let receive: CGEventTapCallBack = { _, type, event, context in
        if let context {
            let monitor = Unmanaged<ControlInputMonitor>.fromOpaque(context).takeUnretainedValue()
            let sample = ControlInputSample(type, event: event)
            // This tap runs on the main run loop. Keep pause synchronous with input delivery.
            MainActor.assumeIsolated { monitor.handle(sample) }
        }
        return Unmanaged.passUnretained(event)
    }

    private func handle(_ sample: ControlInputSample) {
        if sample.type == .tapDisabledByTimeout || sample.type == .tapDisabledByUserInput {
            onSignal(.unavailable)
            return
        }
        if let signal = input.observe(
            sample, awaitingDecision: awaitingUserDecision(),
            clarificationHotKey: clarificationHotKey(), allowLocal: targetsSayso(sample)
        ) {
            onSignal(signal)
        }
    }

    private func targetsSayso(_ sample: ControlInputSample) -> Bool {
        if sample.target != 0 { return sample.target == Int64(ProcessInfo.processInfo.processIdentifier) }
        if sample.type == .keyDown || sample.type == .flagsChanged { return NSApp.isActive }
        if sample.window > 0 { return NSApp.window(withWindowNumber: sample.window) != nil }
        // Annotated taps can omit a target, including over nonactivating panels.
        let point = NSPoint(x: sample.point.x, y: CGDisplayBounds(CGMainDisplayID()).height - sample.point.y)
        let window = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        return window > 0 && NSApp.window(withWindowNumber: window) != nil
    }
}

enum ControlEventOrigin {
    // ASCII "SAYSO", also used by the targeted action poster.
    static let saysoTag: Int64 = 0x53_41_59_53_4F

    static func markAsSayso(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: saysoTag)
    }
}

struct ControlInputSample: Sendable {
    let type: CGEventType
    let time: CGEventTimestamp
    let hardware: Bool
    let keyCode: Int?
    let modifiers: HotKey.ModifierSet
    let repeats: Bool
    let target: Int64
    let window: Int
    let point: CGPoint

    var escape: Bool { type == .keyDown && keyCode == kVK_Escape }

    init(_ type: CGEventType, event: CGEvent) {
        self.type = type
        time = event.timestamp
        // Some HID posts have no source PID. Always reject Sayso's own tag.
        hardware = event.getIntegerValueField(.eventSourceUserData) != ControlEventOrigin.saysoTag
            && event.getIntegerValueField(.eventSourceUnixProcessID) == 0
            && event.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
        if type == .keyDown || type == .flagsChanged {
            keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            modifiers = HotKey.ModifierSet(from: flags)
        } else {
            keyCode = nil
            modifiers = []
        }
        repeats = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        target = event.getIntegerValueField(.eventTargetUnixProcessID)
        window = Int(event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent))
        point = event.location
    }
}

struct ControlInputClassifier {
    private let second: UInt64 = 1_000_000_000
    private var lastEscape: UInt64?
    private var motionStart: UInt64?
    private var motionCount = 0

    mutating func observe(
        _ sample: ControlInputSample, awaitingDecision: Bool = false,
        clarificationHotKey: HotKey? = nil, allowLocal: @autoclosure () -> Bool = false
    ) -> ControlInputMonitor.Signal? {
        guard sample.hardware else { return nil }
        let time = sample.time
        if sample.escape {
            guard !sample.repeats else { return nil }
            if let previous = lastEscape, time >= previous, time - previous <= second {
                lastEscape = nil
                return .emergencyCancel
            }
            lastEscape = time
            return .takeover
        }
        if let clarificationHotKey, isClarificationShortcut(sample, hotKey: clarificationHotKey) { return nil }
        // The pointer may cross another app on its way to Sayso's decision buttons.
        guard !(awaitingDecision && sample.type == .mouseMoved), !allowLocal() else {
            motionStart = nil
            return nil
        }
        switch sample.type {
        case .mouseMoved:
            // Ignore isolated pointer jitter. Use event timestamps even if delivery is delayed.
            if let start = motionStart, time >= start, time - start <= second / 4 {
                motionCount += 1
            } else {
                motionStart = time
                motionCount = 1
            }
            guard motionCount >= 3 else { return nil }
            motionStart = nil
            return .takeover
        case .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel:
            return .takeover
        default:
            return nil
        }
    }

    private func isClarificationShortcut(_ sample: ControlInputSample, hotKey: HotKey) -> Bool {
        guard let keyCode = sample.keyCode else { return false }
        switch hotKey {
        case .fnKey:
            return sample.type == .flagsChanged && keyCode == kVK_Function && sample.modifiers.isEmpty
        case let .custom(chordKey, requiredModifiers):
            if sample.type == .keyDown {
                return keyCode == Int(chordKey) && sample.modifiers == requiredModifiers
            }
            // Modifier-down events arrive before Carbon can recognize the full chord.
            guard sample.modifiers.isSubset(of: requiredModifiers) else { return false }
            switch keyCode {
            case kVK_Command, kVK_RightCommand: return requiredModifiers.contains(.command)
            case kVK_Option, kVK_RightOption: return requiredModifiers.contains(.option)
            case kVK_Shift, kVK_RightShift: return requiredModifiers.contains(.shift)
            case kVK_Control, kVK_RightControl: return requiredModifiers.contains(.control)
            default: return false
            }
        }
    }
}
