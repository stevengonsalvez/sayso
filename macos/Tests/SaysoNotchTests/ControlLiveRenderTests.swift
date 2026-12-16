import AppKit
import SaysoCore
import SwiftUI
import Testing
@testable import SaysoNotch

@MainActor
@Suite struct ControlLiveRenderTests {
    @Test func rendersProductionCommandCardBeforeAndAfterLiveReview() throws {
        guard let directory = ProcessInfo.processInfo.environment["SAYSO_CONTROL_RENDER_DIR"],
              !directory.isEmpty else { return }

        var preview = ControlLiveVoicePreview()
        let session = try #require(preview.begin(enabled: true, microphoneConsent: true))
        preview.started(session)
        preview.offer(.init(id: "fixture-review", goal: "Scroll down in the sample workspace"), session: session)
        #expect(preview.phase == .review)
        let live = ControlLiveVoiceOptions(
            enabled: .constant(true), controlEnabled: true, canStart: false, preview: preview,
            targetName: "Fixture App", start: { _ in }, decline: {}, stop: {}, submit: {}
        )
        let before = try render(live: nil)
        let after = try render(live: live)
        #expect(before != after)

        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try before.write(to: output.appendingPathComponent("control-live-before.png"), options: .atomic)
        try after.write(to: output.appendingPathComponent("control-live-after.png"), options: .atomic)
    }

    private func render(live: ControlLiveVoiceOptions?) throws -> Data {
        let content = VStack(alignment: .leading, spacing: 18) {
            ControlCommandCard(
                desktopEnabled: .constant(true), localAccessEnabled: .constant(false), mode: .constant(.drive),
                command: .constant(""), isPaused: false, isLive: live != nil,
                capture: {}, verify: {}, run: {}, resume: {}, cancel: {}, liveOptions: live
            )
        }
        .padding(24)
        .frame(width: 720, alignment: .leading)
        .background(SaysoPalette.brandNavySurface)
        .environment(\.colorScheme, .dark)
        let view = NSHostingView(rootView: content)
        view.frame = CGRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 3_000)
        return png
    }
}
