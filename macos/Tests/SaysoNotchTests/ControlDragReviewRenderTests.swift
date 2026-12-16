import AppKit
import SaysoCore
import SwiftUI
import Testing
@testable import SaysoNotch

@MainActor
@Suite struct ControlDragReviewRenderTests {
    @Test func rendersDragReviewBeforeAndAfterPointerDisclosure() async throws {
        let goal = "drag Sample A to Sample B"
        let snapshot = DesktopSnapshot(
            processIdentifier: 42, applicationName: "Fixture", windowTitle: "Sample workspace",
            focusedRole: "AXWindow", focusedValue: "", isProtected: false,
            elements: [
                .init(id: "sample-a", role: "AXRow", title: "Sample A", supportsPointerClick: true),
                .init(id: "sample-b", role: "AXRow", title: "Sample B", supportsPointerClick: true)
            ]
        )
        let run = try ControlRunEngine(
            cycle: .init(goal: goal), mode: .drive,
            plan: { _ in
                Issue.record("Synthetic drag should use the grounded command")
                return (.blocked, [])
            },
            capture: { (snapshot, nil) },
            execute: { _, _, _ in
                Issue.record("Offscreen review rendering must never execute an action")
                throw CancellationError()
            }
        )
        guard case let .review(step) = await run.run() else {
            Issue.record("Expected a review before any pointer action")
            return
        }
        let disclosure = "Moves the pointer. "
        let previousReason = try #require(step.reason.hasPrefix(disclosure)
            ? String(step.reason.dropFirst(disclosure.count)) : nil)
        #expect(previousReason.contains("Sample A to Sample B (interruption may select the source)"))
        let previous = try render(reason: previousReason, goal: goal)
        let after = try render(reason: step.reason, goal: goal)
        #expect(previous.width == after.width)
        #expect(previous.height == after.height)
        #expect(previous.png != after.png)
        #expect(await run.sessionState().actionCount == 0)

        if let directory = ProcessInfo.processInfo.environment["SAYSO_CONTROL_RENDER_DIR"], !directory.isEmpty {
            let output = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            // Retain the genuine production render from the previous hosted revision.
            let baseline = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("UITests/Screenshots/control-drag-review-before.png")
            let before = try Data(contentsOf: baseline)
            try before.write(to: output.appendingPathComponent("control-drag-review-before.png"), options: .atomic)
            try after.png.write(to: output.appendingPathComponent("control-drag-review-after.png"), options: .atomic)
        }
    }

    private func render(reason: String, goal: String) throws -> (png: Data, width: Int, height: Int) {
        let bus = SaysoEventBus()
        let host = SaysoModuleHost(modules: [ControlModule()], events: bus)
        host.enable("control")
        let coordinator = ControlRunCoordinator(bus: bus)
        _ = coordinator.begin(goal: goal)
        let stepID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000168"))
        coordinator.requestReview(reason: reason, stepID: stepID)
        let review = try #require(host.engine.primary)
        let status = NotchStatusPolicy.resolve(
            partialText: "", isLive: false, isControl: true, notice: nil,
            controlStatus: "", primary: review
        )
        #expect(review.kind == .confirmation)
        #expect(status.criticalActions.map(\.title) == ["Approve", "Deny"])
        #expect(status.text.contains(reason))

        let content = VStack(spacing: 8) {
            NotchModuleActivityRows(status: status, showsActivity: true, collapse: {}, perform: { _ in }, tap: { _ in })
        }
        .padding(14)
        .frame(
            width: NotchPanelController.floatingExpandedSize.width,
            height: NotchPanelController.floatingExpandedSize.height
        )
        .background(SaysoPalette.brandNavySurface)
        .environment(\.colorScheme, .dark)

        let view = NSHostingView(rootView: content)
        view.frame = CGRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 3_000)
        return (png, bitmap.pixelsWide, bitmap.pixelsHigh)
    }
}
