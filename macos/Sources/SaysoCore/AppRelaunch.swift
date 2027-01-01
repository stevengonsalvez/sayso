import AppKit
import Foundation

/// Relaunches the packaged app. macOS can keep reporting an old Input
/// Monitoring answer to a running process until it restarts, so onboarding
/// offers a relaunch that returns to the permissions step.
public enum AppRelaunch {
    /// The shell waits (at most about 10 seconds) for the old process to exit so the
    /// single-instance lock is free, then opens the bundle again.
    static let script = """
    i=0
    while kill -0 "$1" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i+1)); done
    exec /usr/bin/open "$2"
    """

    /// nil unless `bundlePath` is an `.app` bundle: a bare debug binary cannot be reopened.
    static func command(bundlePath: String, processIdentifier: Int32) -> (executable: String, arguments: [String])? {
        guard bundlePath.hasSuffix(".app") else { return nil }
        return ("/bin/sh", ["-c", script, "sh", String(processIdentifier), bundlePath])
    }

    /// Records the step to return to, starts the helper, then quits. Returns false
    /// (and does nothing) when this process is not a packaged app.
    @MainActor
    @discardableResult
    public static func relaunch(returningToOnboardingStep step: Int, resume: OnboardingResume = .init()) -> Bool {
        guard let command = command(
            bundlePath: Bundle.main.bundlePath,
            processIdentifier: ProcessInfo.processInfo.processIdentifier
        ) else { return false }
        resume.request(step: step)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        do {
            try process.run()
        } catch {
            resume.clear()
            return false
        }
        NSApplication.shared.terminate(nil)
        // terminate(nil) alone can leave this app running (seen on a packaged build), which
        // would leave the helper waiting; the helper reopens the bundle once this exits.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
        return true
    }
}

/// One-shot note, kept across a relaunch, of the onboarding step to reopen.
public struct OnboardingResume: @unchecked Sendable {
    static let key = "ai.sayso.notch.onboarding.resumeStep"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func request(step: Int) {
        defaults.set(step, forKey: Self.key)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.key)
    }

    /// Returns the requested step once, then forgets it.
    public func consume() -> Int? {
        guard defaults.object(forKey: Self.key) != nil else { return nil }
        let step = defaults.integer(forKey: Self.key)
        clear()
        return step
    }
}
