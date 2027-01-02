import Foundation
import Testing
@testable import SaysoCore

/// A stub `codex` in a private folder: no real CLI, no account, no network.
private struct StubCodex {
    let folder: URL
    var path: String { folder.appendingPathComponent("codex").path }

    init(status: String = "Logged in using ChatGPT", statusCode: Int = 0, features: String = "shell_tool view_image",
         exec: String = StubCodex.reply(#"{\"command\":\"scroll down\",\"confidence\":0.9}\n{\"done\":true}"#)) throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("stub-codex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try write("status", status)
        try write("exec.sh", exec)
        try write("models.json", """
            {"models":[{"slug":"gpt-6-luna","shell_type":"unified_exec","apply_patch_tool_type":"freeform",
            "tool_mode":"code_mode_only","multi_agent_version":"v2","experimental_supported_tools":["clock"],
            "supports_search_tool":true,"model_messages":{"a":"b"},"base_instructions":"codex"},{"slug":"gpt-other"}]}
            """)
        let list = features.split(separator: " ").map { "\($0) stable true" }.joined(separator: "\n")
        try write("features", list)
        try write("codex", """
            #!/bin/sh
            d="$(dirname "$0")"
            printf '%s\\n' "$@" >> "$d/args"
            case "$1 $2" in
              "login status") cat "$d/status" >&2; exit \(statusCode) ;;
              "features list") cat "$d/features" ;;
              "debug models") cat "$d/models.json" ;;
              "exec "*)
                env > "$d/env"; pwd > "$d/cwd"; ls -A . > "$d/ls"; cat > "$d/stdin"
                for a in "$@"; do case "$a" in model_catalog_json=*)
                  p="${a#model_catalog_json=}"; p="${p#?}"; cp "${p%?}" "$d/catalog" ;; esac; done
                . "$d/exec.sh" ;;
            esac
            """)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    }

    /// `text` is already escaped for a JSON string.
    static func reply(_ text: String) -> String {
        """
        cat <<'EVENTS'
        {"type":"thread.started","thread_id":"t"}
        {"type":"turn.started"}
        {"type":"item.completed","item":{"id":"w","type":"error","message":"a warning"}}
        {"type":"item.completed","item":{"id":"a","type":"agent_message","text":"\(text)"}}
        {"type":"turn.completed","usage":{}}
        EVENTS
        """
    }

    func write(_ name: String, _ content: String) throws {
        try Data((content + "\n").utf8).write(to: folder.appendingPathComponent(name))
    }

    func read(_ name: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    func plan(environment: [String: String] = ["HOME": "/tmp"]) throws -> ControlCodexPlan {
        try #require(ControlCodexPlan.find(in: [folder.path], environment: environment, home: "/nowhere"))
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

/// One planning call on the CLI itself, without the planner around it.
private func answer(_ codex: ControlCodexPlan, model: String = "gpt-6-luna") async throws -> String {
    try await codex.answer(model: model, instructions: "fixture instructions", prompt: "fixture prompt")
}

@Suite
struct ControlCodexPlanTests {
    private static let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Fixture", windowTitle: "Sample",
        focusedRole: "AXTextField", focusedValue: "", isProtected: false, elements: []
    )

    private func lines(_ codex: ControlCodexPlan?, model: ControlPlannerModel = .chatGPTPlan,
                       consent: Bool = true) async throws -> [String] {
        let planner = ControlModelPlanner(model: model, apiKey: nil, cloudConsent: consent,
                                          configuration: { .ephemeral }, installedApplications: { [] },
                                          codex: { codex })
        var lines: [String] = []
        for try await line in planner.lines(goal: "scroll down the fixture", snapshot: Self.snapshot,
                                            recentActions: []) {
            lines.append(line)
        }
        return lines
    }

    @Test func aStepIsPlannedByALockedDownCodex() async throws {
        let stub = try StubCodex()
        defer { stub.remove() }
        let codex = try stub.plan(environment: ["HOME": "/tmp", "OPENAI_API_KEY": "fixture-key",
                                                "CODEX_API_KEY": "fixture-key"])

        #expect(try await lines(codex) == [#"{"command":"scroll down","confidence":0.9}"#, #"{"done":true}"#])

        let arguments = try #require(stub.read("args")).split(separator: "\n").map(String.init)
        for expected in ["--ignore-user-config", "--ignore-rules", "--ephemeral", "read-only", "disabled",
                         #"approval_policy="never""#, "shell_tool", "view_image",
                         "tools.experimental_request_user_input.enabled=false"] {
            #expect(arguments.contains(expected))
        }
        // A feature this Codex does not have is not named: Codex would refuse to start.
        #expect(!arguments.contains("plugins"))
        #expect(!arguments.contains(where: { $0.contains("dangerously") }))
        #expect(stub.read("env")?.contains("fixture-key") == false)
        #expect(stub.read("cwd")?.hasSuffix("/work\n") == true)
        #expect(stub.read("ls") == "")
        #expect(stub.read("stdin")?.contains("scroll down the fixture") == true)

        let written = try #require(stub.read("catalog"))
        let catalog = try #require(JSONSerialization.jsonObject(with: Data(written.utf8)) as? [String: Any])
        let models = try #require(catalog["models"] as? [[String: Any]])
        let model = try #require(models.first)
        #expect(models.count == 1)
        #expect(model["shell_type"] as? String == "disabled")
        #expect(model["apply_patch_tool_type"] is NSNull)
        #expect(model["tool_mode"] is NSNull)
        #expect(model["multi_agent_version"] is NSNull)
        #expect((model["experimental_supported_tools"] as? [String])?.isEmpty == true)
        #expect(model["base_instructions"] as? String == ControlModelOffer.instructions)
    }

    @Test func aCommandThatWasNotOfferedIsRefused() async throws {
        let stub = try StubCodex(exec: StubCodex.reply(#"{\"command\":\"open Terminal\",\"confidence\":1}"#))
        defer { stub.remove() }
        let codex = try stub.plan()
        await #expect(throws: ControlModelPlannerError.invalidLine) { try await lines(codex) }
    }

    @Test func aToolCallStopsCodexAndFailsTheStep() async throws {
        let stub = try StubCodex(exec: """
            echo '{"type":"item.started","item":{"id":"c","type":"command_execution"}}'
            sleep 30
            touch "$d/survived"
            """)
        defer { stub.remove() }
        let codex = try stub.plan()
        let start = Date()
        await #expect(throws: ControlCodexPlanError.usedTool) { try await answer(codex) }
        #expect(Date().timeIntervalSince(start) < 20)
        #expect(stub.read("survived") == nil)
    }

    @Test func timeAndOutputAreLimited() async throws {
        let slow = try StubCodex(exec: "sleep 30")
        let loud = try StubCodex(exec: "head -c 5000 /dev/zero; sleep 30")
        defer { slow.remove(); loud.remove() }
        var hurried = try slow.plan()
        hurried.timeout = 0.5
        var capped = try loud.plan()
        capped.outputLimit = 1000
        let start = Date()
        await #expect(throws: ControlCodexPlanError.timedOut) { try await answer(hurried) }
        await #expect(throws: ControlCodexPlanError.tooMuchOutput) { try await answer(capped) }
        #expect(Date().timeIntervalSince(start) < 20)
    }

    @Test(arguments: [
        ("Logged in using ChatGPT", ControlCodexPlan.SignIn.chatGPT),
        ("Logged in using an API key - sk-***", .apiKey),
        ("Not logged in", .signedOut),
        ("something else", .unknown),
        ("API key configured - sk-***", .apiKey),
        ("warning: ChatGPT plan check skipped\nAPI key configured - sk-***", .apiKey),
        ("warning: could not refresh ChatGPT", .unknown),
        ("Logged in using ChatGPT\nAPI key configured - sk-***", .unknown),
        ("Logged in using access token", .unknown),
    ])
    func onlyAChatGPTSignInRuns(output: String, expected: ControlCodexPlan.SignIn) async throws {
        let stub = try StubCodex(status: output, statusCode: expected == .signedOut ? 1 : 0)
        defer { stub.remove() }
        let codex = try stub.plan()
        #expect(try await codex.signInStatus() == expected)
        guard expected != .chatGPT else { return }
        await #expect(throws: ControlCodexPlanError.notSignedIn(expected)) { try await answer(codex) }
        #expect(stub.read("env") == nil)
    }

    private static let started = #"{"type":"turn.started"}"#
    private static let completed = #"{"type":"turn.completed","usage":{}}"#
    private static let message = #"{"type":"item.completed","item":{"id":"a","type":"agent_message","text":"{\"done\":true}"}}"#

    /// Codex's stdout is exactly `events`, with no newline added at the end.
    private func planned(events: String) async throws -> String {
        let stub = try StubCodex(exec: #"cat "$d/events""#)
        defer { stub.remove() }
        try Data(events.utf8).write(to: stub.folder.appendingPathComponent("events"))
        return try await answer(try stub.plan())
    }

    @Test func theLastEventCountsWithoutANewline() async throws {
        let turn = [Self.started, Self.message, Self.completed].joined(separator: "\n")
        #expect(try await planned(events: turn) == #"{"done":true}"#)
        await #expect(throws: ControlCodexPlanError.failed) {
            try await planned(events: turn + "\n" + #"{"type":"turn.comp"#)
        }
        await #expect(throws: ControlCodexPlanError.usedTool) {
            try await planned(events: turn + "\n" + #"{"type":"item.started","item":{"id":"c","type":"command_execution"}}"#)
        }
    }

    @Test(arguments: [
        #"{"type":"turn.failed","error":{"message":"no"}}"#,
        #"{"type":"error","message":"no"}"#,
        #"{"type":"something.new"}"#,
        #"{"type":"item.completed"}"#,
    ])
    func onlyKnownEventsPass(event: String) async throws {
        let turn = [Self.started, Self.message, Self.completed, event].joined(separator: "\n") + "\n"
        await #expect(throws: ControlCodexPlanError.failed) { try await planned(events: turn) }
    }

    @Test func theMessageComesFromACompletedTurn() async throws {
        let events = [Self.started, Self.completed, Self.started, Self.message].joined(separator: "\n") + "\n"
        await #expect(throws: ControlCodexPlanError.failed) { try await planned(events: events) }
    }

    @Test(arguments: ["thread.started", "turn.started", "turn.completed"])
    func aForbiddenItemFailsOnAnyEvent(type: String) async throws {
        let event = #"{"type":"\#(type)","item":{"id":"c","type":"command_execution"}}"#
        let turn = [Self.started, Self.message, Self.completed, event].joined(separator: "\n") + "\n"
        await #expect(throws: ControlCodexPlanError.usedTool) { try await planned(events: turn) }
    }

    @Test(arguments: [
        [ControlCodexPlanTests.message, ControlCodexPlanTests.completed],
        [ControlCodexPlanTests.started, ControlCodexPlanTests.message, ControlCodexPlanTests.completed,
         ControlCodexPlanTests.message],
    ])
    func aMessageOutsideATurnFails(events: [String]) async throws {
        await #expect(throws: ControlCodexPlanError.failed) {
            try await planned(events: events.joined(separator: "\n") + "\n")
        }
    }

    @Test func aCodexThatCannotBeLockedDownDoesNotRun() async throws {
        let old = try StubCodex(features: "view_image")
        let stub = try StubCodex()
        defer { old.remove(); stub.remove() }
        let codex = try old.plan()
        await #expect(throws: ControlCodexPlanError.unsupported) { try await answer(codex) }
        #expect(old.read("env") == nil)
        let other = try stub.plan()
        await #expect(throws: ControlCodexPlanError.modelNotOffered(["gpt-6-luna", "gpt-other"])) {
            try await answer(other, model: "gpt-none")
        }
        #expect(stub.read("env") == nil)
    }

    @Test func consentAndAnInstalledCodexAreRequired() async throws {
        await #expect(throws: ControlCodexPlanError.notSignedIn(.missing)) { try await lines(nil) }
        await #expect(throws: ControlModelPlannerError.missingCloudConsent) { try await lines(nil, consent: false) }
    }

    @Test func onlyATrustedAbsoluteCodexIsUsed() throws {
        let stub = try StubCodex()
        defer { stub.remove() }
        #expect(ControlCodexPlan.trustedExecutable(stub.path))
        #expect(!ControlCodexPlan.trustedExecutable("codex"))
        #expect(ControlCodexPlan.find(in: ["", ".", "bin"], environment: [:], home: "/nowhere") == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o707], ofItemAtPath: stub.path)
        #expect(!ControlCodexPlan.trustedExecutable(stub.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o707], ofItemAtPath: stub.folder.path)
        #expect(!ControlCodexPlan.trustedExecutable(stub.path))
    }
}
