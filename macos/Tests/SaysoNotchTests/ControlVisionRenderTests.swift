import AppKit
import SwiftUI
import Testing
@testable import SaysoCore
@testable import SaysoNotch

@MainActor
@Suite struct ControlVisionRenderTests {
    @Test func ownedFixtureActivationAppearanceChangesPixels() throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        func pixels(isActive: Bool) throws -> ControlVisionRaster {
            let host = NSHostingView(rootView: HStack(spacing: 10) {
                Circle().fill(isActive ? Color.red : Color.gray).frame(width: 14, height: 14)
                Text("Owned window fixture")
            }.frame(width: 200, height: 80).background(Color.white))
            host.frame = CGRect(x: 0, y: 0, width: 200, height: 80)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try ControlVisionRaster(#require(bitmap.cgImage))
        }
        let active = try pixels(isActive: true)
        let inactive = try pixels(isActive: false)
        #expect(active != inactive)
        #expect(try pixels(isActive: true) == active)
    }

    @Test func renderVisionReviewUsingSyntheticWindow() throws {
        guard let directory = ProcessInfo.processInfo.environment["SAYSO_VISION_PNG_DIR"] else { return }
        let fixture = ImageRenderer(content: VStack(alignment: .leading, spacing: 14) {
            Text("Fixture Checklist").font(.title2.bold())
            Divider()
            Label("Review sample", systemImage: "checkmark.circle")
            Label("Confirm sample", systemImage: "circle")
        }
        .padding(22)
        .frame(width: 470, height: 190, alignment: .topLeading)
        .background(Color(red: 0.92, green: 0.95, blue: 0.99))
        .environment(\.colorScheme, .light))
        let image = try #require(fixture.cgImage)
        try render(
            ControlPerceptionCard(
                applicationName: "Fixture Checklist", isPrivate: false, busy: false, image: image,
                status: nil, needsScreenPermission: false, selectWindow: {}, togglePrivate: {},
                preview: {}, clear: {}, requestPermission: {}
            ),
            name: "before", directory: directory
        )
        try render(
            ControlVisionReviewCard(
                review: .init(id: UUID(), image: image, normalizedPoint: CGPoint(x: 0.064, y: 0.58)),
                approve: {}, discard: {}
            ),
            name: "after", directory: directory
        )
    }

    private func render<Content: View>(_ view: Content, name: String, directory: String) throws {
        let card = VStack(alignment: .leading) { view }
            .padding(20)
            .frame(width: 600, alignment: .topLeading)
            .background(SaysoPalette.brandNavyDark)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: card)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 10_000)
        let url = URL(fileURLWithPath: directory).appendingPathComponent("control-vision-\(name).png")
        try png.write(to: url)
    }
}
