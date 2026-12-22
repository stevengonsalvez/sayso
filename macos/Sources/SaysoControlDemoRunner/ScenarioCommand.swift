import AppKit
import ApplicationServices
import Foundation
import SaysoControlDemo
import SaysoCore

@MainActor
enum ScenarioCommand {
    static func run(name: String, output: URL, physicalEscape: Bool = false) async throws {
        guard let scenario = ControlScenario(rawValue: name), !physicalEscape || scenario == .doubleEscape else {
            throw SaysoError.invalidAction("Unknown scenario or invalid physical Escape option")
        }
        guard (try? output.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw SaysoError.invalidAction("Pass an existing evidence directory")
        }
        let evidence = output.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw SaysoError.invalidAction("Cannot create scenario evidence directory")
        }
        note("Evidence: \(evidence.path)")
        let failure = ControlScenarios.FailureEvidence(scenario: scenario)
        var ownedPrimary: OwnedApp?
        defer { ownedPrimary?.stop() }
        do {
            try await runScenario(scenario, evidence: evidence, physicalEscape: physicalEscape, failure: failure) {
                ownedPrimary = $0
            }
        } catch {
            let code = try? failure.write(error: error, to: evidence)
            if let ownedPrimary, (try? ownedPrimary.verify()) != nil {
                try? SaysoControlDemoRunner.screenshot(pid: ownedPrimary.pid, to: evidence.appendingPathComponent("failure.png"))
            }
            throw SaysoError.invalidAction(code.map { "Scenario failed at \(failure.stage.rawValue): \($0) (see failure.json)." }
                ?? "Scenario failed at \(failure.stage.rawValue) and the failure record could not be written.")
        }
    }

    private static func runScenario(
        _ scenario: ControlScenario, evidence: URL, physicalEscape: Bool, failure: ControlScenarios.FailureEvidence,
        rememberPrimary: (OwnedApp) -> Void
    ) async throws {
        guard AXIsProcessTrusted() else { throw SaysoError.permissionDenied("Accessibility") }
        if physicalEscape && !CGPreflightListenEventAccess() {
            throw SaysoError.permissionDenied("Input Monitoring")
        }
        failure.stage = .setup
        let replacement = evidence.appendingPathComponent("replace-control")
        let fixture = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            .deletingLastPathComponent().appendingPathComponent("SaysoControlFixture")
        let primaryBundle = try FixtureApplication.create(executable: fixture, in: evidence)
        let calculatorBundle = URL(fileURLWithPath: "/System/Applications/Calculator.app", isDirectory: true)
        let calculatorID = "com.apple.calculator"
        let controller = AXDesktopController()

        let primary = try await OwnedApp.launch(bundle: primaryBundle, arguments: ["--scenario-primary", replacement.path])
        rememberPrimary(primary)
        var second: OwnedApp?
        // A pre-existing Calculator belongs to the user. In that case use a separate disposable fixture.
        if NSRunningApplication.runningApplications(withBundleIdentifier: calculatorID).isEmpty,
           Bundle(url: calculatorBundle)?.bundleIdentifier == calculatorID {
            do {
                let calculator = try await OwnedApp.launch(bundle: calculatorBundle, arguments: ["-ApplePersistenceIgnoreState", "YES"])
                do {
                    try await activate(calculator)
                    try await waitFor("Fresh Calculator showing zero and key 7") {
                        let snapshot = try calculator.capture(controller)
                        let display = try calculator.read()
                        return display.contains("0") && !display.contains("7") &&
                            snapshot.elements.contains { $0.title == "7" && $0.supportsPress }
                    }
                    second = calculator
                } catch {
                    calculator.stop()
                    throw error
                }
            } catch {
                note("Fresh Calculator unavailable. Using second fixture.")
            }
        }
        if second == nil {
            let bundle = try FixtureApplication.create(executable: fixture, in: evidence)
            second = try await OwnedApp.launch(bundle: bundle, arguments: ["--scenario-secondary"])
        }
        guard let secondary = second else { throw SaysoError.unavailable("Second test app") }
        defer { secondary.stop() }

        let primarySurface = ControlScenarios.Surface(
            bundleIdentifier: primary.id, pressTitle: ControlScenarios.firstButton,
            initialObservation: "Scenario result: ready", effectObservation: "Scenario result: staged"
        )
        let isCalculator = secondary.id == calculatorID
        let secondarySurface = ControlScenarios.Surface(
            bundleIdentifier: secondary.id, pressTitle: isCalculator ? "7" : "Second fixture action",
            initialObservation: isCalculator ? "0" : "Second fixture: ready",
            effectObservation: isCalculator ? "7" : "Second fixture: used"
        )
        failure.stage = .secondaryReadiness
        if !isCalculator { try await activate(secondary, timeout: .seconds(15)) }
        try await waitFor("Second app initial state", timeout: .seconds(15)) {
            try secondary.read().contains(secondarySurface.initialObservation)
        }
        failure.stage = .primaryReadiness
        try await activate(primary, timeout: .seconds(15))
        try await waitFor("Primary fixture ready", timeout: .seconds(15)) {
            try primary.capture(controller).observations.contains(primarySurface.initialObservation)
        }

        func app(_ identifier: String) throws -> OwnedApp {
            switch identifier {
            case primary.id: primary
            case secondary.id: secondary
            default: throw SaysoError.staleTarget
            }
        }

        func front() throws -> OwnedApp {
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if pid == primary.pid { return primary }
            if pid == secondary.pid { return secondary }
            throw SaysoError.staleTarget
        }

        note("Apps: primary Control Fixture (PID \(primary.pid)), \(isCalculator ? "Calculator" : "second Control Fixture") (PID \(secondary.pid)).")
        failure.stage = .beforeScreenshot
        try SaysoControlDemoRunner.screenshot(pid: primary.pid, to: evidence.appendingPathComponent("before.png"))
        failure.stage = .scenario
        let report = try await ControlScenarios.run(
            scenario, primary: primarySurface, secondary: secondarySurface,
            capture: {
                let current = try front()
                return (try current.capture(controller), current.id)
            },
            read: { try app($0).read() },
            execute: { step, approved, checkDispatch in
                let current = try front()
                if case let .activate(identifier) = step.action {
                    let target = try app(identifier)
                    try target.verify()
                    guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier).map(\.processIdentifier)
                        == [target.pid] else { throw SaysoError.staleTarget }
                }
                _ = try current.capture(controller)
                return try await controller.execute(
                    step, approved: approved, targetApplication: current.application,
                    checkDispatch: checkDispatch, mode: .drive
                )
            },
            decide: { title, choices in
                let accepted = choices + ["deny", "cancel"].filter { !choices.contains($0) }
                note("Review: \(title). Enter \(accepted.joined(separator: " or ")).")
                return await readDecision() ?? "cancel"
            },
            switchApp: { try await activate(secondary) },
            replaceElement: {
                try Data().write(to: replacement, options: .withoutOverwriting)
                try await waitFor("Original control replaced") {
                    let surface = try primary.capture(controller)
                    return !surface.elements.contains { $0.title == ControlScenarios.finalButton }
                        && surface.elements.contains { $0.title == "Replacement action" }
                }
            },
            doubleEscape: { engine in
                if physicalEscape {
                    return try await waitForPhysicalEscape(engine) {
                        try primary.verify()
                        try Data().write(to: evidence.appendingPathComponent("escape-cue"), options: .withoutOverwriting)
                    }
                }
                note("Review: scripted double Escape while the approved action is preparing. Enter escape escape or deny or cancel.")
                guard await readDecision() == "escape escape" else {
                    return await engine.cancel(message: "Scenario stopped before double Escape.")
                }
                guard engine.pauseForUserTakeover(), await engine.run() == .paused else {
                    throw SaysoError.invalidAction("First Escape did not pause the run")
                }
                return await engine.cancel(message: "Scripted double Escape cancelled the run.")
            },
            failureEvidence: failure
        )
        if scenario == .doubleEscape {
            let expected = physicalEscape ? "Physical double Escape cancelled the run." : "Scripted double Escape cancelled the run."
            guard report.message == expected else { throw SaysoError.invalidAction("Double Escape trigger was not observed") }
        }
        failure.stage = .afterScreenshot
        try SaysoControlDemoRunner.screenshot(pid: primary.pid, to: evidence.appendingPathComponent("after.png"))
        failure.stage = .report
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(report)
        try json.write(to: evidence.appendingPathComponent("report.json"), options: .withoutOverwriting)
        FileHandle.standardOutput.write(json + Data([10]))
    }

    private static func activate(_ app: OwnedApp, timeout: Duration = .seconds(5)) async throws {
        try app.verify()
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid { return }
        try await waitFor("Activate test app", timeout: timeout) {
            try app.verify()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid { return true }
            _ = app.application.activate()
            return false
        }
    }

    private static func waitFor(
        _ message: String, timeout: Duration = .seconds(5), _ condition: () throws -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if (try? condition()) == true { return }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(100))))
        }
        throw SaysoError.unavailable(message)
    }

    private static func readDecision() async -> String? {
        let response = AsyncStream<String?>.makeStream()
        DispatchQueue.global().async {
            response.continuation.yield(readLine())
            response.continuation.finish()
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            response.continuation.finish()
        }
        defer { timeout.cancel() }
        for await line in response.stream { return line }
        return nil
    }

    private static func waitForPhysicalEscape(
        _ engine: ControlRunEngine, showCue: () throws -> Void
    ) async throws -> ControlRunEngine.Outcome {
        _ = NSApplication.shared
        var paused = false
        var emergency = false
        var unavailable = false
        let monitor = ControlInputMonitor(awaitingUserDecision: { true }, clarificationHotKey: { nil }) { signal in
            switch signal {
            case .takeover:
                if engine.pauseForUserTakeover() {
                    paused = true
                    note("Physical monitor: takeover")
                }
            case .emergencyCancel:
                emergency = true
                note("Physical monitor: emergency cancel")
            case .unavailable: unavailable = true
            }
        }
        guard monitor.start() else { throw SaysoError.permissionDenied("Input Monitoring") }
        defer { monitor.stop() }
        try showCue()
        note("Physical Escape: press Esc twice within one second while the approved action is preparing. Timeout 90 seconds.")
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(90))
        while clock.now < deadline && !unavailable {
            if emergency && paused { return await engine.cancel(message: "Physical double Escape cancelled the run.") }
            serviceInputTap()
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(20))))
        }
        _ = await engine.cancel()
        throw SaysoError.unavailable("Physical double Escape was not observed")
    }

    private static func serviceInputTap() {
        // The CLI has no NSApplication event loop driving the input tap.
        CFRunLoopRunInMode(.defaultMode, 0.02, true)
    }

    private static func note(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    private struct OwnedApp {
        let process: Process
        let application: NSRunningApplication
        let bundle: URL
        let executable: URL
        let id: String

        var pid: pid_t { process.processIdentifier }

        static func launch(bundle: URL, arguments: [String] = []) async throws -> Self {
            guard let info = Bundle(url: bundle), let id = info.bundleIdentifier, let executable = info.executableURL else {
                throw SaysoError.unavailable("Test application bundle")
            }
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            do {
                var application: NSRunningApplication?
                try await waitFor("Owned application process", timeout: .seconds(15)) {
                    guard process.isRunning else { return false }
                    application = NSRunningApplication(processIdentifier: process.processIdentifier)
                    return application?.bundleURL != nil
                }
                guard let application else { throw SaysoError.unavailable("Owned application") }
                let owned = Self(process: process, application: application, bundle: bundle, executable: executable, id: id)
                try owned.verify()
                return owned
            } catch {
                if process.isRunning { process.terminate() }
                throw error
            }
        }

        func stop() {
            if process.isRunning { process.terminate() }
        }

        func verify() throws {
            guard process.isRunning, !application.isTerminated, pid == application.processIdentifier,
                  application.bundleIdentifier == id,
                  application.bundleURL?.resolvingSymlinksInPath() == bundle.resolvingSymlinksInPath(),
                  application.executableURL?.resolvingSymlinksInPath() == executable.resolvingSymlinksInPath() else {
                throw SaysoError.staleTarget
            }
        }

        func capture(_ controller: AXDesktopController) throws -> DesktopSnapshot {
            try verify()
            _ = try window()
            let snapshot = try controller.capture(application: application)
            guard snapshot.processIdentifier == pid, !snapshot.isProtected, snapshot.windowTitle == title else {
                throw SaysoError.staleTarget
            }
            return snapshot
        }

        private var title: String { id == "com.apple.calculator" ? "Calculator" : "Control Fixture" }

        // Read only the single owned window, including when another test app has focus.
        private func window() throws -> AXUIElement {
            try verify()
            let root = AXUIElementCreateApplication(pid)
            guard AXUIElementSetMessagingTimeout(root, 0.25) == .success,
                  let windows: [AXUIElement] = attribute(kAXWindowsAttribute, of: root),
                  windows.count == 1, let window = windows.first,
                  attribute(kAXTitleAttribute, of: window) == title else {
                throw SaysoError.staleTarget
            }
            return window
        }

        func read() throws -> [String] {
            var pending = [try window()]
            var observed: [String] = []
            for _ in 0..<128 {
                guard let element = pending.popLast() else { break }
                let role: String? = attribute(kAXRoleAttribute, of: element)
                if role == (kAXStaticTextRole as String) || role == (kAXUnknownRole as String),
                   let value: String = attribute(kAXValueAttribute, of: element) {
                    if id == "com.apple.calculator" {
                        if let display = ControlScenarios.calculatorScenarioDisplay(value) { observed.append(display) }
                    } else {
                        observed.append(value.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                let children: [AXUIElement] = attribute(kAXChildrenAttribute, of: element) ?? []
                pending.append(contentsOf: children.reversed())
            }
            return observed
        }

        private func attribute<T>(_ name: String, of element: AXUIElement) -> T? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value as? T
        }
    }
}
