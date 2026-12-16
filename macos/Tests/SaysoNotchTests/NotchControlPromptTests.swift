import AppKit
import SaysoCore
import SwiftUI
import Testing
@testable import SaysoNotch

@MainActor
@Suite struct NotchControlPromptTests {
    @Test func enablingDoesNotStartACommand() {
        var actions: [String] = []
        for enabled in [false, true] {
            let prompt = NotchControlPrompt(
                enabled: enabled, permission: nil, tryTitle: "Try now", readiness: "", canTry: enabled,
                enable: { actions.append("enable") }, tryNow: { actions.append("try") }
            )
            prompt.primaryAction()
            #expect(actions == (enabled ? ["enable", "try"] : ["enable"]))
        }
    }

    @Test func hintFollowsMissingPermissionsAndSpeechRoute() {
        var states: [PermissionKind: PermissionState] = [.accessibility: .denied]
        for kind in [PermissionKind.accessibility, .inputMonitoring, .microphone] {
            #expect(NotchControlPrompt.missingPermission(states, needsSpeech: false) == kind)
            states[kind] = .granted
        }
        #expect(NotchControlPrompt.missingPermission(states, needsSpeech: false) == nil)
        #expect(NotchControlPrompt.missingPermission(states, needsSpeech: true) == .speechRecognition)
        states[.speechRecognition] = .granted
        #expect(NotchControlPrompt.missingPermission(states, needsSpeech: true) == nil)
    }

    @Test func rendersNotchOptIn() throws {
        guard let directory = ProcessInfo.processInfo.environment["SAYSO_CONTROL_RENDER_DIR"],
              !directory.isEmpty else { return }
        let title = "Try now: Preview Open Calculator"
        let hint = "Enable Desktop Control before trying."
        let before = try render {
            Button(title) {}
                .buttonStyle(.bordered)
                .tint(SaysoPalette.amber)
                .controlSize(.small)
            Text(hint).font(.caption).foregroundStyle(SaysoPalette.muted)
        }
        let after = try render {
            NotchControlPrompt(enabled: false, permission: .accessibility, tryTitle: title,
                               readiness: hint, canTry: false, enable: {}, tryNow: {})
        }
        #expect(before != after)
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try before.write(to: output.appendingPathComponent("control-notch-before.png"))
        try after.write(to: output.appendingPathComponent("control-notch-after.png"))
    }

    private func render(@ViewBuilder content: () -> some View) throws -> Data {
        let row = VStack(spacing: 8, content: content)
            .padding(14)
            .frame(width: NotchPanelController.floatingExpandedSize.width)
            .background(SaysoPalette.brandNavySurface)
            .environment(\.colorScheme, .dark)
        let view = NSHostingView(rootView: row)
        view.frame = CGRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }
}
