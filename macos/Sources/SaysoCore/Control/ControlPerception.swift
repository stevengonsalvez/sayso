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
    case secureInputActive
    case verificationLimit
    case verificationUnavailable
    case privateApplication
    case consentRequired
    case staleWindow
    case busy
}

@MainActor
public final class ControlPerception {
    struct Window: Equatable, Sendable {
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

    enum Verification: Equatable, Sendable {
        case identity
        case full
    }

    private struct VisualExport {
        let id: UUID
        let frame: ControlPerceptionFrame
        let window: Window
        let raster: ControlVisionRaster
        let revision: UUID
        var deadline: ContinuousClock.Instant
        let targetLabel: String
        let validateAccess: @MainActor () throws -> Void
    }

    private let inspect: @MainActor (ControlWindowBinding, Verification) async throws -> Window
    private let screenshot: @MainActor (
        Window, @MainActor () async throws -> Void, @MainActor () throws -> Void
    ) async throws -> CGImage
    private let now: @MainActor () -> ContinuousClock.Instant
    private let isPrivate: @MainActor (String) -> Bool
    private let visualTargetIsFrontmost: @MainActor (ControlWindowBinding) -> Bool
    private let audit: ControlAuditStore?
    private let requireVisualAXMiss: @MainActor (String, ControlWindowBinding) throws -> Void
    private let verifyVisualHit: @MainActor (Window, CGPoint, String) async throws -> String
    private var consent: ControlWindowBinding?
    private var revision = UUID()
    private var capturing = false
    private var sample: Sample?
    private var preview: Preview?
    private var exportConsent: (frame: UUID, destination: String)?
    private var visualExport: VisualExport?
    private var preparingVisualReview = false
    private var clickReview: (id: UUID, point: ControlVisionPoint, targetLabel: String)?

    public convenience init(isPrivate: @escaping @MainActor (String) -> Bool, audit: ControlAuditStore? = nil) {
        self.init(
            inspect: ControlWindowCapture.inspect,
            screenshot: ControlWindowCapture.screenshot,
            isPrivate: isPrivate,
            visualTargetIsFrontmost: ControlWindowCapture.isVisualTargetFrontmost,
            requireVisualAXMiss: { try AXDesktopController().requireUnresolvedVisualTarget($0, binding: $1) },
            verifyVisualHit: ControlWindowCapture.verifyVisualHit,
            audit: audit
        )
    }

    init(
        inspect: @escaping @MainActor (ControlWindowBinding, Verification) async throws -> Window,
        screenshot: @escaping @MainActor (
            Window, @MainActor () async throws -> Void, @MainActor () throws -> Void
        ) async throws -> CGImage,
        isPrivate: @escaping @MainActor (String) -> Bool,
        visualTargetIsFrontmost: @escaping @MainActor (ControlWindowBinding) -> Bool = { _ in true },
        requireVisualAXMiss: @escaping @MainActor (String, ControlWindowBinding) throws -> Void = { _, _ in },
        verifyVisualHit: @escaping @MainActor (Window, CGPoint, String) async throws -> String = { _, _, label in label },
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        audit: ControlAuditStore? = nil
    ) {
        self.inspect = inspect
        self.screenshot = screenshot
        self.isPrivate = isPrivate
        self.visualTargetIsFrontmost = visualTargetIsFrontmost
        self.requireVisualAXMiss = requireVisualAXMiss
        self.audit = audit
        self.verifyVisualHit = verifyVisualHit
        self.now = now
    }

    /// Call only after the user explicitly chooses local preview for this binding.
    public func grantPreview(for binding: ControlWindowBinding) throws {
        guard !isPrivate(binding.bundleIdentifier) else {
            revoke()
            throw ControlPerceptionError.privateApplication
        }
        if consent != binding { revoke() }
        discardFrame()
        revision = UUID()
        consent = binding
    }

    public func revoke() {
        consent = nil
        revision = UUID()
        sample = nil
        discardFrame()
    }

    /// Drop preview pixels and export consent while retaining the local luma baseline.
    public func discardFrame() {
        preview = nil
        exportConsent = nil
        visualExport = nil
        clickReview = nil
    }

