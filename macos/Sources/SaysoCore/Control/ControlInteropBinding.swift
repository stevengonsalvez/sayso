import Foundation

/// Converts approved interop requests into the app's regular Control run inputs.
@MainActor
public enum ControlInteropBinding {
    public static func make(
        isAllowed: @escaping () -> Bool,
        authorizationContext: @escaping () -> String?,
        requestAuthorization: @escaping ControlInteropAdapter.RequestAuthorization,
        capture: @escaping ControlInteropAdapter.Capture,
        startAction: @escaping (ControlPlanStep, String) throws -> Void,
        startTask: @escaping (JevControlRunState) throws -> Void
    ) -> ControlInteropAdapter {
        ControlInteropAdapter(
            isAllowed: isAllowed, authorizationContext: authorizationContext,
            requestAuthorization: requestAuthorization, capture: capture,
            act: { element, action, snapshot in
                let desktopAction: DesktopAction = action == .press
                    ? .press(elementID: element.id, expectedFingerprint: snapshot.fingerprint)
                    : .focus(elementID: element.id, expectedFingerprint: snapshot.fingerprint)
                let step = ControlPlanStep(action: desktopAction, confidence: 1,
                    reason: "Local request: \(action.rawValue) \(element.title)",
                    candidateTitle: element.title, requiresConfirmation: true)
                try startAction(step, snapshot.fingerprint)
            },
            runTask: { goal in
                let cycle = try JevControlRunState(goal: goal)
                _ = try ControlRunEngine.validatedCalculatorTask(for: cycle)
                try startTask(cycle)
            }
        )
    }
}
