import Foundation
import Testing
@testable import SaysoCore

// MARK: Start Test never ends silently (#182)

@Test func aFailedOnboardingTestShowsItsMessageAndReturnsToIdle() {
    var state = OnboardingTestState()
    let session = UUID()
    state.begin(session: session)
    #expect(state.isActive)
    state.end(session: session, failure: "Download the local Punjabi model before dictating.", failed: true)
    #expect(!state.isActive)
    #expect(state.failure == "Download the local Punjabi model before dictating.")
    #expect(state.transcriptText == nil)
}

@Test func aBlankFailureStillGetsAReadableMessage() {
    var state = OnboardingTestState()
    let session = UUID()
    state.begin(session: session)
    state.end(session: session, failure: "  \n", failed: true)
    #expect(state.failure == OnboardingTestState.genericFailure)
    state.reject(nil)
    #expect(state.failure == OnboardingTestState.genericFailure)
}

@Test func aRejectedStartShowsItsMessage() {
    var state = OnboardingTestState()
    state.reject("Finishing current dictation.")
    #expect(!state.isActive)
    #expect(state.failure == "Finishing current dictation.")
}

@Test func anEmptyTranscriptIsReportedNotSwallowed() {
    var state = OnboardingTestState()
    let session = UUID()
    state.begin(session: session)
    state.complete(transcriptID: UUID(), text: "   ")
    #expect(!state.isActive)
    #expect(state.transcriptText == nil)
    #expect(state.failure == OnboardingTestState.noSpeechFailure)
}

@Test func aTranscriptClearsAnEarlierFailureAndTheNextRunClearsTheTranscript() {
    var state = OnboardingTestState()
    state.reject("old failure")
    let first = UUID()
    state.begin(session: first)
    #expect(state.failure == nil)
    state.complete(transcriptID: UUID(), text: "hello sayso")
    #expect(state.transcriptText == "hello sayso")
    #expect(state.failure == nil)
    state.begin(session: UUID())
    #expect(state.transcriptText == nil)
}

@Test func anotherSessionsFailureOrCancelDoesNotTouchTheTest() {
    var state = OnboardingTestState()
    let session = UUID()
    state.begin(session: session)
    state.end(session: UUID(), failure: "not mine", failed: true)
    #expect(state.isActive)
    #expect(state.failure == nil)
    state.end(session: session)
    #expect(!state.isActive)
    #expect(state.failure == nil)
}

@Test func reopeningThePageKeepsALiveRunButClearsAFinishedResult() {
    var live = OnboardingTestState()
    let session = UUID()
    live.begin(session: session)
    live.reset()
    #expect(live.isActive)
    var done = OnboardingTestState()
    done.reject("x")
    done.reset()
    #expect(done.failure == nil)
}
