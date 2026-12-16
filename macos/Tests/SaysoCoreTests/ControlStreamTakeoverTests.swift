import Foundation
import Testing
@testable import SaysoCore

@MainActor
struct ControlStreamTakeoverTests {
    @Test func pauseWhileWaitingForNextLineStopsOldProvider() async throws {
        let desktop = Desktop()
        let opened = AsyncStream<Bool>.makeStream()
        let old = AsyncThrowingStream<String, Error>(unfolding: {
            opened.continuation.yield(true)
            try await Task.sleep(for: ControlStreamTestTiming.deadlockBackstop)
            Issue.record("The pending stream read did not cancel.")
            return nil
        })
        let watchdog = Task {
            try await Task.sleep(for: ControlStreamTestTiming.deadlockBackstop)
            opened.continuation.yield(false)
        }
        defer {
            watchdog.cancel()
            opened.continuation.finish()
        }
        let engine = try desktop.engine { _ in old }

        let run = Task { await engine.run() }
        defer { run.cancel() }
        for await didOpen in opened.stream {
            #expect(didOpen)
            break
        }
        #expect(engine.pauseForUserTakeover())
        #expect(await run.value == .paused)
        #expect(desktop.executed.isEmpty)
        #expect(await engine.run() == .paused)
    }

    @Test func rapidResumeRestartsAtFreshGenerationAndDropsOldLine() async throws {
        let desktop = Desktop()
        let old = AsyncThrowingStream<String, Error>.makeStream()
        let opened = AsyncStream<Bool>.makeStream()
        let watchdog = Self.bound(opened.continuation, producer: old.continuation)
        defer {
            watchdog.cancel()
            old.continuation.finish()
            opened.continuation.finish()
        }
        var snapshots: [DesktopSnapshot] = []
        let engine = try desktop.engine { request in
            snapshots.append(request.snapshot)
            if snapshots.count == 1 {
                opened.continuation.yield(true)
                return old.stream
            }
            return Self.lines(Self.scrollUp, Self.done)
        }

        let run = Task { await engine.run() }
        defer { run.cancel() }
        for await didOpen in opened.stream {
            #expect(didOpen)
            break
        }
        let original = desktop.snapshot
        #expect(engine.pauseForUserTakeover())
        desktop.elementID = "fixture-2"
        #expect(engine.resumeAfterUserTakeover())
        old.continuation.yield(Self.scrollDown)
        old.continuation.finish()
        #expect(await run.value == .finished(.completed, message: "Control completed"))
        #expect(snapshots == [original, desktop.snapshot])
        #expect(desktop.executed.map(\.step.action) == [
            .scroll(lines: 6, expectedFingerprint: desktop.snapshot.fingerprint)
        ])
    }

    @Test func resumedReviewCannotReuseApprovalOrBufferedCommands() async throws {
        let desktop = Desktop()
        var turns = 0
        let engine = try desktop.engine { _ in
            turns += 1
            return turns == 1 ? Self.lines(Self.click, Self.scrollDown, Self.done) : Self.lines(Self.click, Self.done)
        }
        guard case let .review(old) = await engine.run() else {
            Issue.record("Initial click was not reviewed.")
            return
        }
        #expect(engine.pauseForUserTakeover())
        desktop.elementID = "fixture-2"
        #expect(engine.resumeAfterUserTakeover())
        #expect(await engine.run(approving: old.id) == .unchanged)
        guard case let .review(fresh) = await engine.run() else {
            Issue.record("Resume did not request new review.")
            return
        }
        #expect(turns == 2)
        #expect(fresh.id != old.id)
        #expect(fresh.action == .press(elementID: "fixture-2", expectedFingerprint: desktop.snapshot.fingerprint))
        #expect(await engine.run(approving: old.id) == .unchanged)
        #expect(desktop.executed.isEmpty)
        #expect(await engine.run(approving: fresh.id) == .finished(.completed, message: "Control completed"))
        #expect(desktop.executed.map(\.step.id) == [fresh.id])
        #expect(desktop.executed.map(\.approved) == [true])
    }

    @Test func takeoverDuringApprovedPreparationDiscardsBufferedStreamTail() async throws {
        let desktop = Desktop()
        let started = AsyncStream<Bool>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let watchdog = Task {
            try await Task.sleep(for: ControlStreamTestTiming.deadlockBackstop)
            started.continuation.yield(false)
            release.continuation.finish()
        }
        defer {
            watchdog.cancel()
            started.continuation.finish()
            release.continuation.finish()
        }
        desktop.beforeDispatch = {
            started.continuation.yield(true)
            for await _ in release.stream { break }
        }
        var turns = 0
        let engine = try desktop.engine { _ in
            turns += 1
            return turns == 1 ? Self.lines(Self.click, Self.scrollDown, Self.done) : Self.lines(Self.scrollUp, Self.done)
        }
        guard case let .review(review) = await engine.run() else {
            Issue.record("Expected review for the first streamed click.")
            return
        }

        let running = Task { await engine.run(approving: review.id) }
        defer { running.cancel() }
        for await didStart in started.stream {
            guard didStart else {
                Issue.record("Approved action did not enter executor preparation.")
                return
            }
            break
        }
        #expect(engine.pauseForUserTakeover())
        #expect(engine.resumeAfterUserTakeover())
        release.continuation.finish()

        #expect(await running.value == .finished(.completed, message: "Control completed"))
        #expect(turns == 2)
        #expect(desktop.executed.map(\.step.action) == [
            .scroll(lines: 6, expectedFingerprint: desktop.snapshot.fingerprint)
        ])
        #expect(await engine.sessionState().actionCount == 1)
    }

    @Test func deniedReviewAfterResumeDiscardsNewBufferedTail() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine { _ in Self.lines(Self.click, Self.scrollDown, Self.done) }
        guard case .review = await engine.run() else {
            Issue.record("Initial click was not reviewed.")
            return
        }
        #expect(engine.pauseForUserTakeover())
        #expect(engine.resumeAfterUserTakeover())
        guard case let .review(fresh) = await engine.run() else {
            Issue.record("Resume did not request new review.")
            return
        }
        let outcome = await engine.cancel(message: "Denied")
        #expect(outcome == .finished(.cancelled, message: "Denied"))
        #expect(await engine.run(approving: fresh.id) == outcome)
        #expect(desktop.executed.isEmpty)
    }

    @Test func resumedApprovalIsBoundToLatestGrounding() async throws {
        let desktop = Desktop()
        let engine = try desktop.engine { _ in Self.lines(Self.click, Self.scrollDown, Self.done) }
        guard case .review = await engine.run() else {
            Issue.record("Initial click was not reviewed.")
            return
        }
        #expect(engine.pauseForUserTakeover())
        #expect(engine.resumeAfterUserTakeover())
        guard case let .review(fresh) = await engine.run() else {
            Issue.record("Resume did not request new review.")
            return
        }
        desktop.elementID = "fixture-2"
        #expect(await engine.run(approving: fresh.id) == .finished(.failed, message: "Target changed. Sayso did not act."))
        #expect(desktop.executed.isEmpty)
    }

    @Test func safetyDenialStillWinsOverStreamDispatch() async throws {
        let desktop = Desktop()
        desktop.bundleIdentifier = "com.apple.Terminal"
        let engine = try desktop.engine { _ in
            Self.lines(#"{"command":"type fixture","confidence":0.95}"#, Self.scrollDown, Self.done)
        }
        #expect(await engine.run() == .finished(.failed, message: "Control safety policy denied this action"))
        #expect(desktop.executed.isEmpty)
    }

    private static let done = #"{"done":true}"#
    private static let click = #"{"command":"click Continue","confidence":0.95}"#
    private static let scrollDown = #"{"command":"scroll down","confidence":0.95}"#
    private static let scrollUp = #"{"command":"scroll up","confidence":0.95}"#

    private static func lines(_ values: String...) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for value in values { continuation.yield(value) }
            continuation.finish()
        }
    }

    private static func bound(
        _ start: AsyncStream<Bool>.Continuation,
        producer: AsyncThrowingStream<String, Error>.Continuation
    ) -> Task<Void, Error> {
        Task {
            try await Task.sleep(for: ControlStreamTestTiming.deadlockBackstop)
            start.yield(false)
            producer.finish()
        }
    }

    @MainActor
    private final class Desktop {
        var elementID = "fixture-1"
        var bundleIdentifier = "ai.sayso.fixture"
        var executed: [(step: ControlPlanStep, approved: Bool)] = []
        var beforeDispatch: () async -> Void = {}

        var snapshot: DesktopSnapshot {
            .init(
                processIdentifier: 157, applicationName: "Stream Fixture", windowTitle: "Demo",
                focusedRole: "AXTextField", focusedValue: "", isProtected: false,
                elements: [.init(id: elementID, role: "AXButton", title: "Continue")]
            )
        }

        func engine(
            streamPlan: @escaping ControlRunEngine.StreamPlanner
        ) throws -> ControlRunEngine {
            try ControlRunEngine(
                cycle: .init(goal: "Use the fixture"), mode: .drive,
                plan: { _ in
                    Issue.record("External run fell back to typed Jev.")
                    return (.blocked, [])
                },
                streamPlan: streamPlan,
                capture: { (self.snapshot, self.bundleIdentifier) },
                execute: { step, approved, checkDispatch in
                    await self.beforeDispatch()
                    try checkDispatch()
                    self.executed.append((step, approved))
                    return .init(step: step, effect: .observed, result: "Fixture action")
                }
            )
        }
    }
}
