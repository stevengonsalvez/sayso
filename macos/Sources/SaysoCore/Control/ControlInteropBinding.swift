import Foundation

/// Converts approved interop requests into the app's regular Control run inputs.
@MainActor
public enum ControlInteropBinding {
    public static func validateAdmission(approved: String, current: String?) throws {
        guard approved == current else { throw SaysoError.staleTarget }
    }

    public static func admit(approved: String, current: String?, start: () -> Bool) throws {
        try validateAdmission(approved: approved, current: current)
        guard start() else { throw SaysoError.unavailable("Control unavailable") }
    }

    public static func make(
        isAllowed: @escaping () -> Bool,
        authorizationContext: @escaping () -> String?,
        requestAuthorization: @escaping ControlInteropAdapter.RequestAuthorization,
        capture: @escaping ControlInteropAdapter.Capture,
        startAction: @escaping (ControlPlanStep, String, String) throws -> Void,
        startTask: @escaping (JevControlRunState, String) throws -> Void
    ) -> ControlInteropAdapter {
        ControlInteropAdapter(
            isAllowed: isAllowed, authorizationContext: authorizationContext,
            requestAuthorization: requestAuthorization, capture: capture,
            act: { element, action, snapshot, context in
                let desktopAction: DesktopAction = action == .press
                    ? .press(elementID: element.id, expectedFingerprint: snapshot.fingerprint)
                    : .focus(elementID: element.id, expectedFingerprint: snapshot.fingerprint)
                let step = ControlPlanStep(action: desktopAction, confidence: 1,
                    reason: "Local request: \(action.rawValue) \(element.title)",
                    candidateTitle: element.title, requiresConfirmation: true)
                try startAction(step, snapshot.fingerprint, context)
            },
            runTask: { goal, context in
                let cycle = try JevControlRunState(goal: goal)
                _ = try ControlRunEngine.validatedCalculatorTask(for: cycle)
                try startTask(cycle, context)
            }
        )
    }
}
