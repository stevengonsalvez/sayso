import Foundation

/// The "ChatGPT plan" Control planner: one step planned by the Codex CLI the user installed and signed in with.
/// Sayso runs the CLI and never opens a Codex file. The lookup, the ownership rule, the trimmed environment
/// and the reading of `codex login status` are ported from Freefall (MIT), https://github.com/walidboulanouar/freefall.
///
/// Codex is locked down so that it can only answer:
/// - the model catalog it is given has no shell, patch, code-mode or sub-agent capability;
/// - every tool feature is switched off, as are web search and questions to the user;
/// - the user's config and rules are not loaded, the sandbox is read-only and nothing is ever approved;
/// - any event other than a message, reasoning or a warning stops the process and fails the step.
public struct ControlCodexPlan: Sendable {
    public enum SignIn: Equatable, Sendable {
        case missing, signedOut, apiKey, chatGPT, unknown

        public var summary: String {
            switch self {
            case .missing: "Codex CLI not found. Install it, then sign in with ChatGPT."
            case .signedOut: "Codex CLI found but not signed in."
            case .apiKey: "Codex is signed in with an API key, not a ChatGPT plan."
            case .chatGPT: "Codex CLI ready, signed in with ChatGPT."
            case .unknown: "Codex CLI found; could not tell if it is signed in."
            }
        }

        public var canSignIn: Bool { self == .signedOut || self == .apiKey || self == .unknown }
    }

    public static let defaultModel = "gpt-6-luna"

    /// Tool features switched off when this Codex has them (it refuses to start on a name it does not know).
    static let disabledFeatures = [
        "shell_tool", "unified_exec", "shell_snapshot", "apps", "plugins", "remote_plugin", "browser_use",
        "browser_use_external", "browser_use_full_cdp_access", "computer_use", "in_app_browser", "image_generation",
        "view_image", "multi_agent", "multi_agent_v2", "memories", "hooks", "goals", "sleep_tool", "tool_suggest",
        "skill_mcp_dependency_install", "request_permissions_tool", "code_mode_host",
    ]

    private static let settings = [
        #"approval_policy="never""#, "project_doc_max_bytes=0", "skills.include_instructions=false",
        "include_environment_context=false", "include_permissions_instructions=false",
        "include_collaboration_mode_instructions=false", "tools.experimental_request_user_input.enabled=false",
        #"model_reasoning_effort="low""#,
    ]

    let executable: String
    let environment: [String: String]
    var timeout: TimeInterval = 60
    var outputLimit = 256 * 1024

    init(executable: String, environment: [String: String]) {
        self.executable = executable
        self.environment = environment
    }

