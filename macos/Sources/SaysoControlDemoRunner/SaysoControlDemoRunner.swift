import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SaysoControlDemo
import SaysoCore

@main
struct SaysoControlDemoRunner {
    @MainActor
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Demo failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "scenario" || arguments.first == "voice" {
            guard arguments.count == 3 || (arguments.count == 4 && arguments[3] == "--physical-escape") else {
                throw SaysoError.invalidAction("Usage: sayso-control-demo (scenario NAME | voice FILE) DIRECTORY [--physical-escape]")
            }
            let name: String
            if arguments[0] == "voice" {
                name = try await FixtureVoiceCommand.recognize(file: URL(fileURLWithPath: arguments[1]))
                FileHandle.standardError.write(Data("Local voice selected: \(name)\n".utf8))
            } else {
                name = arguments[1]
            }
            return try await ScenarioCommand.run(
                name: name, output: URL(fileURLWithPath: arguments[2], isDirectory: true),
                physicalEscape: arguments.count == 4
            )
        }
        guard CommandLine.arguments.count == 2 else {
            throw SaysoError.invalidAction("Pass an existing directory for fixture screenshots.")
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: output.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SaysoError.invalidAction("Screenshot directory does not exist.")
        }
        guard AXIsProcessTrusted() else { throw SaysoError.permissionDenied("Accessibility") }
        let binary = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            .deletingLastPathComponent().appendingPathComponent("SaysoControlFixture")
        let fixtureBundle = try FixtureApplication.create(executable: binary, in: output)
        let process = Process()
        process.executableURL = fixtureBundle.appendingPathComponent("Contents/MacOS/SaysoControlFixture")
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        var runningApp: NSRunningApplication?
        for _ in 0..<50 {
            runningApp = NSRunningApplication(processIdentifier: process.processIdentifier)
            if runningApp != nil || !process.isRunning { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let app = runningApp else {
            throw SaysoError.unavailable("Fixture process")
        }
        let controller = AXDesktopController()
        func capture() throws -> DesktopSnapshot {
            guard FixtureApplication.matches(pid: app.processIdentifier, expectedPID: process.processIdentifier,
                                             running: process.isRunning && !app.isTerminated,
                                             bundle: app.bundleURL, executable: app.executableURL,
                                             expectedBundle: fixtureBundle) else {
                throw SaysoError.unavailable("Fixture process exited")
            }
            let snapshot = try controller.capture(application: app)
            guard snapshot.processIdentifier == process.processIdentifier,
                  snapshot.windowTitle == "Control Fixture", !snapshot.isProtected else {
                throw SaysoError.staleTarget
            }
            return snapshot
        }
        var ready = false
        for _ in 0..<50 {
            if let snapshot = try? capture(), snapshot.observations.contains("Result: ready") {
                ready = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard ready else { throw SaysoError.unavailable("Fixture ready state") }
        try screenshot(pid: process.processIdentifier, to: output.appendingPathComponent("before.png"))

        let mode: ControlExecutionMode = .drive
        let engine = try ControlRunEngine(
            cycle: JevControlRunState(goal: "Complete fixture task"),
            mode: mode,
            plan: { request in (try FixtureDemoPlanner.plan(snapshot: request.snapshot), []) },
            capture: { (try capture(), app.bundleIdentifier) },
            execute: { step, approved, checkDispatch in
                _ = try capture()
                return try await controller.execute(
                    step, approved: approved, targetApplication: app, checkDispatch: checkDispatch, mode: mode
                )
            }
        )
        guard case let .review(step) = await engine.run() else {
            throw SaysoError.invalidAction("Expected a reviewed fixture click.")
        }
        guard step.candidateTitle == "Complete fixture task", case .press = step.action else {
            _ = await engine.cancel()
            throw SaysoError.invalidAction("Unexpected fixture action.")
        }
        print("Review: press \(step.candidateTitle ?? "") in Control Fixture. Type approve or deny:")
        let decision = readLine()
        if decision == "deny" {
            guard case .finished(.cancelled, _) = await engine.cancel(),
                  try capture().observations.contains("Result: ready") else {
                throw SaysoError.invalidAction("Denial did not preserve the ready result.")
            }
            try screenshot(pid: process.processIdentifier, to: output.appendingPathComponent("after-deny.png"))
            print("Denied. Result: ready")
        } else if decision == "approve" {
            let outcome = await engine.run(approving: step.id)
            guard case .finished(.completed, _) = outcome else {
                throw SaysoError.invalidAction("Fixture engine did not complete: \(outcome)")
            }
            guard try capture().observations.contains("Result: completed") else {
                throw SaysoError.invalidAction("Approved click did not produce the expected result.")
            }
            try screenshot(pid: process.processIdentifier, to: output.appendingPathComponent("after-approve.png"))
            print("Approved. Result: completed")
        } else {
            _ = await engine.cancel()
            throw SaysoError.invalidAction("Expected approve or deny; no action was approved.")
        }
    }

    static func screenshot(pid: pid_t, to url: URL) throws {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            throw SaysoError.unavailable("Fixture window")
        }
        let matches = windows.filter {
            ($0[kCGWindowOwnerPID as String] as? Int32) == pid &&
            ($0[kCGWindowName as String] as? String) == "Control Fixture" &&
            ($0[kCGWindowLayer as String] as? Int) == 0
        }
        guard matches.count == 1, let window = matches[0][kCGWindowNumber as String] as? Int else {
            throw SaysoError.unavailable("Unique fixture window")
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw SaysoError.invalidAction("Screenshot already exists.")
        }
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-l", String(window), url.path]
        try capture.run()
        capture.waitUntilExit()
        guard capture.terminationStatus == 0, FileManager.default.fileExists(atPath: url.path) else {
            throw SaysoError.unavailable("Fixture screenshot")
        }
    }
}
