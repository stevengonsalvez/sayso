import Foundation

enum ControlPlanLine: Equatable {
    case command(String, confidence: Double)
    case done
    case blocked

    private static let invalidLine = SaysoError.invalidAction("The Control planner returned an invalid command line.")
    // Validate the keys before decoding. JSON decoders can silently accept duplicate object members.
    private static let objectPattern: String = {
        let string = #""(?:[^"\\\x00-\x1F]|\\.)*""#
        let command = #""command"[ \t]*:[ \t]*"# + string
        let confidence = #""confidence"[ \t]*:[ \t]*-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?"#
        let terminal = #""(?:done|blocked)"[ \t]*:[ \t]*true"#
        let separator = #"[ \t]*,[ \t]*"#
        return #"\A[ \t]*\{[ \t]*(?:"# + command + separator + confidence + "|"
            + confidence + separator + command + "|" + terminal + #")[ \t]*\}[ \t]*\z"#
    }()

    init(parsing line: String) throws {
        struct Fields: Decodable {
            let command: String?
            let confidence: Double?
            let done: Bool?
        }

        guard line.utf8.count <= 4096, !line.contains(where: \.isNewline),
              line.range(of: Self.objectPattern, options: .regularExpression) != nil,
              let fields = try? JSONDecoder().decode(Fields.self, from: Data(line.utf8)) else {
            throw Self.invalidLine
        }
        if let command = fields.command, let confidence = fields.confidence {
            guard !command.trimmingCharacters(in: .whitespaces).isEmpty,
                  !command.contains(where: \.isNewline),
                  !command.utf8.contains(where: { $0 < 32 || $0 == 127 }),
                  (0 ... 1).contains(confidence) else {
                throw Self.invalidLine
            }
            self = .command(command, confidence: confidence)
        } else {
            self = fields.done == true ? .done : .blocked
        }
    }
}

/// Pulls one model line for each engine planning request. The engine owns review and dispatch.
/// Streaming approach inspired by Freefall 0.2.0 (MIT), https://github.com/walidboulanouar/freefall.
@MainActor
final class ControlPlanStream {
    private var iterator: AsyncThrowingStream<String, Error>.Iterator?
    private var pendingRead: Task<String?, Error>?

    init(lines: AsyncThrowingStream<String, Error>) {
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
                throw SaysoError.invalidAction("The Control planner ended without a completion or block line.")
            }
            switch try ControlPlanLine(parsing: rawLine) {
            case .done:
                stop()
                return .done
            case .blocked:
                stop()
                return .blocked
            case let .command(command, confidence):
                let current = try capture()
                guard !current.isProtected else { throw SaysoError.protectedTarget }
                guard current.fingerprint == snapshot.fingerprint else { throw SaysoError.staleTarget }
                return .execute(try ground(command, confidence: confidence, in: current, installedApplications), finishes: false)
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
        let requiresConfirmation: Bool
        switch step.action {
        case .open, .openFolder, .activate, .quit, .typeInto:
            throw unsafe
        case .press, .clickAt:
            requiresConfirmation = true
        case .type, .activateApplication, .scroll, .focus, .select, .key:
            requiresConfirmation = step.requiresConfirmation
        }

        return ControlPlanStep(
            action: step.action, confidence: min(confidence, step.confidence), reason: step.reason,
            planningSource: .model, candidateTitle: step.candidateTitle, requiresConfirmation: requiresConfirmation
        )
    }
}
