import Foundation

/// Pulls one model line for each engine planning request. The engine owns review and dispatch.
/// Streaming approach inspired by Freefall 0.2.0 (MIT), https://github.com/walidboulanouar/freefall.
@MainActor
final class ControlPlanStream {
    enum EndOfTurn: Error {
        case needsObservation
        case targetChanged
    }

    private var iterator: AsyncThrowingStream<String, Error>.Iterator?
    private var pendingRead: Task<String?, Error>?
    private var producedCommand = false

    private let mode: ControlExecutionMode

    init(lines: AsyncThrowingStream<String, Error>, mode: ControlExecutionMode = .drive) {
        self.mode = mode
        iterator = lines.makeAsyncIterator()
    }

    func stop() {
        iterator = nil
        pendingRead?.cancel()
    }

    func next(
        snapshot: DesktopSnapshot,
        installedApplications: [InstalledDesktopApplication],
        capture: () throws -> DesktopSnapshot
    ) async throws -> JevCyclePlan {
        guard pendingRead == nil, let currentIterator = iterator else { throw CancellationError() }
        do {
            try Task.checkCancellation()
            guard !snapshot.isProtected else { throw SaysoError.protectedTarget }
            let read = Task { [self] in
                // This task exclusively owns the iterator until the read finishes or is cancelled.
                nonisolated(unsafe) var current = currentIterator
                let line = try await current.next()
                try Task.checkCancellation()
                iterator = current
                return line
            }
            pendingRead = read
            defer { pendingRead = nil }
            let rawLine = try await withTaskCancellationHandler {
                try await read.value
            } onCancel: {
                read.cancel()
            }
            try Task.checkCancellation()
            guard iterator != nil else { throw CancellationError() }
            guard let rawLine else {
                if producedCommand { throw EndOfTurn.needsObservation }
                throw SaysoError.invalidAction("The Control planner returned an empty stream.")
            }
            let line = try ControlPlanLine(parsing: rawLine)
            let current = try capture()
            try Task.checkCancellation()
            guard !current.isProtected else { throw SaysoError.protectedTarget }
            guard current.fingerprint == snapshot.fingerprint else { throw SaysoError.staleTarget }
            switch line {
            case .done:
                stop()
                return .done
            case .blocked:
                stop()
                return .blocked
            case let .command(command, confidence):
                let step = try ground(command, confidence: confidence, in: current, installedApplications)
                producedCommand = true
                return .execute(step, finishes: false)
            }
        } catch {
            stop()
            throw error
        }
    }

    private func ground(
        _ command: String, confidence: Double, in snapshot: DesktopSnapshot,
        _ installedApplications: [InstalledDesktopApplication]
    ) throws -> ControlPlanStep {
        let unsafe = SaysoError.invalidAction("The Control planner proposed an unsupported action.")
        let normalized = command.trimmingCharacters(in: .whitespaces).lowercased()
        guard !command.contains("://"), !normalized.hasPrefix("open folder "), confidence >= ControlPolicy.minimumConfidence else {
            throw unsafe
        }

        let step = try ControlPlanner.plan(command: command, snapshot: snapshot, installedApplications: installedApplications)
        guard mode.allowsPlanning(for: step.action) else { throw unsafe }
        let requiresConfirmation: Bool
        switch step.action {
        case .open, .openFolder, .activate, .quit, .typeInto:
            throw unsafe
        case .press, .clickAt, .drag, .type:
            requiresConfirmation = true
        case .activateApplication, .scroll, .focus, .select, .key:
            requiresConfirmation = step.requiresConfirmation
        }

        return ControlPlanStep(
            action: step.action, confidence: min(confidence, step.confidence), reason: step.reason,
            planningSource: .model, candidateTitle: step.candidateTitle, requiresConfirmation: requiresConfirmation
        )
    }
}
