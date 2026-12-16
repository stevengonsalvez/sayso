import Carbon.HIToolbox
import CoreGraphics
import SpeakHotKeys
import Testing
@testable import SaysoCore

@Suite
struct ControlInputMonitorTests {
    @MainActor
    @Test func pointerDispatchWithoutAnActiveTapReportsUnavailable() {
        var signals: [ControlInputMonitor.Signal] = []
        let monitor = ControlInputMonitor(
            awaitingUserDecision: { false }, clarificationHotKey: { nil }, onSignal: { signals.append($0) }
        )

        #expect(throws: SaysoError.unavailable("Control cancelled because input monitoring stopped.")) {
            try monitor.requireActivePointerInput()
        }
        #expect(signals == [.unavailable])
    }

    @Test func distinctEscapesCancelEvenWhenLocalInputIsAllowed() throws {
        var input = ControlInputClassifier()
        #expect(input.observe(ControlInputSample(.keyDown, event: try event(escape: true, at: 1)), awaitingDecision: true, allowLocal: true) == .takeover)
        let repeatKey = try event(escape: true, at: 2)
        repeatKey.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(input.observe(ControlInputSample(.keyDown, event: repeatKey), allowLocal: true) == nil)
        #expect(input.observe(ControlInputSample(.keyDown, event: try event(escape: true, at: 1_000_000_001)), allowLocal: true) == .emergencyCancel)
    }

    @Test func expiredEscapeAndPostedEventsDoNotCancel() throws {
        var input = ControlInputClassifier()
        #expect(input.observe(ControlInputSample(.keyDown, event: try event(escape: true, at: 1))) == .takeover)
        let posted = try event(escape: true, at: 2)
        posted.setIntegerValueField(.eventSourceUnixProcessID, value: 123)
        #expect(input.observe(ControlInputSample(.keyDown, event: posted)) == nil)
        let privateEvent = try event(escape: true, at: 3)
        privateEvent.setIntegerValueField(.eventSourceStateID, value: -1)
        #expect(input.observe(ControlInputSample(.keyDown, event: privateEvent)) == nil)
        #expect(input.observe(ControlInputSample(.keyDown, event: try event(escape: true, at: 1_000_000_002))) == .takeover)
    }

    @Test func saysoTaggedHIDInputWithNoSourcePIDDoesNotPauseOrCountAsEscape() throws {
        var input = ControlInputClassifier()
        let tagged = try event(escape: true, at: 1)
        ControlEventOrigin.markAsSayso(tagged)
        #expect(tagged.getIntegerValueField(.eventSourceUnixProcessID) == 0)
        #expect(tagged.getIntegerValueField(.eventSourceUserData) == 0x53_41_59_53_4F)
        for type: CGEventType in [.keyDown, .leftMouseDown, .scrollWheel, .mouseMoved] {
            #expect(input.observe(ControlInputSample(type, event: tagged)) == nil)
        }
        #expect(input.observe(ControlInputSample(.keyDown, event: try event(escape: true, at: 2))) == .takeover)
        #expect(input.observe(ControlInputSample(.keyDown, event: try event(escape: true, at: 3))) == .emergencyCancel)
    }

    @Test func keyboardClickDragAndScrollPauseWhileReviewControlsStayUsable() throws {
        var input = ControlInputClassifier()
        for type: CGEventType in [.keyDown, .flagsChanged, .leftMouseDown, .otherMouseDragged, .scrollWheel] {
            let fixture = try event(at: 1)
            let sample = ControlInputSample(type, event: fixture)
            #expect(input.observe(sample, awaitingDecision: true) == .takeover)
            #expect(input.observe(sample, awaitingDecision: true, allowLocal: true) == nil)
            #expect(input.observe(sample, allowLocal: true) == nil)
        }
    }

    @Test func pointerCanCrossOtherWindowsToReviewAndMoveLocallyAfterResume() throws {
        var input = ControlInputClassifier()
        for tick in UInt64(1)...4 {
            let crossing = try event(at: tick)
            #expect(input.observe(ControlInputSample(.mouseMoved, event: crossing), awaitingDecision: true) == nil)
        }
        let click = try event(at: 5)
        #expect(input.observe(ControlInputSample(.leftMouseDown, event: click), awaitingDecision: true, allowLocal: true) == nil)

        for tick in UInt64(6)...8 {
            let leavingResumeButton = try event(at: tick)
            #expect(input.observe(ControlInputSample(.mouseMoved, event: leavingResumeButton), allowLocal: true) == nil)
        }
        for tick in UInt64(9)...11 {
            let external = try event(at: tick)
            let expected: ControlInputMonitor.Signal? = tick == 11 ? .takeover : nil
            #expect(input.observe(ControlInputSample(.mouseMoved, event: external)) == expected)
        }
    }

    @Test func registeredControlChordCanAnswerClarificationFromAnotherApp() throws {
        var input = ControlInputClassifier()
        let hotKey = HotKey.custom(keyCode: UInt16(kVK_Space), modifiers: [.control, .option])
        let chord: [(CGEventType, Int, CGEventFlags)] = [
            (.flagsChanged, kVK_Control, .maskControl),
            (.flagsChanged, kVK_RightOption, [.maskControl, .maskAlternate]),
            (.keyDown, kVK_Space, [.maskControl, .maskAlternate]),
            (.flagsChanged, kVK_Control, .maskAlternate),
            (.flagsChanged, kVK_RightOption, []),
        ]
        for (type, key, flags) in chord {
            let external = try event(at: 1, keyCode: key, flags: flags)
            #expect(input.observe(ControlInputSample(type, event: external), awaitingDecision: true, clarificationHotKey: hotKey) == nil)
        }

        let unrelatedKey = try event(at: 2, keyCode: kVK_ANSI_A, flags: [.maskControl, .maskAlternate])
        let unrelatedModifier = try event(at: 3, keyCode: kVK_Shift, flags: .maskShift)
        let differentChord = try event(at: 4, keyCode: kVK_Space, flags: [.maskControl, .maskAlternate, .maskShift])
        let otherInput: [(CGEventType, CGEvent)] = [
            (.keyDown, unrelatedKey), (.flagsChanged, unrelatedModifier), (.keyDown, differentChord),
        ]
        for (type, external) in otherInput {
            #expect(input.observe(ControlInputSample(type, event: external), awaitingDecision: true, clarificationHotKey: hotKey) == .takeover)
        }
        let withoutClarification = try event(at: 5, keyCode: kVK_Space, flags: [.maskControl, .maskAlternate])
        #expect(input.observe(ControlInputSample(.keyDown, event: withoutClarification)) == .takeover)
    }

    @Test func fnGestureCanAnswerClarificationAndEscapeStillCancels() throws {
        var input = ControlInputClassifier()
        let fnDown = try event(at: 1, keyCode: kVK_Function, flags: .maskSecondaryFn)
        let fnUp = try event(at: 2, keyCode: kVK_Function)
        #expect(input.observe(ControlInputSample(.flagsChanged, event: fnDown), awaitingDecision: true, clarificationHotKey: .fnKey) == nil)
        #expect(input.observe(ControlInputSample(.flagsChanged, event: fnUp), awaitingDecision: true, clarificationHotKey: .fnKey) == nil)
        let arrow = try event(at: 3, keyCode: kVK_LeftArrow, flags: .maskSecondaryFn)
        #expect(input.observe(ControlInputSample(.keyDown, event: arrow), awaitingDecision: true, clarificationHotKey: .fnKey) == .takeover)

        let firstEscape = try event(escape: true, at: 4)
        let secondEscape = try event(escape: true, at: 5)
        #expect(input.observe(ControlInputSample(.keyDown, event: firstEscape), awaitingDecision: true, clarificationHotKey: .fnKey) == .takeover)
        #expect(input.observe(ControlInputSample(.keyDown, event: secondEscape), clarificationHotKey: .fnKey) == .emergencyCancel)
    }

    @Test func mouseMovementPausesOnlyAfterSustainedMotion() throws {
        var input = ControlInputClassifier()
        #expect(input.observe(ControlInputSample(.mouseMoved, event: try event(at: 1))) == nil)
        #expect(input.observe(ControlInputSample(.mouseMoved, event: try event(at: 300_000_001))) == nil)
        #expect(input.observe(ControlInputSample(.mouseMoved, event: try event(at: 300_000_002))) == nil)
        #expect(input.observe(ControlInputSample(.mouseMoved, event: try event(at: 300_000_003))) == .takeover)
    }

    private func event(
        escape: Bool = false, at timestamp: CGEventTimestamp, keyCode: Int = 0, flags: CGEventFlags = []
    ) throws -> CGEvent {
        let fixture = try #require(CGEvent(
            keyboardEventSource: nil, virtualKey: CGKeyCode(escape ? kVK_Escape : keyCode), keyDown: true
        ))
        fixture.timestamp = timestamp
        fixture.flags = flags
        fixture.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        fixture.setIntegerValueField(.eventSourceStateID, value: Int64(CGEventSourceStateID.hidSystemState.rawValue))
        return fixture
    }
}
