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

        let live = try review(goal: "Scroll down in the sample workspace")
        let before = try render(live: nil)
        let after = try render(live: live)
        #expect(before.png != after.png)

        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try before.png.write(to: output.appendingPathComponent("control-live-before.png"), options: .atomic)
        try after.png.write(to: output.appendingPathComponent("control-live-after.png"), options: .atomic)
    }

    @Test func longProposalRendersItsFinalWordsAtCommandCardWidth() throws {
        let prefix = String(repeating: "Review WIDE SAMPLE ROW ", count: 20)
        let first = try render(live: review(goal: prefix + "LAST WORDS 1111"))
        let second = try render(live: review(goal: prefix + "LAST WORDS 8888"))
        let short = try render(live: review(goal: "LAST WORDS 1111"))

        #expect(first.height > short.height)
        #expect(first.height == second.height)
        // The two fixtures vary only in the tail, so a clipped tail would render identical pixels.
        #expect(first.png != second.png)
    }

    private func review(goal: String) throws -> ControlLiveVoiceOptions {
        var preview = ControlLiveVoicePreview()
        let started = preview.begin(enabled: true, microphoneConsent: true)
        let session = try #require(started)
        preview.started(session)
        preview.offer(.init(id: "fixture-review", goal: goal), session: session)
        #expect(preview.phase == .review)
        #expect(preview.text == goal)
        return ControlLiveVoiceOptions(
            enabled: .constant(true), controlEnabled: true, canStart: false, preview: preview,
            targetName: "Fixture App", start: { _ in }, decline: {}, stop: {}, submit: {}
        )
    }

    private func render(live: ControlLiveVoiceOptions?) throws -> (png: Data, height: Int) {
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
        return (png, bitmap.pixelsHigh)
    }
}
