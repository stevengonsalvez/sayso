import ApplicationServices
import Foundation

enum ControlAXMessaging {
    private static let timeout: Float = 0.75
    private static let globalLock = NSLock()

    static func applyTimeout(to element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, timeout) == .success
    }

    enum WriteError: LocalizedError, Equatable {
        case timeoutSetupFailed
        case unconfirmed

        var errorDescription: String? {
            switch self {
            case .timeoutSetupFailed: "Could not configure the Accessibility timeout. No action was sent."
            case .unconfirmed: "Accessibility action unconfirmed. It may already have taken effect. Check the target."
            }
        }
    }

    static func write(
        settingTimeout: @autoclosure () -> Bool,
        rejection: String,
        verify: () -> Bool = { true },
        _ operation: () -> AXError
    ) throws {
        guard settingTimeout() else { throw WriteError.timeoutSetupFailed }
        switch operation() {
        case .success:
            guard verify() else { throw WriteError.unconfirmed }
        case .cannotComplete:
            // An AX callback may have acted before the target stopped responding.
            throw WriteError.unconfirmed
        default:
            throw SaysoError.invalidAction(rejection)
        }
    }

    /// System-wide hit testing and shared text delivery use AX objects created inside the call.
    /// The system-wide AX timeout applies to the process, so keep the override synchronous and brief.
    static func withTimeout<Result>(using systemWide: AXUIElement, _ operation: () throws -> Result) throws -> Result {
        try globalLock.withLock {
            guard applyTimeout(to: systemWide) else {
                throw SaysoError.unavailable("Accessibility messaging timeout")
            }
            defer { _ = AXUIElementSetMessagingTimeout(systemWide, 0) }
            return try operation()
        }
    }
}
