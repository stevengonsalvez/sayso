import SaysoCore
import SwiftUI

struct ControlVisionEntry: View {
    @ObservedObject var model: SaysoAppModel
    @StateObject private var workflow = ControlVisionWorkflow()
    @State private var label = ""
    @State private var error: String?

    var body: some View {
        if model.settings.desktopControlEnabled, model.settings.controlExecutionMode == .drive,
           let selection = try? ControlPlannerModel(setting: model.settings.controlPlannerModel),
           selection.vendor != .jev, selection.vendor != .chatgpt {
            SaysoSectionHeader(text: "Visual Click Fallback")
            SaysoCard {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Control label", text: $label)
                    Button("Preview for a visual click") { begin(selection: selection) }
                        .disabled(workflow.busy || label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let status = error ?? workflow.status {
                        Text(status).font(.caption).foregroundStyle(SaysoPalette.muted)
                    }
                }
            }
            .onChange(of: model.settings.controlPlannerModel) { _, _ in workflow.cancel() }
            .onChange(of: model.settings.controlPlannerCloudConsentProvider) { _, _ in workflow.cancel() }
            .onChange(of: model.settings.controlPrivateApplications) { _, _ in workflow.cancel() }
            .onDisappear { workflow.cancel() }
        }
    }

    private func begin(selection: ControlPlannerModel) {
        do {
            let target = try model.controlTarget()
            let planner = try model.makeVisualPlanner(selection: selection)
            let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
            workflow.cancel()
            let session = try model.beginVisualControl(
                selection: selection,
                awaitsUserDecision: { [weak workflow] in workflow?.awaitsUserDecision == true },
                onCancel: { [weak workflow] in workflow?.cancel() }
            )
            error = nil
            workflow.begin(application: target, label: label, planner: planner, audit: model.controlAudit,
                           isPrivate: { [weak model] bundle in
                               model?.settings.controlPrivateApplications.contains(bundle) ?? true
                           }, validateAccess: { [weak model] in
                               guard let model else { throw CancellationError() }
                               try model.validateVisualControl(session, selection: selection)
                           }, releaseAccess: { [weak model] in
                               model?.endVisualControl(session)
                           })
        } catch {
            self.error = error.localizedDescription
        }
    }
}
