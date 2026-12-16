import SaysoCore
import SwiftUI

struct ControlCommandCard: View {
    @Binding var desktopEnabled: Bool
    @Binding var localAccessEnabled: Bool
    @Binding var mode: ControlExecutionMode
    @Binding var command: String
    let isPaused: Bool
    let isLive: Bool
    let capture: () -> Void
    let verify: () -> Void
    let run: () -> Void
    let resume: () -> Void
    let cancel: () -> Void
    let liveOptions: ControlLiveVoiceOptions?

    var body: some View {
        SaysoSectionHeader(text: "Command & Actions")
        SaysoCard {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("Enable Desktop Control", isOn: $desktopEnabled)
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("settings-desktop-control-toggle")

                ControlLocalAccessControls(enabled: $localAccessEnabled, desktopEnabled: desktopEnabled)

                Text("Sayso can move the pointer and press keys in other apps. Risky steps show review cards.")
                    .font(.caption)
                    .foregroundStyle(SaysoPalette.muted)

                HStack(spacing: 12) {
                    Button(action: capture) { Label("Capture desktop", systemImage: "viewfinder") }
                        .buttonStyle(.borderedProminent)
                        .tint(SaysoPalette.cobalt)
                    Button(action: verify) { Label("Verify target", systemImage: "checkmark.shield") }
                        .buttonStyle(.bordered)
                        .tint(SaysoPalette.amber)
                }
                .disabled(!desktopEnabled || isLive)

                ControlExecutionModePicker(mode: $mode)

                HStack(spacing: 10) {
                    TextField("e.g. click Settings, scroll down, open Safari...", text: $command)
                        .onSubmit { run() }
                        .textFieldStyle(.plain)
                        .padding(10)
                        .background(SaysoPalette.brandNavyWell, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(LinearGradient(colors: [Color.black.opacity(0.8), Color.white.opacity(0.06)],
                                                             startPoint: .top, endPoint: .bottom), lineWidth: 1)
                        )
                        .disabled(isLive)

                    ControlRunButtons(isPaused: isPaused) {
                        if isPaused { resume() }
                        else { run() }
                    } cancel: {
                        cancel()
                    }
                }
                .disabled(!desktopEnabled)

                if !desktopEnabled {
                    Label("Enable Desktop Control above before acting.", systemImage: "lock.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(SaysoPalette.muted)
                }

                liveOptions
            }
        }
    }
}

struct ControlLiveVoiceOptions: View {
    @Binding var enabled: Bool
    @State private var confirmMicrophoneSharing = false
    let controlEnabled: Bool
    let canStart: Bool
    let preview: ControlLiveVoicePreview
    let targetName: String?
    let start: (Bool) -> Void
    let decline: () -> Void
    let stop: () -> Void
    let submit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Live voice preview", isOn: $enabled)
                .disabled(!controlEnabled && !enabled)
            if enabled {
                Text("Live shares microphone audio with OpenAI using your API key. Running a reviewed task may send its text and accessibility context to your selected Control planner.")
                    .font(.caption)
                    .foregroundStyle(SaysoPalette.muted)
                if let targetName {
                    Label(targetName, systemImage: "scope")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(SaysoPalette.muted)
                }
                if !preview.text.isEmpty {
                    Text(verbatim: preview.text)
                        .lineLimit(preview.phase == .review ? nil : 4)
                        .fixedSize(horizontal: false, vertical: preview.phase == .review)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(SaysoPalette.brandNavyWell, in: RoundedRectangle(cornerRadius: 8))
                }
                HStack {
                    switch preview.phase {
                    case .idle:
                        Button("Start Live", systemImage: "mic") { confirmMicrophoneSharing = true }
                            .buttonStyle(.borderedProminent)
                            .tint(SaysoPalette.cobalt)
                            .disabled(!canStart)
                    case .starting:
                        Text("Connecting Live voice…")
                            .foregroundStyle(SaysoPalette.muted)
                    case .listening:
                        Label("Listening", systemImage: "waveform")
                            .foregroundStyle(SaysoPalette.muted)
                    case .review:
                        Button("Run task", systemImage: "arrow.up.right", action: submit)
                            .buttonStyle(.borderedProminent)
                            .tint(SaysoPalette.cobalt)
                            .disabled(!controlEnabled)
                        Button("Decline", action: decline)
                            .buttonStyle(.bordered)
                    case .running:
                        Label("Task is in Control", systemImage: "scope")
                            .foregroundStyle(SaysoPalette.muted)
                    }
                    if preview.phase != .idle {
                        Button("Stop Live", role: .cancel, action: stop)
                            .buttonStyle(.bordered)
                            .help("You can also press the Control shortcut to stop Live voice.")
                    }
                }
                Text("Stopping Live, leaving this panel, or reaching five minutes cancels its active Control task.")
                    .font(.caption)
                    .foregroundStyle(SaysoPalette.muted)
            }
        }
        .padding(.top, 6)
        .confirmationDialog("Share microphone audio with OpenAI?", isPresented: $confirmMicrophoneSharing) {
            Button("Share microphone and start Live") { start(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Microphone audio is shared for this session only. A task runs after you review and submit it.")
        }
    }
}
