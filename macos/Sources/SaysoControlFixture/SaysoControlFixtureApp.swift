import AppKit
import SwiftUI

private enum ScenarioLaunch {
    case primary(String)
    case secondary

    static var current: Self? {
        let arguments = CommandLine.arguments.dropFirst()
        switch arguments.first {
        case "--scenario-primary":
            return arguments.dropFirst().first.map(Self.primary)
        case "--scenario-secondary":
            return .secondary
        default:
            return nil
        }
    }

    var replacementFile: String? {
        if case let .primary(path) = self { return path }
        return nil
    }
}

final class FixtureAppDelegate: NSObject, NSApplicationDelegate {
    private var fixtureWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 512, height: 272),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Control Fixture"
        window.contentView = NSHostingView(rootView: FixtureContent(scenario: ScenarioLaunch.current))
        window.isReleasedWhenClosed = false
        window.center()
        fixtureWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct SaysoControlFixtureApp: App {
    @NSApplicationDelegateAdaptor(FixtureAppDelegate.self) private var delegate

    // The delegate owns the window. Process-based launches need no implicit scene opening.
    var body: some Scene { Settings { EmptyView() } }
}

private struct FixtureContent: View {
    let scenario: ScenarioLaunch?
    @State private var completed = false

    var body: some View {
        VStack(spacing: 24) {
            Text("Offline Control Fixture")
                .font(.title)
            if let scenario {
                ScenarioFixture(replacementFile: scenario.replacementFile)
            } else {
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
