import Foundation
import Testing
@testable import SaysoCore

@MainActor
@Suite("Control interop production binding")
struct ControlInteropBindingTests {
    @Test func observeAndActUseOpaqueIDsAndRequireExactReview() async throws {
        let fixture = Fixture()
        let pending = try fixture.send(["op": "observe"])
        #expect(pending["elements"] == nil)
        fixture.respond?(false)
        #expect(try fixture.send(["op": "observe", "approval": #require(pending["approval"] as? String)])["error"] as? String == "denied")
        let observed = try fixture.approve(["op": "observe"])
        #expect(!String(describing: observed).contains("private focused text"))
        let snapshot = try #require(observed["snapshot"] as? String)
        let elements = try #require(observed["elements"] as? [[String: Any]])
        let opaque = try #require(elements.first?["id"] as? String)
        #expect(opaque != "internal-ax-id")
        let action = ["op": "act", "snapshot": snapshot, "element": opaque, "action": "press"]
        #expect(try fixture.approve(action)["status"] as? String == "accepted")
        let engine = try #require(fixture.engine)
        guard case let .review(step) = await engine.run() else { Issue.record("Expected review"); return }
        #expect(fixture.executions == 0)
        #expect(await engine.run(approving: UUID()) == .unchanged)
        #expect(fixture.executions == 0)
        guard case .finished(.completed, _) = await engine.run(approving: step.id) else { Issue.record("Expected completion"); return }
        _ = await engine.run(approving: step.id)
        #expect(fixture.executions == 1)
    }

    @Test func taskConsentReviewAndAuditUseRealEngine() async throws {
        let fixture = Fixture()
        let request = ["op": "run_task", "goal": "Scroll fixture"]
        let pending = try fixture.send(request)
        fixture.respond?(false)
        var denied = request; denied["approval"] = try #require(pending["approval"] as? String)
        #expect(try fixture.send(denied)["error"] as? String == "denied")
        #expect(fixture.plans == 0)
        #expect(try fixture.approve(request)["status"] as? String == "accepted")
        let engine = try #require(fixture.engine)
        guard case let .review(step) = await engine.run() else { Issue.record("Expected review"); return }
        #expect(fixture.executions == 0)
        #expect(await engine.run(approving: UUID()) == .unchanged)
        guard case .finished(.completed, _) = await engine.run(approving: step.id) else { Issue.record("Expected completion"); return }
        #expect(fixture.executions == 1)
        let entries = await fixture.audit.entries()
        #expect(entries.contains { $0.decision?.verdict == .confirm })
        #expect(entries.contains { $0.effect == .observed })
    }

    @Test func changedOrProtectedTargetCannotDispatch() throws {
        let fixture = Fixture()
        let pending = try fixture.send(["op": "observe"])
        fixture.respond?(true)
        fixture.window = "Other fixture"
        #expect(try fixture.send(["op": "observe", "approval": #require(pending["approval"] as? String)])["error"] as? String == "stale_target")
        fixture.protected = true
        #expect(try fixture.approve(["op": "observe"])["error"] as? String == "unavailable")
        #expect(fixture.executions == 0)
    }

