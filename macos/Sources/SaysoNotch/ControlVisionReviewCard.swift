import CoreGraphics
import SaysoCore
import SwiftUI

struct ControlVisionPanelContent<Content: View>: View {
    static var width: CGFloat { 540 }
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(16)
            .frame(width: Self.width)
            .background(SaysoPalette.brandNavyDark)
            .environment(\.colorScheme, .dark)
    }
}

struct ControlVisionExportCard: View {
    let image: CGImage
    let destination: String
    let send: () -> Void
    let discard: () -> Void

    var body: some View {
        SaysoSectionHeader(text: "Review Window Export")
        SaysoCard {
            VStack(alignment: .leading, spacing: 12) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 240)
                    .accessibilityLabel("Exact window preview to send")
                VStack(alignment: .leading, spacing: 4) {
                    Text("Send to").font(.caption)
                    Text(verbatim: destination)
                        .font(.caption)
                        .foregroundStyle(SaysoPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Discard", action: discard)
                    Spacer()
                    Button("Send this preview", action: send)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

struct ControlVisionReviewCard: View {
    let review: ControlVisionClickReview
    let approve: () -> Void
    let discard: () -> Void

    var body: some View {
        SaysoSectionHeader(text: "Review Visual Click")
        SaysoCard {
            VStack(alignment: .leading, spacing: 12) {
                Text(review.targetLabel).font(.headline)
                Image(decorative: review.image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay {
                        GeometryReader { geometry in
                            Circle()
                                .strokeBorder(.red, lineWidth: 3)
                                .background(Circle().strokeBorder(.white, lineWidth: 7))
                                .frame(width: 24, height: 24)
                                .position(
                                    x: geometry.size.width * review.normalizedPoint.x,
                                    y: geometry.size.height * review.normalizedPoint.y
                                )
                        }
                    }
                    .frame(maxHeight: 240)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Exact window preview with the proposed click marked")
                    .accessibilityValue("\(Int(review.normalizedPoint.x * 100)) percent from the left, \(Int(review.normalizedPoint.y * 100)) percent from the top")
                Text("Approving moves the pointer to the marked point and clicks once.")
                    .font(.caption)
                    .foregroundStyle(SaysoPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Discard", action: discard)
                    Spacer()
                    Button("Approve click", action: approve)
                        .buttonStyle(.borderedProminent)
                        .tint(SaysoPalette.crimson)
                }
            }
        }
    }
}