    /// The first trusted `codex` in the usual install folders or an absolute PATH folder, or nil.
    public static func installed(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> ControlCodexPlan? {
        let folders = candidateFolders(home: home)
            + (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return find(in: folders, environment: environment, home: home)
    }

    static func find(in folders: [String], environment: [String: String], home: String) -> ControlCodexPlan? {
        guard let codex = folders.lazy.filter({ $0.hasPrefix("/") })
            .map({ ($0 as NSString).appendingPathComponent("codex") })
            .first(where: trustedExecutable) else { return nil }
        return ControlCodexPlan(executable: codex,
                                environment: childEnvironment(environment, codex: codex, home: home))
    }

    static func candidateFolders(home: String) -> [String] {
        let nvm = "\(home)/.nvm/versions/node"
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: nvm)) ?? []
        return ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin",
                "\(home)/.bun/bin", "\(home)/.volta/bin", "\(home)/.cargo/bin"]
            + versions.sorted(by: >).map { "\(nvm)/\($0)/bin" }
    }

    /// Owned by root or this user, not writable by others, and group-writable only for wheel or admin.
    static func safeItem(_ path: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value,
              let group = (attributes[.groupOwnerAccountID] as? NSNumber)?.uint32Value,
              let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value,
              owner == 0 || owner == getuid(), mode & 0o002 == 0 else { return false }
        return mode & 0o020 == 0 || group == 0 || group == 80
    }

    /// An absolute executable file that only root, admins or this user can replace: the file and its folder,
    /// and for a link also the target and the target's folder.
    static func trustedExecutable(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let real = (path as NSString).resolvingSymlinksInPath
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isFolder), !isFolder.boolValue,
              FileManager.default.isExecutableFile(atPath: real) else { return false }
        return [(path as NSString).deletingLastPathComponent, real, (real as NSString).deletingLastPathComponent]
            .allSatisfy(safeItem)
    }

    /// No keys, and a PATH of trusted folders only (an npm install of Codex runs `node` from PATH).
    static func childEnvironment(_ environment: [String: String], codex: String, home: String) -> [String: String] {
        let keep: Set = [
            "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM", "CODEX_HOME", "SSL_CERT_FILE",
            "SSL_CERT_DIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY", "https_proxy", "http_proxy",
            "no_proxy", "all_proxy", "__CF_USER_TEXT_ENCODING",
        ]
        var child = environment.filter { keep.contains($0.key) || $0.key.hasPrefix("LC_") }
        let real = (codex as NSString).resolvingSymlinksInPath
        var path: [String] = []
        for folder in [(codex as NSString).deletingLastPathComponent, (real as NSString).deletingLastPathComponent]
            + candidateFolders(home: home) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        where !path.contains(folder) && safeItem(folder) {
            path.append(folder)
        }
        child["PATH"] = path.joined(separator: ":")
        return child
    }

    /// The status line of `codex login status` becomes a category; the text is not kept. Only whole status lines
    /// count, so a warning that mentions ChatGPT is not a sign-in. None, or two different ones, is unknown.
    static func classify(status: Int32, output: String) -> SignIn {
        var answers = Set<SignIn>()
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text == "Logged in using ChatGPT" {
                answers.insert(.chatGPT)
            } else if text == "Not logged in" {
                answers.insert(.signedOut)
            } else if text.hasPrefix("API key configured") || text.hasPrefix("Logged in using an API key") {
                answers.insert(.apiKey)
            } else if text.hasPrefix("Logged in using ") {
                answers.insert(.unknown)
            }
        }
        guard answers.count == 1, let answer = answers.first, status == 0 || answer == .signedOut else {
            return .unknown
        }
        return answer
    }

    public func signInStatus() async throws -> SignIn {
        try await withWorkFolder { folder in
            let result = try await run(["login", "status"], in: folder, timeout: 15, mergeErrors: true)
            return Self.classify(status: result.status, output: String(decoding: result.output, as: UTF8.self))
        }
    }

    /// `codex login` opens its own page in the browser and saves its own sign-in. Sayso keeps none of its output.
    public func signIn() async throws -> SignIn {
        try await withWorkFolder { folder in
            _ = try await run(["login"], in: folder, timeout: 180, mergeErrors: true, discard: true)
        }
        return try await signInStatus()
    }

    /// One planning step: the model's last message. Throws when Codex cannot be locked down or does anything
    /// other than answer.
    func answer(model: String, instructions: String, prompt: String) async throws -> String {
        switch try await signInStatus() {
        case .chatGPT: break
        case let other: throw ControlCodexPlanError.notSignedIn(other)
        }
        return try await withWorkFolder { folder in
            let arguments = try await lockedArguments(model: model, instructions: instructions, in: folder)
            let result = try await run(arguments, in: folder, input: Data(prompt.utf8), timeout: timeout,
                                       allowed: { try Self.checkEvents($0, ended: $1) })
            guard result.status == 0 else { throw ControlCodexPlanError.failed }
            return try Self.lastMessage(result.output)
        }
    }

    private func lockedArguments(model: String, instructions: String, in folder: URL) async throws -> [String] {
        let listed = try await run(["features", "list"], in: folder, timeout: 15)
        let features = Set(String(decoding: listed.output, as: UTF8.self).split(separator: "\n")
            .compactMap { $0.split(separator: " ").first.map(String.init) })
        guard listed.status == 0, features.contains("shell_tool") else { throw ControlCodexPlanError.unsupported }

        let models = try await run(["debug", "models"], in: folder, timeout: 15, outputLimit: 8 * 1024 * 1024)
        guard models.status == 0 else { throw ControlCodexPlanError.unsupported }
        let catalog = folder.appendingPathComponent("catalog.json")
        try Self.lockedCatalog(models.output, model: model, instructions: instructions).write(to: catalog)
        // A JSON string is also a TOML basic string for the characters a temporary path can hold.
        let quoted = String(decoding: try JSONEncoder().encode(catalog.path), as: UTF8.self)
            .replacingOccurrences(of: "\\/", with: "/")

        var arguments = [
            "exec", "--ignore-user-config", "--ignore-rules", "--ephemeral", "--json", "--skip-git-repo-check",
            "--sandbox", "read-only", "--cd", folder.appendingPathComponent("work").path, "--model", model,
            "--web-search", "disabled",
        ]
        for feature in Self.disabledFeatures where features.contains(feature) { arguments += ["--disable", feature] }
        for setting in Self.settings + ["model_catalog_json=\(quoted)"] { arguments += ["-c", setting] }
        return arguments + ["-"]
    }

    /// Codex's catalog cut to the chosen model, with no tool capability and Sayso's instructions.
    static func lockedCatalog(_ data: Data, model: String, instructions: String) throws -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else { throw ControlCodexPlanError.unsupported }
        guard var entry = models.first(where: { $0["slug"] as? String == model }) else {
            throw ControlCodexPlanError.modelNotOffered(models.compactMap { $0["slug"] as? String })
        }
        entry["shell_type"] = "disabled"
        entry["apply_patch_tool_type"] = NSNull()
        entry["tool_mode"] = NSNull()
        entry["multi_agent_version"] = NSNull()
        entry["experimental_supported_tools"] = [String]()
        entry["supports_search_tool"] = false
        entry["base_instructions"] = instructions
        entry["model_messages"] = NSNull()
        return try JSONSerialization.data(withJSONObject: ["models": [entry]])
    }

    private struct Event: Decodable {
        struct Item: Decodable {
            let type: String
            let text: String?
        }

        let type: String
        let item: Item?
    }

    private static func events(_ output: Data, ended: Bool) throws -> [Event] {
        var pieces = output.split(separator: 10, omittingEmptySubsequences: false)
        // While Codex runs, a last piece without a newline is still being written.
        if !ended { pieces = pieces.dropLast() }
        return try pieces.filter { !$0.isEmpty }.map { line in
            guard let event = try? JSONDecoder().decode(Event.self, from: Data(line)) else {
                throw ControlCodexPlanError.failed
            }
            return event
        }
    }

    /// Fails on any event outside this list, and on any item other than a message, reasoning or a warning.
    static func checkEvents(_ output: Data, ended: Bool) throws {
        for event in try events(output, ended: ended) {
            // An item is judged first, whatever event carries it.
            if let item = event.item, !["agent_message", "reasoning", "error"].contains(item.type) {
                throw ControlCodexPlanError.usedTool
            }
            switch event.type {
            case "thread.started", "turn.started", "turn.completed": continue
            case "item.started", "item.updated", "item.completed":
                guard event.item != nil else { throw ControlCodexPlanError.failed }
            default: throw ControlCodexPlanError.failed
            }
        }
    }

    /// The last message of the last turn that completed.
    static func lastMessage(_ output: Data) throws -> String {
        try checkEvents(output, ended: true)
        var message: String?
        var completed: String?
        var inTurn = false
        for event in try events(output, ended: true) {
            switch event.type {
            case "turn.started": (inTurn, message) = (true, nil)
            case "item.completed" where event.item?.type == "agent_message":
                guard inTurn else { throw ControlCodexPlanError.failed }
                message = event.item?.text
            case "turn.completed": (inTurn, completed) = (false, message)
            default: break
            }
        }
        guard let completed else { throw ControlCodexPlanError.failed }
        return completed
    }

    /// A private folder for one call, with an empty `work` folder as Codex's working directory.
    private func withWorkFolder<T>(_ body: (URL) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayso-codex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("work", isDirectory: true), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await body(folder)
    }

    /// Runs Codex with files for its input and output, so a child that outlives it cannot block Sayso.
    private func run(
        _ arguments: [String], in folder: URL, input: Data = Data(), timeout: TimeInterval,
        outputLimit limit: Int? = nil, mergeErrors: Bool = false, discard: Bool = false,
        allowed: (Data, _ ended: Bool) throws -> Void = { _, _ in }
    ) async throws -> (status: Int32, output: Data) {
        let inputFile = folder.appendingPathComponent("input")
        let outputFile = folder.appendingPathComponent("output")
        try input.write(to: inputFile)
        try Data().write(to: outputFile)
        let reading = try FileHandle(forReadingFrom: inputFile)
        let writing = try discard ? FileHandle.nullDevice : FileHandle(forWritingTo: outputFile)
        defer {
            try? reading.close()
            if !discard { try? writing.close() }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = folder.appendingPathComponent("work", isDirectory: true)
        process.standardInput = reading
        process.standardOutput = writing
        process.standardError = mergeErrors ? writing : FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        // shortcut: signals only Codex itself (its npm launcher passes them on). Use posix_spawn with a
        // process group if a child is ever seen to outlive it.
        defer {
            if process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    if process.isRunning { kill(pid, SIGKILL) }
                }
            }
        }
        let deadline = Date(timeIntervalSinceNow: timeout)
        let cap = limit ?? outputLimit
        func read() throws -> Data {
            let size = (try FileManager.default.attributesOfItem(atPath: outputFile.path)[.size] as? NSNumber)?.intValue
            guard (size ?? 0) <= cap else { throw ControlCodexPlanError.tooMuchOutput }
            return try Data(contentsOf: outputFile)
        }
        while process.isRunning {
            guard Date() < deadline else { throw ControlCodexPlanError.timedOut }
            try allowed(read(), false)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let output = try read()
        try allowed(output, true)
        return (process.terminationStatus, output)
    }
}

public enum ControlCodexPlanError: Error, Equatable, LocalizedError, Sendable {
    case notSignedIn(ControlCodexPlan.SignIn), unsupported, modelNotOffered([String]), failed, timedOut
    case tooMuchOutput, usedTool

    public var errorDescription: String? {
        switch self {
        case let .notSignedIn(status): status.summary
        case .unsupported: "This Codex CLI cannot be locked down. Update Codex and try again."
        case let .modelNotOffered(models):
            "Codex does not offer this model. Choose one of: \(models.joined(separator: ", "))."
        case .failed: "Codex could not plan this step."
        case .timedOut: "Codex took too long, so the step was stopped."
        case .tooMuchOutput: "Codex wrote too much, so the step was stopped."
        case .usedTool: "Codex tried to use a tool, so the step was stopped."
        }
    }
}
