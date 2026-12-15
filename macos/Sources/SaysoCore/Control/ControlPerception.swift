import CoreGraphics
import Foundation

public struct ControlWindowBinding: Equatable, Sendable {
    public let processIdentifier: pid_t
    public let processStart: Date
    public let windowID: CGWindowID
    public let bundleIdentifier: String
}

public struct ControlPerceptionFrame: Equatable, Sendable {
    public let id: UUID
    public let binding: ControlWindowBinding
    public let capturedAt: Date
    public let windowBounds: CGRect
    public let pixelWidth: Int
    public let pixelHeight: Int

    /// Maps top-left frame pixels to global Quartz points. Coordinates still require action review.
    public func quartzPoint(for pixel: CGPoint) -> CGPoint? {
        guard pixel.x >= 0, pixel.y >= 0,
              pixel.x < CGFloat(pixelWidth), pixel.y < CGFloat(pixelHeight) else { return nil }
        return CGPoint(
            x: windowBounds.minX + pixel.x * windowBounds.width / CGFloat(pixelWidth),
            y: windowBounds.minY + pixel.y * windowBounds.height / CGFloat(pixelHeight)
        )
    }
}

public enum ControlPerceptionError: Error, Equatable {
    case screenPermissionRequired
    case unavailable
    case protectedContent
    case privateApplication
    case consentRequired
    case staleWindow
    case busy
}

@MainActor
public final class ControlPerception {
    struct Window: Equatable {
        let binding: ControlWindowBinding
        let bounds: CGRect
        let displayID: CGDirectDisplayID
        let scale: CGFloat
    }

    private struct Sample {
        let window: Window
        let luma: [UInt8]
        let instant: ContinuousClock.Instant
    }

    private struct Preview {
        let frame: ControlPerceptionFrame
        let window: Window
        let image: CGImage
        let instant: ContinuousClock.Instant
    }

    private let inspect: @MainActor (ControlWindowBinding) throws -> Window
    private let screenshot: @MainActor (Window, @MainActor () throws -> Void) async throws -> CGImage
    private let now: @MainActor () -> ContinuousClock.Instant
    private let isPrivate: @MainActor (String) -> Bool
    private var consent: ControlWindowBinding?
    private var revision = UUID()
    private var capturing = false
    private var sample: Sample?
    private var preview: Preview?
    private var exportConsent: (frame: UUID, destination: String)?

    public convenience init(isPrivate: @escaping @MainActor (String) -> Bool) {
        self.init(
            inspect: ControlWindowCapture.inspect,
            screenshot: ControlWindowCapture.screenshot,
            isPrivate: isPrivate
        )
    }

    init(
        inspect: @escaping @MainActor (ControlWindowBinding) throws -> Window,
        screenshot: @escaping @MainActor (Window, @MainActor () throws -> Void) async throws -> CGImage,
        isPrivate: @escaping @MainActor (String) -> Bool,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        self.inspect = inspect
        self.screenshot = screenshot
        self.isPrivate = isPrivate
        self.now = now
    }

    /// Call only after the user explicitly chooses local preview for this binding.
    public func grantPreview(for binding: ControlWindowBinding) throws {
        revoke()
        guard !isPrivate(binding.bundleIdentifier) else { throw ControlPerceptionError.privateApplication }
        consent = binding
    }

    public func revoke() {
        consent = nil
        revision = UUID()
        sample = nil
        preview = nil
        exportConsent = nil
    }

    public func capture(binding: ControlWindowBinding) async throws -> ControlPerceptionFrame? {
        guard !capturing else { throw ControlPerceptionError.busy }
        capturing = true
        defer { capturing = false }
        preview = nil
        exportConsent = nil
        let revision = revision
        do {
            try checkAccess(binding, revision: revision)
            let window = try inspect(binding)
            guard window.binding == binding else { throw ControlPerceptionError.staleWindow }
            let captureBegan = now()
            let image = try await screenshot(window) {
                try self.validate(window, revision: revision)
            }
            let capturedAt = Date()
            try validate(window, revision: revision)
            guard now() - captureBegan < .seconds(5),
                  let luma = Self.lumaThumbnail(image) else { throw ControlPerceptionError.unavailable }

            if let sample, sample.window == window, captureBegan - sample.instant < .seconds(2) {
                let difference = zip(luma, sample.luma).reduce(0) { total, pair in
                    total + abs(Int(pair.0) - Int(pair.1))
                }
                guard Double(difference) / Double(luma.count) >= 1.5 else { return nil }
            }
            sample = Sample(window: window, luma: luma, instant: captureBegan)
            let frame = ControlPerceptionFrame(
                id: UUID(), binding: binding, capturedAt: capturedAt, windowBounds: window.bounds,
                pixelWidth: image.width, pixelHeight: image.height
            )
            preview = Preview(frame: frame, window: window, image: image, instant: captureBegan)
            return frame
        } catch {
            if revision == self.revision { revoke() }
            throw error
        }
    }

    /// For on-device display only. A local preview grant never authorizes planner transport.
    public func localPreview(of frame: ControlPerceptionFrame) throws -> CGImage {
        try validatedPreview(of: frame).image
    }

    /// Call only from a distinct user confirmation for this exact frame and destination.
    public func authorizeExport(of frame: ControlPerceptionFrame, to destination: String) throws {
        exportConsent = nil
        guard !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ControlPerceptionError.consentRequired
        }
        _ = try validatedPreview(of: frame)
        exportConsent = (frame.id, destination)
    }

    /// The consumer must hand off immediately. Queued work needs a new grant and revalidation.
    public func withAuthorizedExport(
        of frame: ControlPerceptionFrame, to destination: String, _ consume: (CGImage) throws -> Void
    ) throws {
        let authorized = exportConsent?.frame == frame.id && exportConsent?.destination == destination
        exportConsent = nil
        guard authorized else { throw ControlPerceptionError.consentRequired }
        try consume(validatedPreview(of: frame).image)
    }

    private func validatedPreview(of frame: ControlPerceptionFrame) throws -> Preview {
        guard let preview, preview.frame == frame, now() - preview.instant < .seconds(5) else {
            throw ControlPerceptionError.staleWindow
        }
        try validate(preview.window, revision: revision)
        return preview
    }

    private func validate(_ window: Window, revision: UUID) throws {
        try checkAccess(window.binding, revision: revision)
        guard try inspect(window.binding) == window else { throw ControlPerceptionError.staleWindow }
    }

    private func checkAccess(_ binding: ControlWindowBinding, revision: UUID) throws {
        try Task.checkCancellation()
        guard !isPrivate(binding.bundleIdentifier) else { throw ControlPerceptionError.privateApplication }
        guard revision == self.revision, consent == binding else { throw ControlPerceptionError.consentRequired }
    }

    // Inspired by Freefall 0.2.0's MIT-licensed thumbnail luma gate and heartbeat.
    // https://github.com/walidboulanouar/freefall/blob/a6bd2ef7f8ec3f9546e16b10a73d0e1864678286/src/freefall/capture/gate.py
    private static func lumaThumbnail(_ image: CGImage) -> [UInt8]? {
        guard let context = CGContext(
            data: nil, width: 96, height: 60, bitsPerComponent: 8, bytesPerRow: 96,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let data = context.data else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 60))
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 96 * 60))
    }
}
