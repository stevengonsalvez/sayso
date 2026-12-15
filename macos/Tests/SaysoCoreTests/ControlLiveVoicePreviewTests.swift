import Foundation
import Testing
@testable import SaysoCore

@Suite
struct ControlLiveVoicePreviewTests {
    @Test func freshAndMigratedSettingsKeepPreviewOff() throws {
        #expect(!SaysoSettings().controlLiveVoicePreviewEnabled)
        var settings = try JSONDecoder().decode(SaysoSettings.self, from: Data(#"{"desktopControlEnabled":true}"#.utf8))
        #expect(settings.desktopControlEnabled)
        #expect(!settings.controlLiveVoicePreviewEnabled)
        settings.controlLiveVoicePreviewEnabled = true
        let reloaded = try JSONDecoder().decode(SaysoSettings.self, from: JSONEncoder().encode(settings))
        #expect(reloaded.controlLiveVoicePreviewEnabled)
    }

    @Test func aRealtimeProposalRequiresOneExplicitSubmit() throws {
        var preview = ControlLiveVoicePreview()
        #expect(preview.begin(enabled: false, microphoneConsent: true) == nil)
        #expect(preview.begin(enabled: true, microphoneConsent: false) == nil)
        let session = preview.begin(enabled: true, microphoneConsent: true)
        let id = try #require(session)
        #expect(preview.begin(enabled: true, microphoneConsent: true) == nil)
        preview.started(id)
        preview.feedback("Waiting for a task", session: id)
        #expect(preview.submit() == nil)
        let proposal = ControlRealtimeProposal(id: "first", goal: "scroll down")
        preview.offer(proposal, session: id)
        #expect(preview.phase == .review)
        preview.feedback("open System Settings", session: id)
        preview.offer(.init(id: "second", goal: "open System Settings"), session: id)
        #expect(preview.text == "scroll down")
        #expect(preview.submit() == proposal)
        #expect(preview.submit() == nil)
        #expect(preview.settled() == proposal)
        #expect(preview.phase == .listening)
        #expect(preview.isCurrent(id))
        #expect(preview.text.isEmpty)
    }

    @Test func stoppingInvalidatesEveryCallbackAndAnUnapprovedProposal() throws {
        var preview = ControlLiveVoicePreview()
        let firstSession = preview.begin(enabled: true, microphoneConsent: true)
        let first = try #require(firstSession)
        preview.started(first)
        preview.offer(.init(id: "old", goal: "scroll down"), session: first)
        preview.cancel()
        let secondSession = preview.begin(enabled: true, microphoneConsent: true)
        let second = try #require(secondSession)
        preview.started(first)
        preview.feedback("open System Settings", session: first)
        preview.offer(.init(id: "old", goal: "open System Settings"), session: first)
        #expect(preview.phase == .starting)
        #expect(preview.text.isEmpty)
        preview.started(second)
        preview.offer(.init(id: "new", goal: "scroll down"), session: second)
        #expect(preview.phase == .review)
        preview.cancel()
        #expect(preview.submit() == nil)
    }
}
