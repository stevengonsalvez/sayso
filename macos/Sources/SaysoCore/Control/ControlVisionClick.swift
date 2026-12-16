import CoreGraphics
import Foundation

public enum ControlVisionError: LocalizedError, Equatable {
    case invalidProposal
    case unavailable
    case staleReview
    case reviewRequired
    case accessibilityTargetAvailable
    case accessibilityTargetUnresolved
    case unverifiedPoint

    public var errorDescription: String? {
        switch self {
        case .invalidProposal: "The planner did not return one valid point."
        case .unavailable: "Visual click is unavailable."
        case .staleReview: "The window changed or the visual review expired. Preview it again."
        case .reviewRequired: "Review the exact visual click before approving it."
        case .accessibilityTargetAvailable: "Control can reach this target through Accessibility. Use the regular click command."
        case .accessibilityTargetUnresolved: "Accessibility found an ambiguous or unsupported target."
        case .unverifiedPoint: "The proposed point did not match a safe, noninteractive Accessibility label."
        }
    }
}

public struct ControlVisionClickReview {
    public let id: UUID
    public let image: CGImage
    public let normalizedPoint: CGPoint
    public let targetLabel: String
}

/// One frame-relative pixel, never a screen coordinate supplied by a planner.
struct ControlVisionPoint: Equatable {
    let x: Int
    let y: Int

    static func parse(_ reply: String, width: Int, height: Int) throws -> Self? {
        guard reply.utf8.prefix(65).count <= 64 else { throw ControlVisionError.invalidProposal }
        let line = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if line == "blocked" { return nil }
        guard line.range(of: #"\Aclick [0-9]{1,4} [0-9]{1,4}\z"#, options: .regularExpression) != nil,
              (1...1024).contains(width), (1...1024).contains(height) else {
            throw ControlVisionError.invalidProposal
        }
        let fields = line.split(separator: " ")
        guard let x = Int(fields[1]), let y = Int(fields[2]), x < width, y < height else {
            throw ControlVisionError.invalidProposal
        }
        return .init(x: x, y: y)
    }

    var pixelCentre: CGPoint { CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5) }
}

struct ControlVisionRaster: Equatable {
    let width: Int
    let height: Int
    private let rgba: Data

    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        guard (1...1024).contains(width), (1...1024).contains(height),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ), let pixels = context.data else { throw ControlVisionError.unavailable }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        rgba = Data(bytes: pixels, count: width * height * 4)
    }
}