    @Test(arguments: [true, false])
    func preparationRejectsChangedWindowOrPlannerBeforeEngine(windowChanges: Bool) throws {
        var window = "Fixture"
        var planner = "local-a"
        var admitted: (JevControlRunState, String)?
        var plannerCalls = 0
        var actions = 0
        func context() -> String { "\(planner)|\(window)" }
        let snapshot = DesktopSnapshot(processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture",
                                       focusedRole: "AXWindow", focusedValue: "", isProtected: false)
        let adapter = ControlInteropBinding.make(isAllowed: { true }, authorizationContext: { context() },
            requestAuthorization: { _, respond in respond(true) }, capture: { snapshot },
            startAction: { _, _, _ in }, startTask: { cycle, context in admitted = (cycle, context) })
        let request = Data(#"{"v":1,"op":"run_task","goal":"Use fixture"}"#.utf8)
        let pending = try #require(JSONSerialization.jsonObject(with: adapter.handle(request)) as? [String: Any])
        let token = try #require(pending["approval"] as? String)
        let retry = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "run_task", "goal": "Use fixture", "approval": token])
        let accepted = try #require(JSONSerialization.jsonObject(with: adapter.handle(retry)) as? [String: Any])
        #expect(accepted["status"] as? String == "accepted")
        let admission = try #require(admitted)
        if windowChanges { window = "Other fixture" } else { planner = "local-b" }
        func prepare() throws -> ControlRunEngine {
            try ControlInteropBinding.validateAdmission(approved: admission.1, current: context())
            return try ControlRunEngine(cycle: admission.0, mode: .drive, requiresLocalReview: true,
                plan: { _ in plannerCalls += 1; return (.done, []) }, capture: { (snapshot, nil) },
                execute: { step, _, _ in actions += 1; return .init(step: step, effect: .observed, result: "Fixture") })
        }
        #expect(throws: SaysoError.self) { try prepare() }
        #expect(plannerCalls == 0)
        #expect(actions == 0)
    }

    @Test func staleAdmissionDoesNotStartMonitorOrReportAccepted() throws {
        var context = "original"
        var monitorStarts = 0
        var scheduleAllowed = true
        let snapshot = DesktopSnapshot(processIdentifier: 42, applicationName: "Fixture", windowTitle: "Fixture",
                                       focusedRole: "AXWindow", focusedValue: "", isProtected: false)
        let adapter = ControlInteropBinding.make(isAllowed: { true }, authorizationContext: { "original" },
            requestAuthorization: { _, respond in respond(true) }, capture: { snapshot },
            startAction: { _, _, _ in }, startTask: { _, approved in
                try ControlInteropBinding.admit(approved: approved, current: context) {
                    guard scheduleAllowed else { return false }
                    monitorStarts += 1
                    return true
                }
            })
        let request = Data(#"{"v":1,"op":"run_task","goal":"Use fixture"}"#.utf8)
        func call() throws -> [String: Any] {
            let pending = try #require(JSONSerialization.jsonObject(with: adapter.handle(request)) as? [String: Any])
            let token = try #require(pending["approval"] as? String)
            let retry = try JSONSerialization.data(withJSONObject: ["v": 1, "op": "run_task", "goal": "Use fixture", "approval": token])
            return try #require(JSONSerialization.jsonObject(with: adapter.handle(retry)) as? [String: Any])
        }
        context = "changed"
        #expect(try call()["error"] as? String == "unavailable")
        #expect(monitorStarts == 0)
        context = "original"
        scheduleAllowed = false
        #expect(try call()["error"] as? String == "unavailable")
        #expect(monitorStarts == 0)
        scheduleAllowed = true
        #expect(try call()["status"] as? String == "accepted")
        #expect(monitorStarts == 1)
    }

    @MainActor private final class Fixture {
        var window = "Fixture"
        var protected = false
        var respond: (@MainActor (Bool) -> Void)?
        var plans = 0
        var executions = 0
        var engine: ControlRunEngine?
        let audit = ControlAuditStore(fileURL: URL(fileURLWithPath: "/tmp/sayso-binding-audit-\(UUID().uuidString)"))
        var snapshot: DesktopSnapshot {
            .init(processIdentifier: 42, applicationName: "Fixture", windowTitle: window,
                  focusedRole: "AXWindow", focusedValue: "private focused text", isProtected: protected,
                  elements: [.init(id: "internal-ax-id", role: "AXButton", title: "Fixture button")])
        }
        lazy var adapter = ControlInteropBinding.make(
            isAllowed: { true }, authorizationContext: { self.snapshot.fingerprint },
            requestAuthorization: { _, respond in self.respond = respond }, capture: { self.snapshot },
            startAction: { step, _, _ in try self.start(cycle: .init(goal: "Use fixture"), step: step) },
            startTask: { cycle, _ in try self.start(cycle: cycle, step: nil) }
        )
        func start(cycle: JevControlRunState, step: ControlPlanStep?) throws {
            engine = try ControlRunEngine(cycle: cycle, mode: .drive, requiresLocalReview: true,
                plan: { request in
                    self.plans += 1
                    let planned = step ?? ControlPlanStep(action: .scroll(lines: 1, expectedFingerprint: request.snapshot.fingerprint), confidence: 0.9, reason: "Scroll fixture")
                    return (.execute(planned, finishes: true), [])
                }, capture: { (self.snapshot, nil) }, execute: { step, approved, checkDispatch in
                    try checkDispatch()
                    #expect(approved)
                    self.executions += 1
                    let entry = ControlAuditEntry(step: step, effect: .observed, result: "Fixture action")
                    await self.audit.append(entry)
                    return entry
                }, audit: audit)
        }
        func send(_ request: [String: String]) throws -> [String: Any] {
            var body = request; body["v"] = nil
            var object: [String: Any] = body; object["v"] = 1
            return try #require(JSONSerialization.jsonObject(with: adapter.handle(JSONSerialization.data(withJSONObject: object))) as? [String: Any])
        }
        func approve(_ request: [String: String]) throws -> [String: Any] {
            let pending = try send(request)
            let token = try #require(pending["approval"] as? String)
            respond?(true)
            var approved = request; approved["approval"] = token
            return try send(approved)
        }
    }
}
