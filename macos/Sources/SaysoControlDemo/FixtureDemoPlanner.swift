import SaysoCore

// Fixture demo inspired by Freefall, MIT license: https://github.com/walidboulanouar/freefall
public enum FixtureDemoPlanner {
    public static func plan(snapshot: DesktopSnapshot) throws -> JevCyclePlan {
        guard snapshot.windowTitle == "Control Fixture", !snapshot.isProtected else { return .blocked }
        if snapshot.observations.contains("Result: completed") { return .done }
        guard snapshot.observations.contains("Result: ready") else { return .blocked }
        let step = try ControlPlanner.plan(command: "click Complete fixture task", snapshot: snapshot)
        let reviewed = ControlPlanStep(action: step.action, confidence: step.confidence,
                                       reason: step.reason, planningSource: step.planningSource,
                                       candidateTitle: step.candidateTitle, requiresConfirmation: true)
        return .execute(reviewed, finishes: false)
    }
}
