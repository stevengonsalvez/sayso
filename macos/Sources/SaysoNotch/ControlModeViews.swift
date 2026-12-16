import AppKit
import SaysoCore
import SwiftUI

struct ControlExecutionModePicker: View {
    @Binding var mode: ControlExecutionMode

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Control mode", selection: $mode) {
                ForEach(ControlExecutionMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("control-execution-mode")
            Text(description)
                .font(.caption)
                .foregroundStyle(SaysoPalette.muted)
        }
    }

    private var description: String {
        switch mode {
        case .dryRun: "Preview the next planned action."
        case .background: "Select accessible items while leaving pointer and focus alone."
        case .drive: "Perform actions and ask for review when required."
        case .guide: "See the next step and perform it yourself."
        }
    }
}

struct ControlGuideHint: View {
    let action: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Guide", systemImage: "lightbulb")
                .font(.headline)
                .foregroundStyle(SaysoPalette.amber)
            Text(action)
                .font(.body)
                .foregroundStyle(.white)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 300, alignment: .leading)
        .padding(14)
        .background(SaysoPalette.brandNavySurface, in: RoundedRectangle(cornerRadius: 12))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}
