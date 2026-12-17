import AppKit
import SaysoCore
import SwiftUI
import Testing
@testable import SaysoNotch

@MainActor
@Test func renderInsertionPermissionNotice() throws {
    guard let directory = ProcessInfo.processInfo.environment["SAYSO_CONTROL_RENDER_DIR"],
          !directory.isEmpty else { return }
    let blocked = TextOutput.PasteFailure.accessibilityRequired.userMessage
    for (name, message) in [("before", "Final text copied to clipboard."), ("after", blocked)] {
        let banner = NoticeBanner(text: message, dismiss: {})
            .padding(12)
            .frame(width: 440)
            .background(SaysoPalette.brandNavySurface)
            .environment(\.colorScheme, .dark)
        let image = try #require(ImageRenderer(content: banner).cgImage)
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("control-insertion-\(name).png"))
    }
}
