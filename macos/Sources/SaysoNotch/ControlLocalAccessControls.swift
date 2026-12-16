import SwiftUI

struct ControlLocalAccessControls: View {
    @Binding var enabled: Bool
    let desktopEnabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Allow local app Control requests", isOn: $enabled)
                .disabled(!desktopEnabled)
                .accessibilityIdentifier("settings-local-control-access-toggle")
            Text("Local requests need your approval before sharing controls or running actions.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
