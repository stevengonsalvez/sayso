import AppKit
import SaysoCore

struct ControlStartAvailability {
    let livePhase: ControlLiveVoicePreview.Phase
    let liveAudioStarting: Bool
    let visualActive: Bool
    let localBusy: Bool

    var liveActive: Bool { liveAudioStarting || livePhase != .idle }
    var allowsLiveStart: Bool { !liveActive && !visualActive && !localBusy }
    var allowsVisualPlanning: Bool { !liveActive && !localBusy }
    var allowsInteropAdmission: Bool { allowsLiveStart }

    func allowsLocalEntry(fromLiveVoice: Bool) -> Bool {
        !visualActive && (fromLiveVoice ? livePhase == .running : !liveActive)
    }
}

struct ControlLiveTarget: Equatable {
    let processIdentifier: pid_t
    let launchDate: Date

    init?(_ application: NSRunningApplication) {
        self.init(processIdentifier: application.processIdentifier, launchDate: application.launchDate,
                  isTerminated: application.isTerminated)
    }

    init?(processIdentifier: pid_t, launchDate: Date?, isTerminated: Bool) {
        guard !isTerminated, let launchDate else { return nil }
        self.processIdentifier = processIdentifier
        self.launchDate = launchDate
    }
}
