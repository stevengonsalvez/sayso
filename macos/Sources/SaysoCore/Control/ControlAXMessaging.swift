import ApplicationServices
import Foundation

enum ControlAXMessaging {
    private static let timeout: Float = 0.75
    private static let globalLock = NSLock()

    static func applyTimeout(to element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, timeout) == .success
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
