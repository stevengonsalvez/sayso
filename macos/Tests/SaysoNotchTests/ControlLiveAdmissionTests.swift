import Foundation
import SaysoCore
import Testing
@testable import SaysoNotch

@Suite
struct ControlLiveAdmissionTests {
    @MainActor
    @Test(arguments: [ControlLiveVoicePreview.Phase.starting, .listening, .review, .running])
    func liveReservationFencesConcurrentVisualAndLocalStarts(phase: ControlLiveVoicePreview.Phase) async {
        let live = ControlStartAvailability(livePhase: phase, liveAudioStarting: false,
                                            visualActive: false, localBusy: false)
        let visual = Task { @MainActor in live.allowsVisualPlanning }
        let local = Task { @MainActor in live.allowsLocalEntry(fromLiveVoice: false) }
        let interop = Task { @MainActor in live.allowsInteropAdmission }
        #expect(await visual.value == false)
        #expect(await local.value == false)
        #expect(await interop.value == false)
        #expect(live.allowsLocalEntry(fromLiveVoice: true) == (phase == .running))
    }

    @Test func visualAndLocalReservationsFenceLiveBeforeConnection() {
        let visual = ControlStartAvailability(livePhase: .idle, liveAudioStarting: false,
                                              visualActive: true, localBusy: false)
        let local = ControlStartAvailability(livePhase: .idle, liveAudioStarting: false,
                                             visualActive: false, localBusy: true)
        let stopping = ControlStartAvailability(livePhase: .idle, liveAudioStarting: true,
                                                visualActive: false, localBusy: false)
        let idle = ControlStartAvailability(livePhase: .idle, liveAudioStarting: false,
                                            visualActive: false, localBusy: false)
        #expect(!visual.allowsLiveStart && !visual.allowsLocalEntry(fromLiveVoice: false))
        #expect(!local.allowsLiveStart && !local.allowsVisualPlanning)
        #expect(!stopping.allowsLiveStart && !stopping.allowsVisualPlanning)
        #expect(idle.allowsLiveStart && idle.allowsVisualPlanning && idle.allowsLocalEntry(fromLiveVoice: false))
        #expect(!idle.allowsLocalEntry(fromLiveVoice: true))
    }

    @MainActor
    @Test func pendingInteropApprovalCannotResumeAfterLiveReservesControl() throws {
        var livePhase = ControlLiveVoicePreview.Phase.idle
        var actions = 0
        let binding = ControlInteropBinding.make(
            isAllowed: {
                ControlStartAvailability(livePhase: livePhase, liveAudioStarting: false,
                                         visualActive: false, localBusy: false).allowsInteropAdmission
            },
            authorizationContext: { "fixture-context" },
            requestAuthorization: { _, respond in respond(true) },
            capture: { throw CancellationError() },
            startAction: { _, _, _ in actions += 1 },
            startTask: { _, _ in actions += 1 }
        )
        let request: [String: Any] = ["v": 1, "op": "run_task", "goal": "scroll down"]
        let pending = try #require(JSONSerialization.jsonObject(with: binding.handle(
            JSONSerialization.data(withJSONObject: request)
        )) as? [String: Any])
        let token = try #require(pending["approval"] as? String)
        #expect(pending["status"] as? String == "approval_pending")

        livePhase = .starting
        binding.revoke()
        var retry = request
        retry["approval"] = token
        let encoded = try JSONSerialization.data(withJSONObject: retry)
        let blocked = try #require(JSONSerialization.jsonObject(with: binding.handle(encoded)) as? [String: Any])
        #expect(blocked["error"] as? String == "unavailable")

        livePhase = .idle
        let revoked = try #require(JSONSerialization.jsonObject(with: binding.handle(encoded)) as? [String: Any])
        #expect(revoked["error"] as? String == "invalid_approval")
        #expect(actions == 0)
    }

    @Test func targetRejectsProcessChangesPIDReuseAndMissingIdentity() throws {
        let launch = Date(timeIntervalSince1970: 1_000)
        let target = try #require(ControlLiveTarget(processIdentifier: 157, launchDate: launch, isTerminated: false))
        #expect(target == ControlLiveTarget(processIdentifier: 157, launchDate: launch, isTerminated: false))
        #expect(target != ControlLiveTarget(processIdentifier: 169, launchDate: launch, isTerminated: false))
        #expect(target != ControlLiveTarget(processIdentifier: 157, launchDate: launch.addingTimeInterval(1),
                                            isTerminated: false))
        #expect(ControlLiveTarget(processIdentifier: 157, launchDate: launch, isTerminated: true) == nil)
        #expect(ControlLiveTarget(processIdentifier: 157, launchDate: nil, isTerminated: false) == nil)
    }
}