    public func capture(binding: ControlWindowBinding) async throws -> ControlPerceptionFrame? {
        guard !capturing else { throw ControlPerceptionError.busy }
        capturing = true
        defer { capturing = false }
        discardFrame()
        let revision = revision
        do {
            try checkAccess(binding, revision: revision)
            let window = try await inspect(binding, .identity)
            try checkAccess(binding, revision: revision)
            guard window.binding == binding else { throw ControlPerceptionError.staleWindow }
            let captureBegan = now()
            let image = try await screenshot(window, {
                try await self.validate(window, revision: revision, verification: .full)
            }, {
                try self.checkAccess(binding, revision: revision)
            })
            let capturedAt = Date()
            try await validate(window, revision: revision, verification: .full)
            try checkAccess(binding, revision: revision)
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
    public func localPreview(of frame: ControlPerceptionFrame) async throws -> CGImage {
        try await withValidatedPreview(of: frame, verification: .identity) { $0 }
    }

    /// Call only from a distinct user confirmation for this exact frame and destination.
    public func authorizeExport(of frame: ControlPerceptionFrame, to destination: String) async throws {
        exportConsent = nil
        guard !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ControlPerceptionError.consentRequired
        }
        try await withValidatedPreview(of: frame, verification: .identity) { _ in
            self.exportConsent = (frame.id, destination)
        }
    }

    /// The consumer must hand off immediately. Queued work needs a new grant and revalidation.
    public func withAuthorizedExport(
        of frame: ControlPerceptionFrame, to destination: String, _ consume: (CGImage) throws -> Void
    ) async throws {
        let authorized = exportConsent?.frame == frame.id && exportConsent?.destination == destination
        exportConsent = nil
        guard authorized else { throw ControlPerceptionError.consentRequired }
        try await withValidatedPreview(of: frame, verification: .full, consume)
    }

    /// Hand off immediately to the approved planner. The returned ID authorizes no click by itself.
    public func startVisualExport(
        of frame: ControlPerceptionFrame, to destination: String, targetLabel: String,
        validateAccess: @escaping @MainActor () throws -> Void,
        send: (CGImage, @MainActor () throws -> Void) throws -> Void
    ) async throws -> UUID {
        visualExport = nil
        clickReview = nil
        let id = UUID()
        try await withAuthorizedExport(of: frame, to: destination) { image in
            try validateAccess()
            guard !targetLabel.isEmpty, targetLabel.utf8.prefix(257).count <= 256,
                  visualTargetIsFrontmost(frame.binding) else { throw ControlVisionError.staleReview }
            try requireVisualAXMiss(targetLabel, frame.binding)
            guard let current = preview, current.frame == frame else { throw ControlVisionError.staleReview }
            let raster = try ControlVisionRaster(image)
            let revision = revision
            try send(image) {
                try validateAccess()
                try self.checkAccess(frame.binding, revision: revision)
                guard self.preview?.frame == frame, self.visualTargetIsFrontmost(frame.binding),
                      self.now() - current.instant < .seconds(5) else {
                    throw ControlVisionError.staleReview
                }
            }
            visualExport = VisualExport(id: id, frame: frame, window: current.window, raster: raster,
                                        revision: revision, deadline: now() + .seconds(45),
                                        targetLabel: targetLabel,
                                        validateAccess: validateAccess)
        }
        return id
    }

    /// Revalidates the exact pixels before displaying a single proposed point for human review.
    public func reviewVisualClick(exportID: UUID, reply: String) async throws -> ControlVisionClickReview? {
        guard !preparingVisualReview, let export = visualExport, export.id == exportID, clickReview == nil else {
            throw ControlVisionError.staleReview
        }
        preparingVisualReview = true
        defer { preparingVisualReview = false }
        do {
            guard let point = try ControlVisionPoint.parse(reply, width: export.frame.pixelWidth,
                                                           height: export.frame.pixelHeight) else {
                visualExport = nil
                return nil
            }
            guard let quartzPoint = export.frame.quartzPoint(for: point.pixelCentre) else {
                throw ControlVisionError.invalidProposal
            }
            let image = try await recheckVisualFrame(export)
            let label = try await verifyVisualHit(export.window, quartzPoint, export.targetLabel)
            try checkVisualExport(export)
            let decision = ControlPolicy.evaluateVisualClick(verifiedTargetName: label)
            await audit?.append(.init(visualDecision: decision, outcome: .review))
            if decision.verdict == .deny, let refusal = decision.refusal(approved: false) { throw refusal }
            try checkVisualExport(export)
            let id = UUID()
            visualExport?.deadline = now() + .seconds(20)
            clickReview = (id, point, label)
            return .init(id: id, image: image, normalizedPoint: CGPoint(
                x: point.pixelCentre.x / CGFloat(image.width), y: point.pixelCentre.y / CGFloat(image.height)
            ), targetLabel: label)
        } catch {
            if visualExport?.id == exportID { visualExport = nil }
            throw error
        }
    }

    /// Call only for an explicit approval of the displayed point. The review is consumed before recapture.
    public func dispatchReviewedVisualClick(reviewID: UUID) async throws {
        try await dispatchReviewedVisualClick(reviewID: reviewID,
                                              perform: ControlWindowCapture.postVisualClick)
    }

    func dispatchReviewedVisualClick(
        reviewID: UUID,
        perform: @MainActor (Window, CGPoint, String, @MainActor () throws -> Void) throws -> Void
    ) async throws {
        guard let review = clickReview, review.id == reviewID, let export = visualExport else {
            throw ControlVisionError.reviewRequired
        }
        clickReview = nil
        defer { if visualExport?.id == export.id { visualExport = nil } }
        var decision: ControlSafetyDecision?
        do {
            try checkVisualExport(export)
            try requireVisualAXMiss(export.targetLabel, export.frame.binding)
            _ = try await recheckVisualFrame(export)
            guard let point = export.frame.quartzPoint(for: review.point.pixelCentre) else {
                throw ControlVisionError.invalidProposal
            }
            let label = try await verifyVisualHit(export.window, point, review.targetLabel)
            let liveDecision = ControlPolicy.evaluateVisualClick(verifiedTargetName: label)
            decision = liveDecision
            if let refusal = liveDecision.refusal(approved: true) { throw refusal }
            guard label == review.targetLabel else { throw ControlVisionError.unverifiedPoint }
            try checkVisualExport(export)
            try perform(export.window, point, label) {
                try self.checkVisualExport(export)
            }
            await audit?.append(.init(visualDecision: liveDecision, outcome: .posted))
        } catch {
            await audit?.append(.init(visualDecision: decision, outcome: .failed))
            throw error
        }
    }

    private func checkVisualExport(_ export: VisualExport) throws {
        try Task.checkCancellation()
        guard visualExport?.id == export.id, now() < export.deadline,
              visualTargetIsFrontmost(export.frame.binding) else { throw ControlVisionError.staleReview }
        try export.validateAccess()
        try checkAccess(export.frame.binding, revision: export.revision)
    }

    private func recheckVisualFrame(_ export: VisualExport) async throws -> CGImage {
        guard !capturing else { throw ControlPerceptionError.busy }
        capturing = true
        defer { capturing = false }
        func recheckFullWindow() async throws {
            try checkVisualExport(export)
            try await validate(export.window, revision: export.revision, verification: .full)
            try checkVisualExport(export)
        }
        try await recheckFullWindow()
        let image = try await screenshot(export.window, recheckFullWindow) {
            try self.checkVisualExport(export)
        }
        guard try ControlVisionRaster(image) == export.raster else { throw ControlVisionError.staleReview }
        try await recheckFullWindow()
        return image
    }

    private func withValidatedPreview<Value>(
        of frame: ControlPerceptionFrame, verification: Verification, _ consume: (CGImage) throws -> Value
    ) async throws -> Value {
        guard let candidate = preview, candidate.frame == frame, now() - candidate.instant < .seconds(5) else {
            throw ControlPerceptionError.staleWindow
        }
        let revision = revision
        try await validate(candidate.window, revision: revision, verification: verification)
        try checkAccess(frame.binding, revision: revision)
        guard preview?.frame == frame, now() - candidate.instant < .seconds(5) else {
            throw ControlPerceptionError.staleWindow
        }
        return try consume(candidate.image)
    }

    private func validate(_ window: Window, revision: UUID, verification: Verification) async throws {
        try checkAccess(window.binding, revision: revision)
        let current = try await inspect(window.binding, verification)
        try checkAccess(window.binding, revision: revision)
        guard current == window else { throw ControlPerceptionError.staleWindow }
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
