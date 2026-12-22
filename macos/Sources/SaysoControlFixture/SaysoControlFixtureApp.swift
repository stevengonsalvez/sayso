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
                switch CommandLine.arguments.dropFirst().first {
                case "--scenario-primary":
                    ScenarioFixture(replacementFile: CommandLine.arguments.dropFirst(2).first)
                case "--scenario-secondary":
                    ScenarioFixture(replacementFile: nil)
                default:
                    Text(completed ? "Result: completed" : "Result: ready")
                        .accessibilityIdentifier("fixture-result")
                    Button("Complete fixture task") {
                        completed = true
                    }
                    .accessibilityIdentifier("fixture-complete")
                }
            }
            .frame(width: 480, height: 240)
            .padding()
            .onAppear { NSApp.activate(ignoringOtherApps: true) }
        }
    }
}


private struct ScenarioFixture: View {
    let replacementFile: String?
    @State private var result = "ready"
    @State private var replaced = false
    @State private var escapeReady = false

    var body: some View {
        if let replacementFile {
            VStack(spacing: 16) {
                Text("Scenario result: \(result)")
                    .accessibilityIdentifier("scenario-result")
                Button("Stage scenario") { result = "staged" }
                    .accessibilityIdentifier("scenario-stage")
                if replaced {
                    Button("Replacement action") { result = "replacement" }
                        .accessibilityIdentifier("scenario-replacement")
                } else {
                    Button("Finish scenario") { result = "finished" }
                        .accessibilityIdentifier("scenario-finish")
                }
                Button("Finish alternate") { result = "alternate" }
                    .accessibilityIdentifier("scenario-alternate")
                if escapeReady {
                    Text("Press Esc twice now")
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("scenario-escape-cue")
                }
            }
            .task {
                let cue = URL(fileURLWithPath: replacementFile).deletingLastPathComponent()
                    .appendingPathComponent("escape-cue")
                while !Task.isCancelled {
                    replaced = FileManager.default.fileExists(atPath: replacementFile)
                    escapeReady = FileManager.default.fileExists(atPath: cue.path)
                    do { try await Task.sleep(for: .milliseconds(50)) }
                    catch { return }
                }
            }
        } else {
            Text("Second fixture: \(result)")
                .accessibilityIdentifier("scenario-secondary-result")
            Button("Second fixture action") { result = "used" }
                .accessibilityIdentifier("scenario-secondary-action")
        }
    }
}
