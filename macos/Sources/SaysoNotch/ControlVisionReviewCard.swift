import SaysoCore
import SwiftUI

struct ControlVisionReviewCard: View {
    let review: ControlVisionClickReview
    let approve: () -> Void
    let discard: () -> Void

    var body: some View {
        SaysoSectionHeader(text: "Review Visual Click")
        SaysoCard {
            VStack(alignment: .leading, spacing: 12) {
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
