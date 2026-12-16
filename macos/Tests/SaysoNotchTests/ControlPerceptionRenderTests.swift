import AppKit
import SwiftUI
import Testing
@testable import SaysoNotch

@MainActor
@Suite struct ControlPerceptionRenderTests {
    @Test func renderSanitizedWindowPreviewBeforeAndAfter() throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = environment["SAYSO_CONTROL_RENDER_DIR"] ?? environment["SAYSO_PERCEPTION_PNG_DIR"]
        let example = ImageRenderer(content:
            VStack(alignment: .leading, spacing: 10) {
                Label("Fixture Checklist", systemImage: "checklist").font(.title2.bold())
                Divider()
                Label("Review sample", systemImage: "checkmark.circle.fill")
                Label("Confirm sample", systemImage: "circle")
            }
            .foregroundStyle(Color.primary)
            .padding(22)
            .frame(width: 470, height: 183, alignment: .topLeading)
            .background(Color(red: 0.92, green: 0.95, blue: 0.99))
            .environment(\.colorScheme, .light)
        )
        let sample = try #require(example.cgImage)
        try render(named: "before", in: directory, showPreview: false, image: nil)
        try render(named: "after", in: directory, showPreview: true, image: sample)
    }

    private func render(named name: String, in directory: String?, showPreview: Bool, image: CGImage?) throws {
        let content = VStack(alignment: .leading, spacing: 18) {
            SaysoSectionHeader(text: "Control Status")
            SaysoCard {
                VStack(alignment: .leading, spacing: 12) {
                    ControlStatusSummary(grounded: false, status: "Ready", tint: SaysoPalette.amber)
                }
            }
            if showPreview {
                ControlPerceptionCard(
                    applicationName: "Fixture Checklist", isPrivate: false, busy: false, image: image,
                    status: nil, needsScreenPermission: false, selectWindow: {}, togglePrivate: {},
                    preview: {}, clear: {}, requestPermission: {}
                )
            }
        }
        .padding(20)
        .frame(width: 620, height: showPreview ? 585 : 152, alignment: .topLeading)
        .background(SaysoPalette.brandNavyDark)
        .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: content)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 10_000)
        if let directory {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("control-perception-\(name).png")
            try png.write(to: url)
        }
    }
}
