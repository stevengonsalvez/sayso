import CoreGraphics
import Foundation
@testable import SaysoCore
import Testing

@MainActor
@Suite struct ControlPerceptionTests {
    @Test func noConsentOrPrivateModeNeverStartsCapture() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        await #expect(throws: ControlPerceptionError.consentRequired) {
            try await perception.capture(binding: fixture.binding)
        }
        try perception.grantPreview(for: fixture.binding)
        fixture.isPrivate = true
        await #expect(throws: ControlPerceptionError.privateApplication) {
            try await perception.capture(binding: fixture.binding)
        }
        #expect(fixture.captures == 0)
        #expect(throws: ControlPerceptionError.privateApplication) {
            try perception.grantPreview(for: fixture.binding)
        }
    }

    @Test func mismatchedIdentityNeverStartsCapture() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        fixture.window = Self.makeWindow(ControlWindowBinding(
            processIdentifier: 412, processStart: Date(timeIntervalSince1970: 2),
            windowID: 17, bundleIdentifier: "test.sayso.Fixture"
        ))
        await #expect(throws: ControlPerceptionError.staleWindow) {
            try await perception.capture(binding: fixture.binding)
        }
        #expect(fixture.captures == 0)
    }

    @Test func movedWindowAndProtectedContentDiscardInFlightPixels() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        fixture.onCapture = {
            fixture.window = Self.makeWindow(fixture.binding, bounds: fixture.window.bounds.offsetBy(dx: 1, dy: 0))
        }
        await #expect(throws: ControlPerceptionError.staleWindow) {
            try await perception.capture(binding: fixture.binding)
        }
        try perception.grantPreview(for: fixture.binding)
        fixture.onCapture = { fixture.protectedContent = true }
        await #expect(throws: ControlPerceptionError.protectedContent) {
            try await perception.capture(binding: fixture.binding)
        }
        #expect(fixture.captures == 2)
    }

    @Test func revocationAndCancellationDiscardInFlightPixels() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        fixture.onCapture = { perception.revoke() }
        await #expect(throws: ControlPerceptionError.consentRequired) {
            try await perception.capture(binding: fixture.binding)
        }

        try perception.grantPreview(for: fixture.binding)
        fixture.onCapture = { withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { try await perception.capture(binding: fixture.binding) }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func lumaGateAndHeartbeatKeepOnlyFreshFrames() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        let first = try #require(try await perception.capture(binding: fixture.binding))
        try perception.grantPreview(for: fixture.binding)
        let unchanged = try await perception.capture(binding: fixture.binding)
        #expect(unchanged == nil)
        await #expect(throws: ControlPerceptionError.staleWindow) { try await perception.localPreview(of: first) }
        fixture.white = 1
        let changed = try #require(try await perception.capture(binding: fixture.binding))
        #expect(changed.id != first.id)
        fixture.instant += .seconds(2)
        let heartbeat = try #require(try await perception.capture(binding: fixture.binding))
        #expect(heartbeat.id != changed.id)
    }

    @Test func revocationDuringPreflightNeverStartsScreenshot() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        fixture.onInspect = { verification in
            guard verification == .full else { return }
            await Task.yield()
            perception.revoke()
        }
        await #expect(throws: ControlPerceptionError.consentRequired) {
            try await perception.capture(binding: fixture.binding)
        }
        #expect(fixture.captures == 0)
    }

    @Test func privacyChangeDuringExportVerificationPreventsHandoff() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        _ = try await perception.localPreview(of: frame)
        #expect(fixture.verifications == [.identity, .full, .full, .identity])
        try await perception.authorizeExport(of: frame, to: "Fixture destination")
        fixture.onInspect = { [unowned fixture] verification in
            guard verification == .full else { return }
            await Task.yield()
            fixture.isPrivate = true
        }
        await #expect(throws: ControlPerceptionError.privateApplication) {
            try await perception.withAuthorizedExport(of: frame, to: "Fixture destination") { _ in
                Issue.record("Privacy changed before transport handoff.")
            }
        }
    }

    @Test func verificationLimitIsDistinctFromProtectedContent() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        fixture.verificationLimit = true
        await #expect(throws: ControlPerceptionError.verificationLimit) {
            try await perception.capture(binding: fixture.binding)
        }
        #expect(fixture.captures == 0)
    }

    @Test func frameTransformUsesDownscaledPixelsAndQuartzOrigin() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        #expect(frame.quartzPoint(for: CGPoint(x: 40, y: 20)) == CGPoint(x: -600, y: 220))
        #expect(frame.quartzPoint(for: CGPoint(x: 80, y: 0)) == nil)
        #expect(frame.quartzPoint(for: CGPoint(x: -.infinity, y: 0)) == nil)
    }

    @Test func previewDoesNotAuthorizeExportAndExportGrantIsOneShot() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        #expect(try await perception.localPreview(of: frame).width == 80)
        var sends = 0
        await #expect(throws: ControlPerceptionError.consentRequired) {
            try await perception.withAuthorizedExport(of: frame, to: "Fixture destination") { _ in sends += 1 }
        }
        try await perception.authorizeExport(of: frame, to: "Fixture destination")
        await #expect(throws: ControlPerceptionError.consentRequired) {
            try await perception.withAuthorizedExport(of: frame, to: "Changed destination") { _ in sends += 1 }
        }
        try await perception.authorizeExport(of: frame, to: "Fixture destination")
        try await perception.withAuthorizedExport(of: frame, to: "Fixture destination") { _ in sends += 1 }
        await #expect(throws: ControlPerceptionError.consentRequired) {
            try await perception.withAuthorizedExport(of: frame, to: "Fixture destination") { _ in sends += 1 }
        }
        #expect(sends == 1)
    }

    @Test func privacyChangesAndExpiredFramesBlockPreviouslyAuthorizedExport() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        try await perception.authorizeExport(of: frame, to: "Fixture destination")
        fixture.isPrivate = true
        await #expect(throws: ControlPerceptionError.privateApplication) {
            try await perception.withAuthorizedExport(of: frame, to: "Fixture destination") { _ in
                Issue.record("Private frame escaped capture gate.")
            }
        }
        fixture.isPrivate = false
        try await perception.authorizeExport(of: frame, to: "Fixture destination")
        fixture.instant += .seconds(5)
        await #expect(throws: ControlPerceptionError.staleWindow) {
            try await perception.withAuthorizedExport(of: frame, to: "Fixture destination") { _ in
                Issue.record("Expired frame escaped capture gate.")
            }
        }
    }

    @Test func visualClickUsesOneDestinationGrantAndOneExactReview() async throws {
        let fixture = Fixture()
        let audit = ControlAuditStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let perception = fixture.perception(audit: audit)
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        var sends = 0
        var clicks: [CGPoint] = []
        var eventTypes: [CGEventType] = []
        var routes: [ControlActionEvents.Destination] = []
        try await perception.authorizeExport(of: frame, to: "fixture:model A")
        await #expect(throws: ControlPerceptionError.consentRequired) {
            _ = try await perception.startVisualExport(of: frame, to: "fixture:model B", targetLabel: "Fixture control", validateAccess: {}) { _, validate in
                try validate()
                sends += 1
            }
        }
        try await perception.authorizeExport(of: frame, to: "fixture:model A")
        let export = try await perception.startVisualExport(of: frame, to: "fixture:model A", targetLabel: "Fixture control", validateAccess: {}) { _, validate in
            try validate()
            sends += 1
        }
        let review = try #require(try await perception.reviewVisualClick(exportID: export, reply: "click 40 20"))
        await #expect(throws: ControlVisionError.reviewRequired) {
            try await perception.dispatchReviewedVisualClick(reviewID: UUID()) { _, point, _, _ in clicks.append(point) }
        }
        #expect(clicks.isEmpty)
        try await perception.dispatchReviewedVisualClick(reviewID: review.id) { window, point, targetLabel, verify in
            #expect(targetLabel == "Fixture control")
            #expect(window.binding == fixture.binding)
            try ControlActionEvents.reviewedClick(
                at: point, mode: .drive, approved: true, beforeDown: verify, verifyPosting: {},
                post: { event, destination in
                    clicks.append(event.location)
                    eventTypes.append(event.type)
                    routes.append(destination)
                }
            )
        }
        await #expect(throws: ControlVisionError.reviewRequired) {
            try await perception.dispatchReviewedVisualClick(reviewID: review.id) { _, point, _, _ in clicks.append(point) }
        }
        #expect(sends == 1)
        #expect(clicks == Array(repeating: CGPoint(x: -597.5, y: 222.5), count: 2))
        #expect(eventTypes == [.leftMouseDown, .leftMouseUp])
        #expect(routes == [.hid, .hid])
        #expect(fixture.captures == 3)
        let entries = await audit.entries()
        #expect(entries.count == 2)
        #expect(entries.map(\.actionKind) == [.clickAt, .clickAt])
        #expect(entries.map(\.executionMethod) == [.pointerClick, .unspecified])
        #expect(entries.allSatisfy { $0.decision?.rule == .pointerReview && $0.effect == .unknown })
        let log = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
        for marker in ["Fixture control", "fixture:model", "test.sayso.Fixture", "-597.5", "click 40 20"] {
            #expect(!log.contains(marker))
        }
    }

    @Test func visualApprovalFailsClosedOnPrivateModePixelChangeOrReadOnlyMode() async throws {
        for change in ["private", "pixels", "mode", "inactive", "ax available"] {
            let fixture = Fixture()
            let perception = fixture.perception()
            try perception.grantPreview(for: fixture.binding)
            let frame = try #require(try await perception.capture(binding: fixture.binding))
            try await perception.authorizeExport(of: frame, to: "fixture:model")
            let export = try await perception.startVisualExport(of: frame, to: "fixture:model", targetLabel: "Fixture control", validateAccess: {
                guard fixture.permitsDriveAction else { throw ControlVisionError.unavailable }
            }) { _, validate in try validate() }
            let review = try #require(try await perception.reviewVisualClick(exportID: export, reply: "click 12 13"))
            fixture.isPrivate = change == "private"
            fixture.white = change == "pixels" ? 0.1 : 0
            fixture.permitsDriveAction = change != "mode"
            fixture.isFrontmost = change != "inactive"
            fixture.accessibleTarget = change == "ax available"
            var dispatched = false
            do {
                try await perception.dispatchReviewedVisualClick(reviewID: review.id) { _, _, _, verify in try verify(); dispatched = true }
                Issue.record("Visual click ran after \(change) changed")
            } catch let error as ControlPerceptionError {
                #expect(change == "private" && error == .privateApplication)
            } catch let error as ControlVisionError {
                let expected: ControlVisionError
                switch change {
                case "pixels", "inactive": expected = .staleReview
                case "ax available": expected = .accessibilityTargetAvailable
                default: expected = .unavailable
                }
                #expect(error == expected)
            }
            #expect(!dispatched)
        }
    }

    @Test func disabledTapAtVisualDispatchConsumesReviewWithoutPosting() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        var inputTapEnabled = true
        let stoppedMonitor = SaysoError.unavailable("Control cancelled because input monitoring stopped.")
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        try await perception.authorizeExport(of: frame, to: "fixture:model")
        let export = try await perception.startVisualExport(
            of: frame, to: "fixture:model", targetLabel: "Fixture control", validateAccess: {
                guard inputTapEnabled else { throw stoppedMonitor }
            }
        ) { _, validate in try validate() }
        let review = try #require(try await perception.reviewVisualClick(exportID: export, reply: "click 12 13"))

        var dispatched = false
        await #expect(throws: stoppedMonitor) {
            try await perception.dispatchReviewedVisualClick(reviewID: review.id) { _, point, _, verify in
                inputTapEnabled = false
                try ControlActionEvents.reviewedClick(
                    at: point, mode: .drive, approved: true, beforeDown: verify, verifyPosting: {},
                    post: { _, _ in dispatched = true }
                )
            }
        }
        #expect(!dispatched)
        inputTapEnabled = true
        await #expect(throws: ControlVisionError.reviewRequired) {
            try await perception.dispatchReviewedVisualClick(reviewID: review.id) { _, _, _, _ in
                dispatched = true
            }
        }
        #expect(!dispatched)
    }

    @Test func policyDeniesRiskyLiveLabelAndRecordsFailedVisualDispatch() async throws {
        let fixture = Fixture()
        let audit = ControlAuditStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let perception = fixture.perception(audit: audit)
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        try await perception.authorizeExport(of: frame, to: "fixture:model")
        let export = try await perception.startVisualExport(
            of: frame, to: "fixture:model", targetLabel: "Fixture control", validateAccess: {}
        ) { _, validate in try validate() }
        let review = try #require(try await perception.reviewVisualClick(exportID: export, reply: "click 12 13"))
        fixture.hitLabel = "Delete confidential fixture"

        await #expect(throws: SaysoError.invalidAction("Control safety policy denied this action")) {
            try await perception.dispatchReviewedVisualClick(reviewID: review.id) { _, _, _, _ in
                Issue.record("A denied visual target reached the click route")
            }
        }
        let entries = await audit.entries()
        let failure = try #require(entries.first)
        #expect(failure.dispatchFailed)
        #expect(failure.decision?.verdict == .deny)
        #expect(failure.decision?.rule == .targetNameFloor)
        #expect(failure.effect == .unknown)
        #expect(!String(decoding: try JSONEncoder().encode(entries), as: UTF8.self).contains("confidential fixture"))
    }

    @Test func hardwareMotionAfterVisualApprovalRevokesBeforePosting() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        try await perception.authorizeExport(of: frame, to: "fixture:model")
        let export = try await perception.startVisualExport(
            of: frame, to: "fixture:model", targetLabel: "Fixture control", validateAccess: {}
        ) { _, validate in try validate() }
        let review = try #require(try await perception.reviewVisualClick(exportID: export, reply: "click 12 13"))
        let event = try #require(CGEvent(source: nil))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        event.setIntegerValueField(.eventSourceStateID, value: Int64(CGEventSourceStateID.hidSystemState.rawValue))
        fixture.onCapture = {
            var input = ControlInputClassifier()
            for tick in UInt64(1)...3 {
                event.timestamp = tick
                if input.observe(ControlInputSample(.mouseMoved, event: event), awaitingDecision: false) == .takeover {
                    perception.revoke()
                    return
                }
            }
            Issue.record("Hardware motion after approval should take over")
        }

        await #expect(throws: ControlVisionError.staleReview) {
            try await perception.dispatchReviewedVisualClick(reviewID: review.id) { _, _, _, _ in
                Issue.record("A taken-over review reached the pointer route")
            }
        }
    }

    @Test func visualReviewBindsToAXHitAndRejectsNewNativeAction() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        try await perception.authorizeExport(of: frame, to: "fixture:model")
        let export = try await perception.startVisualExport(
            of: frame, to: "fixture:model", targetLabel: "Fixture control", validateAccess: {}
        ) { _, validate in try validate() }
        let review = try #require(try await perception.reviewVisualClick(exportID: export, reply: "click 12 13"))
        #expect(review.targetLabel == "Fixture control")
        fixture.rejectVisualHit = .accessibilityTargetAvailable
        await #expect(throws: ControlVisionError.accessibilityTargetAvailable) {
            try await perception.dispatchReviewedVisualClick(reviewID: review.id) { _, _, _, _ in
                Issue.record("Native actionable control reached coordinate dispatch")
            }
        }
    }

    @Test func unmatchedAXHitNeverReceivesVisualReview() async throws {
        let fixture = Fixture()
        let perception = fixture.perception()
        try perception.grantPreview(for: fixture.binding)
        let frame = try #require(try await perception.capture(binding: fixture.binding))
        try await perception.authorizeExport(of: frame, to: "fixture:model")
        let export = try await perception.startVisualExport(
            of: frame, to: "fixture:model", targetLabel: "Fixture control", validateAccess: {}
        ) { _, validate in try validate() }
        fixture.rejectVisualHit = .unverifiedPoint
        await #expect(throws: ControlVisionError.unverifiedPoint) {
            _ = try await perception.reviewVisualClick(exportID: export, reply: "click 12 13")
        }
    }

    @Test func visualProposalRejectsOutOfFrameAndMultipleActions() throws {
        for answer in ["click 80 2", "click 1 40", "click -1 3", "click 1 2\nclick 2 3"] {
            #expect(throws: ControlVisionError.invalidProposal) {
                try ControlVisionPoint.parse(answer, width: 80, height: 40)
            }
        }
        #expect(try ControlVisionPoint.parse("blocked", width: 80, height: 40) == nil)
    }

    @Test func onlyNoAccessibilityMatchIsAVisionFallback() throws {
        func snapshot(_ elements: [DesktopElement]) -> DesktopSnapshot {
            .init(processIdentifier: 412, applicationName: "Fixture", windowTitle: "Fixture",
                  focusedRole: "AXWindow", focusedValue: "", isProtected: false, elements: elements)
        }
        let button = DesktopElement(id: "button", role: "AXButton", title: "Fixture action")
        let other = DesktopElement(id: "other", role: "AXButton", title: "Fixture action")
        let staticLabel = DesktopElement(id: "label", role: "AXStaticText", title: "Fixture action", supportsPress: false)
        let unsupported = DesktopElement(id: "group", role: "AXGroup", title: "Fixture action", supportsPress: false)
        #expect(throws: ControlPlanner.ExactClickError.noMatch) {
            try ControlPlanner.exactClickAction(named: "Missing", in: snapshot([button]))
        }
        #expect(throws: ControlPlanner.ExactClickError.ambiguousPress) {
            try ControlPlanner.exactClickAction(named: "Fixture action", in: snapshot([button, other]))
        }
        #expect(throws: ControlPlanner.ExactClickError.staticLabelOnly) {
            try ControlPlanner.exactClickAction(named: "Fixture action", in: snapshot([staticLabel]))
        }
        #expect(throws: ControlPlanner.ExactClickError.unsupported) {
            try ControlPlanner.exactClickAction(named: "Fixture action", in: snapshot([unsupported]))
        }
        let resolved = snapshot([button])
        #expect(try ControlPlanner.exactClickAction(named: "Fixture action", in: resolved)
                == .press(elementID: "button", expectedFingerprint: resolved.fingerprint))
    }

    @Test func privateApplicationSettingsRoundTripAndDefaultOff() throws {
        let decoder = JSONDecoder()
        let oldSettings = try decoder.decode(SaysoSettings.self, from: Data("{}".utf8))
        #expect(oldSettings.controlPrivateApplications.isEmpty)
        var settings = oldSettings
        settings.controlPrivateApplications = ["test.sayso.Fixture"]
        let saved = try JSONEncoder().encode(settings)
        #expect(try decoder.decode(SaysoSettings.self, from: saved).controlPrivateApplications
                == settings.controlPrivateApplications)
    }

    private static func makeWindow(
        _ binding: ControlWindowBinding, bounds: CGRect = CGRect(x: -800, y: 120, width: 400, height: 200)
    ) -> ControlPerception.Window {
        .init(binding: binding, bounds: bounds, displayID: 7, scale: 2)
    }

    @MainActor
    private final class Fixture {
        let binding = ControlWindowBinding(
            processIdentifier: 412, processStart: Date(timeIntervalSince1970: 1),
            windowID: 17, bundleIdentifier: "test.sayso.Fixture"
        )
        lazy var window = makeWindow(binding)
        var isPrivate = false
        var protectedContent = false
        var isFrontmost = true
        var accessibleTarget = false
        var rejectVisualHit: ControlVisionError?
        var hitLabel: String?
        var permitsDriveAction = true
        var verificationLimit = false
        var white: CGFloat = 0
        var captures = 0
        var instant = ContinuousClock.now
        var onCapture: () -> Void = {}
        var onInspect: (ControlPerception.Verification) async -> Void = { _ in }
        var verifications: [ControlPerception.Verification] = []

        func perception(audit: ControlAuditStore? = nil) -> ControlPerception {
            ControlPerception(
                inspect: { _, verification in
                    self.verifications.append(verification)
                    await self.onInspect(verification)
                    if verification == .full, self.verificationLimit {
                        throw ControlPerceptionError.verificationLimit
                    }
                    guard !self.protectedContent else { throw ControlPerceptionError.protectedContent }
                    return self.window
                },
                screenshot: { _, validate, authorize in
                    try await validate()
                    try authorize()
                    self.captures += 1
                    let context = try #require(CGContext(
                        data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 80,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                    ))
                    context.setFillColor(gray: self.white, alpha: 1)
                    context.fill(CGRect(x: 0, y: 0, width: 80, height: 40))
                    self.onCapture()
                    return try #require(context.makeImage())
                },
                isPrivate: { _ in self.isPrivate },
                visualTargetIsFrontmost: { _ in self.isFrontmost },
                requireVisualAXMiss: { _, _ in
                    if self.accessibleTarget { throw ControlVisionError.accessibilityTargetAvailable }
                },
                verifyVisualHit: { _, _, label in
                    if let rejection = self.rejectVisualHit { throw rejection }
                    return self.hitLabel ?? label
                },
                now: { self.instant },
                audit: audit
            )
        }
    }
}
