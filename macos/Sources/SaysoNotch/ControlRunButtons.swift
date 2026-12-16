import SwiftUI

struct ControlRunButtons: View {
    let isPaused: Bool
    let run: () -> Void
    let cancel: () -> Void

    var body: some View {
        Button(action: run) {
            Label(isPaused ? "Resume" : "Run", systemImage: isPaused ? "play" : "arrow.up.right")
        }
        .buttonStyle(.borderedProminent)
        .tint(SaysoPalette.cobalt)

        Button("Cancel", role: .cancel, action: cancel)
            .buttonStyle(.bordered)
    }
}
