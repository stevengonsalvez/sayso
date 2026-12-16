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

    @Test func onlyVisibleReviewPhaseAllowsPointerTravel() {
        #expect(ControlVisionWorkflow.Phase.awaitingReview.awaitsUserDecision)
        #expect(!ControlVisionWorkflow.Phase.working.awaitsUserDecision)
        #expect(!ControlVisionWorkflow.Phase.inactive.awaitsUserDecision)
    }

    @Test func renderVisionReviewUsingSyntheticWindow() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["SAYSO_VISION_PNG_DIR"] ?? environment["SAYSO_CONTROL_RENDER_DIR"],
              !directory.isEmpty else {
            return
        }
        let fixture = ImageRenderer(content: VStack(alignment: .leading, spacing: 14) {
            Text("Fixture Checklist").font(.title2.bold())
            Divider()
            Label("Review sample", systemImage: "checkmark.circle")
            Label("Preview sample", systemImage: "circle")
        }
        .padding(22)
        .frame(width: 470, height: 190, alignment: .topLeading)
        .background(Color(red: 0.92, green: 0.95, blue: 0.99))
        .environment(\.colorScheme, .light))
        let image = try #require(fixture.cgImage)
        let model = try ControlPlannerModel(parsing: "ollama:fixture-vision")
        let planner = try ControlVisionPlanner(model: model, apiKey: nil, cloudConsent: false)
        #expect(planner.destination.contains("fixture-vision"))
        let before = try render(ControlVisionExportCard(
            image: image, destination: planner.destination, send: {}, discard: {}
        ))
        let after = try render(ControlVisionReviewCard(
            review: .init(id: UUID(), image: image, normalizedPoint: CGPoint(x: 0.064, y: 0.58),
                          targetLabel: "Preview sample"),
            approve: {}, discard: {}
        ))
        let longDestination = try render(ControlVisionExportCard(
            image: image, destination: String(repeating: planner.destination + " ", count: 8),
            send: {}, discard: {}
        ))
        #expect(before.width == after.width)
        #expect(longDestination.width == before.width)
        #expect(longDestination.height > before.height)

        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try before.png.write(to: output.appendingPathComponent("control-vision-before.png"), options: .atomic)
        try after.png.write(to: output.appendingPathComponent("control-vision-after.png"), options: .atomic)
    }

    private func render<Content: View>(_ view: Content) throws -> (png: Data, width: Int, height: Int) {
        let host = NSHostingView(rootView: ControlVisionPanelContent { view })
        let size = host.fittingSize
        #expect(size.width == ControlVisionPanelContent<Content>.width)
        #expect(size.height > 240)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 3_000)
        return (png, bitmap.pixelsWide, bitmap.pixelsHigh)
    }
}
