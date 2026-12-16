import AppKit
import SwiftUI

final class FixtureAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct SaysoControlFixtureApp: App {
    @NSApplicationDelegateAdaptor(FixtureAppDelegate.self) private var delegate
    @State private var completed = false

    var body: some Scene {
        WindowGroup("Control Fixture") {
            VStack(spacing: 24) {
                Text("Offline Control Fixture")
                    .font(.title)
                Text(completed ? "Result: completed" : "Result: ready")
                    .accessibilityIdentifier("fixture-result")
                Button("Complete fixture task") {
                    completed = true
                }
                .accessibilityIdentifier("fixture-complete")
            }
            .frame(width: 480, height: 240)
            .padding()
            .onAppear { NSApp.activate(ignoringOtherApps: true) }
        }
    }
}
