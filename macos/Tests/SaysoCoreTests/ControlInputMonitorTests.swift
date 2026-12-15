import CoreGraphics
import Testing
@testable import SaysoCore

@Suite
struct ControlInputMonitorTests {
    @Test func distinctEscapesCancelEvenWhenLocalInputIsAllowed() throws {
        var input = ControlInputClassifier()
        #expect(input.observe(ControlInputSample(.keyDown, event: try event(escape: true, at: 1)), allowLocal: true) == .takeover)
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

    @Test func keyboardClickDragAndScrollPauseWhileReviewControlsStayUsable() throws {
        var input = ControlInputClassifier()
        for type: CGEventType in [.keyDown, .flagsChanged, .leftMouseDown, .otherMouseDragged, .scrollWheel] {
            let fixture = try event(at: 1)
            #expect(input.observe(ControlInputSample(type, event: fixture)) == .takeover)
            #expect(input.observe(ControlInputSample(type, event: fixture), allowLocal: true) == nil)
        }
    }

    @Test func mouseMovementPausesOnlyAfterSustainedMotion() throws {
        var input = ControlInputClassifier()
        #expect(input.observe(ControlInputSample(.mouseMoved, event: try event(at: 1))) == nil)
        #expect(input.observe(ControlInputSample(.mouseMoved, event: try event(at: 300_000_001))) == nil)
        #expect(input.observe(ControlInputSample(.mouseMoved, event: try event(at: 300_000_002))) == nil)
        #expect(input.observe(ControlInputSample(.mouseMoved, event: try event(at: 300_000_003))) == .takeover)
    }

    private func event(escape: Bool = false, at timestamp: CGEventTimestamp) throws -> CGEvent {
        let fixture = try #require(CGEvent(keyboardEventSource: nil, virtualKey: escape ? 53 : 0, keyDown: true))
        fixture.timestamp = timestamp
        fixture.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        fixture.setIntegerValueField(.eventSourceStateID, value: Int64(CGEventSourceStateID.hidSystemState.rawValue))
        return fixture
    }
}
