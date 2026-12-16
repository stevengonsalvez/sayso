import AppKit
import SwiftUI

@MainActor
final class ControlGuidePanel {
    private final class PassivePanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?

    func show(_ action: String) {
        hide()
        guard let screen = NSScreen.main else { return }
        let hosting = NSHostingView(rootView: ControlGuideHint(action: action))
        let size = hosting.fittingSize
        let visible = screen.visibleFrame
        let frame = NSRect(
            x: visible.maxX - size.width - 18, y: visible.minY + 18,
            width: size.width, height: size.height
        )
        let panel = PassivePanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.contentView = hosting
        self.panel = panel
        panel.orderFrontRegardless()
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel = nil
    }
}
