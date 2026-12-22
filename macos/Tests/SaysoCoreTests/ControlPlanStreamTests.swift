import Foundation
import Testing
@testable import SaysoCore

enum ControlStreamTestTiming {
    // Event handshakes prove ordering. Parallel renderer tests can delay the main actor,
    // so this deadline only releases a deadlocked stream.
    static let deadlockBackstop: Duration = .seconds(90)
}

@MainActor
struct ControlPlanStreamTests {
    @Test func decodesOnlyCompleteStrictLines() throws {
        #expect(try ControlPlanLine(parsing: #"{"confidence":9.5e-1,"command":"scroll down"}"#)
            == .command("scroll down", confidence: 0.95))
        #expect(try ControlPlanLine(parsing: #"{"done":true}"#) == .done)
        #expect(try ControlPlanLine(parsing: #"{"blocked":true}"#) == .blocked)
        #expect(try ControlPlanLine(parsing: #"{"command":"type a \"quote\", then text","confidence":1}"#)
            == .command("type a \"quote\", then text", confidence: 1))

        let invalid = [
            "", "scroll down", #"{"done":false}"#, #"{"done":1}"#, #"{"done":true,"blocked":true}"#,
            #"{"blocked":true,}"#, #"{"done":false,"done":true}"#, #"{"done":true}{"done":true}"#,
            #"{"command":"scroll down","command":"scroll up","confidence":0.95}"#,
            #"{"command":"scroll down","confidence":0.95,"approved":true}"#,
            #"{"command":"scroll down","confidence":0.95,"source":"jev"}"#,
            #"{"command":"scroll down","confidence":0.95,"fingerprint":"anything"}"#,
            #"{"url":"https://example.invalid","confidence":0.9}"#,
            #"{"action":{"type":"clickAt"},"confidence":0.9}"#,
            #"{"command":"scroll down","confidence":true}"#, #"{"command":"scroll down","confidence":"0.9"}"#,
            #"{"command":"scroll down","confidence":-0.01}"#, #"{"command":"scroll down","confidence":1.01}"#,
            #"{"command":"scroll down","confidence":1e1000}"#, #"{"command":"   ","confidence":0.95}"#,
            #"{"command":"type one\ntwo","confidence":0.95}"#,
            #"{"command":"type one\u0000two","confidence":0.95}"#, "{\"done\":true}\r\n",
        ]
        for line in invalid {
            #expect(throws: ControlModelPlannerError.invalidLine, "Accepted invalid line: \(line.debugDescription)") {
                try ControlPlanLine(parsing: line)
            }
        }
    }

    @Test func firstCommandIsAvailableWhileProducerIsOpen() async throws {
        let (lines, producer) = AsyncThrowingStream<String, Error>.makeStream()
        let stream = ControlPlanStream(lines: lines)
        let snapshot = snapshot(id: "fixture-1")
        producer.yield(#"{"command":"scroll down","confidence":0.95}"#)

        // Release an incorrectly waiting reader, so a regression fails instead of hanging the suite.
        let watchdog = Task {
            try await Task.sleep(for: ControlStreamTestTiming.deadlockBackstop)
            producer.finish()
        }
        defer {
            watchdog.cancel()
            producer.finish()
        }
        let result = try await stream.next(snapshot: snapshot, installedApplications: []) { snapshot }
        guard case let .execute(step, finishes) = result else {
            Issue.record("First command did not arrive while the producer was still open.")
            return
        }
        #expect(step.action == .scroll(lines: -6, expectedFingerprint: snapshot.fingerprint))
        #expect(!finishes)
        guard case .enqueued = producer.yield(#"{"done":true}"#) else {
            Issue.record("Producer closed before the first command was returned.")
            return
        }
        #expect(try await stream.next(snapshot: snapshot, installedApplications: []) { snapshot } == .done)
    }

    @Test func eachCommandUsesFreshGroundingAndRetainsClickReview() async throws {
        let (lines, producer) = AsyncThrowingStream<String, Error>.makeStream()
        let stream = ControlPlanStream(lines: lines)
        defer { producer.finish() }
        for id in ["fixture-1", "fixture-2"] {
            let snapshot = snapshot(id: id)
            producer.yield(#"{"command":"click Continue","confidence":0.95}"#)
            let result = try await stream.next(snapshot: snapshot, installedApplications: []) { snapshot }
            guard case let .execute(step, _) = result else {
                Issue.record("Expected freshly grounded click.")
                return
            }
            #expect(step.action == .press(elementID: id, expectedFingerprint: snapshot.fingerprint))
            #expect(ControlPolicy.requiresConfirmation(step))
            #expect(!ControlTryNowPolicy.canApprove(step))
        }
    }

    @Test func modelCalculatorActivationRemainsReviewedForTryNow() async throws {
        let (stream, producer) = makeStream()
        let snapshot = snapshot(id: "fixture-1")
        let calculator = InstalledDesktopApplication(
            name: "Calculator", bundleIdentifier: ControlTryNowPolicy.calculatorBundleIdentifier,
            applicationURL: URL(fileURLWithPath: "/Fixture/Calculator.app")
        )
        producer.yield(#"{"command":"open Calculator","confidence":0.95}"#)
        defer { producer.finish() }
        guard case let .execute(step, _) = try await stream.next(
            snapshot: snapshot, installedApplications: [calculator], capture: { snapshot }
        ) else {
            Issue.record("Expected a locally grounded activation.")
            return
        }
        #expect(step.action == .activateApplication(
            bundleIdentifier: calculator.bundleIdentifier, applicationURL: calculator.applicationURL
        ))
        #expect(step.planningSource == .model)
        #expect(ControlPolicy.requiresConfirmation(step))
        #expect(ControlTryNowPolicy.canApprove(step))
    }

    @Test func invalidOrStaleCommandDiscardsBufferedTail() async {
        let original = snapshot(id: "fixture-1")
        let cases = [
            (#"{"command":"scroll down","confidence":0.9,"approved":true}"#, original),
            (#"{"command":"scroll down","confidence":0.9}"#, snapshot(id: "fixture-2")),
            (#"{"command":"open https://example.invalid","confidence":0.9}"#, original),
            (#"{"command":"click Missing","confidence":0.9}"#, original),
            (#"{"command":"scroll down","confidence":0.59}"#, original),
        ]
        for (line, current) in cases {
            let (lines, producer) = AsyncThrowingStream<String, Error>.makeStream()
            let stream = ControlPlanStream(lines: lines)
            producer.yield(line)
            producer.yield(#"{"command":"scroll down","confidence":0.95}"#)
            producer.finish()
            do {
                _ = try await stream.next(snapshot: original, installedApplications: []) { current }
                Issue.record("Unsafe, malformed or stale command unexpectedly produced a step.")
            } catch {
                #expect(error is SaysoError || (error as? ControlModelPlannerError) == .invalidLine)
            }
            await #expect(throws: CancellationError.self) {
                try await stream.next(snapshot: original, installedApplications: []) { original }
            }
        }
    }

    @Test func stoppingAtReviewDiscardsBufferedCommands() async throws {
        let (stream, producer) = makeStream()
        let snapshot = snapshot(id: "fixture-1")
        producer.yield(#"{"command":"click Continue","confidence":0.95}"#)
        producer.yield(#"{"command":"scroll down","confidence":0.95}"#)
        defer { producer.finish() }
        guard case let .execute(step, _) = try await stream.next(
            snapshot: snapshot, installedApplications: [], capture: { snapshot }
        ) else {
            Issue.record("Expected a step requiring review.")
            return
        }
        #expect(ControlPolicy.requiresConfirmation(step))
        stream.stop()
        guard case .terminated = producer.yield(#"{"done":true}"#) else {
            Issue.record("Stopping while review was pending left the producer open.")
            return
        }
        await #expect(throws: CancellationError.self) {
            try await stream.next(snapshot: snapshot, installedApplications: []) { snapshot }
        }
    }

    private func makeStream() -> (ControlPlanStream, AsyncThrowingStream<String, Error>.Continuation) {
        let (lines, producer) = AsyncThrowingStream<String, Error>.makeStream()
        return (ControlPlanStream(lines: lines), producer)
    }

    @Test func taskCancellationRejectsAlreadyBufferedCommand() async {
        let (lines, producer) = AsyncThrowingStream<String, Error>.makeStream()
        let stream = ControlPlanStream(lines: lines)
        let snapshot = snapshot(id: "fixture-1")
        producer.yield(#"{"command":"scroll down","confidence":0.95}"#)
        defer { producer.finish() }
        let task = Task {
            try await stream.next(snapshot: snapshot, installedApplications: []) {
                Issue.record("Cancelled task attempted to ground a buffered command.")
                return snapshot
            }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func emptyStreamFailsClosed() async {
        let (lines, producer) = AsyncThrowingStream<String, Error>.makeStream()
        let snapshot = snapshot(id: "fixture-1")
        let stream = ControlPlanStream(lines: lines)
        producer.finish()
        await #expect(throws: SaysoError.self) {
            try await stream.next(snapshot: snapshot, installedApplications: []) { snapshot }
        }
    }

    private func snapshot(id: String) -> DesktopSnapshot {
        .init(
            processIdentifier: 157, applicationName: "Stream Fixture", windowTitle: "Demo",
            focusedRole: "AXWindow", focusedValue: "", isProtected: false,
            elements: [.init(id: id, role: "AXButton", title: "Continue")]
        )
    }
}
