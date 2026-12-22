import Foundation

// Instant command idea: Freefall (MIT), walidboulanouar/freefall, commit 38935eb473e6.
enum InstantControlCommand {
    static func isTrustedCalculatorLaunch(
        command: String, action: DesktopAction, applications: [InstalledDesktopApplication]
    ) -> Bool {
        let systemPath = "/System/Applications/Calculator.app"
        guard command.lowercased() == ControlTryNowPolicy.expectedCommand,
              case let .activateApplication(bundleIdentifier, url) = action,
              bundleIdentifier == ControlTryNowPolicy.calculatorBundleIdentifier,
              url == URL(fileURLWithPath: systemPath, isDirectory: url.hasDirectoryPath),
              url.resolvingSymlinksInPath().path == systemPath,
              DesktopApplicationResolver.resolve("Calculator", in: applications.filter { $0.applicationURL != url }) == .notFound
        else { return false }
        return InstalledDesktopApplication.validatesLaunchTarget(bundleIdentifier: bundleIdentifier, applicationURL: url)
    }

    static func match(_ goal: String, applications: [InstalledDesktopApplication]) -> String? {
        var command = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = command.last, ".!?".contains(last) {
            command.removeLast()
            command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lower = command.lowercased()
        if ["scroll up", "scroll down", "scroll up a bit", "scroll down a bit", "next tab"].contains(lower) { return command }
        let words = lower.split(separator: " ")
        if words.count == 4, words[0] == "scroll", ["up", "down"].contains(words[1]),
           ["line", "lines"].contains(words[3]),
           !words[2].isEmpty, words[2].allSatisfy({ $0.isASCII && $0.isNumber }),
           let count = Int(words[2]), (1...100).contains(count) {
            return command
        }
        guard lower.hasPrefix("open ") else { return nil }
        let name = String(command.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        let loweredName = name.lowercased()
        guard !name.contains(":"), !name.contains("/"),
              (!name.contains(".") || loweredName.hasSuffix(".app")), !loweredName.contains(" and "),
              !loweredName.contains(" then "), name.rangeOfCharacter(from: CharacterSet(charactersIn: ",;!?\n\r")) == nil else { return nil }
        switch DesktopApplicationResolver.resolve(name, in: applications) {
        case .resolved, .ambiguous: return command
        case .notFound: return nil
        }
    }
}
