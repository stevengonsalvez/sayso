import AppKit
import Combine
import SaysoCore
import SwiftUI

@MainActor
final class ControlVisionWorkflow: ObservableObject {
    enum Phase: Equatable {
        case inactive, working, awaitingReview

        var awaitsUserDecision: Bool { self == .awaitingReview }
    }

    @Published private(set) var phase: Phase = .inactive
    var busy: Bool { phase != .inactive }
    var awaitsUserDecision: Bool { phase.awaitsUserDecision && panel?.isVisible == true }
    @Published private(set) var status: String?

    private var operation = UUID()
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var focusWatch: AnyCancellable?
    private var perception: ControlPerception?
    private var panel: NSPanel?
    private var releaseAccess: (@MainActor () -> Void)?

    func begin(
        application: NSRunningApplication, label: String, planner: ControlVisionPlanner, audit: ControlAuditStore,
        isPrivate: @escaping @MainActor (String) -> Bool,
        validateAccess: @escaping @MainActor () throws -> Void,
        releaseAccess: @escaping @MainActor () -> Void
    ) {
        cancel()
        self.releaseAccess = releaseAccess
        let id = operation
        let perception = ControlPerception(isPrivate: isPrivate, audit: audit)
        self.perception = perception
        phase = .working
        work = Task { @MainActor in
            do {
                try validateAccess()
                let binding = try await ControlWindowCapture.bindFocusedWindow(of: application)
                try await ControlWindowCapture.activateVisualCaptureTarget(binding)
                try validateAccess()
                try AXDesktopController().requireUnresolvedVisualTarget(label, binding: binding)
                try perception.grantPreview(for: binding)
                guard let frame = try await perception.capture(binding: binding) else { throw ControlVisionError.unavailable }
                let image = try await perception.localPreview(of: frame)
                try Task.checkCancellation()
                guard id == operation else { return }
                focusWatch = NSWorkspace.shared.notificationCenter.publisher(
                    for: NSWorkspace.didActivateApplicationNotification
                ).sink { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.operation == id,
                              NSWorkspace.shared.frontmostApplication?.processIdentifier != binding.processIdentifier
                        else { return }
                        self.cancel()
                    }
                }
                show(title: "Review Window Export") {
                    ControlVisionExportCard(
                        image: image, destination: planner.destination,
                        send: { [weak self] in
                            self?.send(frame: frame, perception: perception, planner: planner, label: label,
                                       validateAccess: validateAccess, id: id)
                        },
                        discard: { [weak self] in self?.cancel() }
                    )
                }
                closeAfter(.seconds(5), id: id)
            } catch {
                fail(error, id: id)
            }
        }
    }

    func cancel() {
        phase = .inactive
        operation = UUID()
        work?.cancel()
        work = nil
        timeout?.cancel()
        timeout = nil
        focusWatch?.cancel()
        focusWatch = nil
        perception?.revoke()
        perception = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        let release = releaseAccess
        releaseAccess = nil
        release?()
        status = nil
    }

    private func send(
        frame: ControlPerceptionFrame, perception: ControlPerception, planner: ControlVisionPlanner, label: String,
        validateAccess: @escaping @MainActor () throws -> Void, id: UUID
    ) {
        guard id == operation, awaitsUserDecision else { return }
        phase = .working
        panel?.orderOut(nil)
        timeout?.cancel()
        work = Task { @MainActor in
            do {
                try validateAccess()
                try await perception.authorizeExport(of: frame, to: planner.destination)
                var response: Task<String, Error>?
                let ticket = try await perception.startVisualExport(
                    of: frame, to: planner.destination, targetLabel: label, validateAccess: validateAccess
                ) { image, validate in
                    response = try planner.start(image: image, target: label, validateForSend: validate)
                }
                guard let response else { throw ControlVisionError.unavailable }
                let answer = try await withTaskCancellationHandler {
                    try await response.value
                } onCancel: {
                    response.cancel()
                }
                try Task.checkCancellation()
                guard id == operation else { return }
                guard let review = try await perception.reviewVisualClick(exportID: ticket, reply: answer) else {
                    throw ControlVisionError.invalidProposal
                }
                try Task.checkCancellation()
                guard id == operation else { return }
                show(title: "Review Visual Click") {
                    ControlVisionReviewCard(review: review, approve: { [weak self] in
                        self?.approve(review.id, perception: perception, operationID: id)
                    }, discard: { [weak self] in self?.cancel() })
                }
                closeAfter(.seconds(20), id: id)
            } catch {
                fail(error, id: id)
            }
        }
    }

    private func approve(_ reviewID: UUID, perception: ControlPerception, operationID: UUID) {
        guard operationID == operation, awaitsUserDecision else { return }
        phase = .working
        panel?.orderOut(nil)
        timeout?.cancel()
        work = Task { @MainActor in
            do {
                try await perception.dispatchReviewedVisualClick(reviewID: reviewID)
                guard operationID == operation else { return }
                cancel()
                status = "Reviewed click requested. Effect unverified."
            } catch {
                fail(error, id: operationID)
            }
        }
    }

    private func closeAfter(_ duration: Duration, id: UUID) {
        timeout?.cancel()
        timeout = Task { @MainActor in
            do {
                try await Task.sleep(for: duration)
                guard id == operation else { return }
                cancel()
                status = "The review expired. Preview the window again."
            } catch {}
        }
    }

    private func fail(_ error: Error, id: UUID) {
        guard id == operation else { return }
        cancel()
        if !(error is CancellationError) { status = error.localizedDescription }
    }

    private func show<Content: View>(title: String, @ViewBuilder content: () -> Content) {
        let panel = self.panel ?? NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        self.panel = panel
        panel.title = title
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        let host = NSHostingView(rootView: ControlVisionPanelContent(content: content))
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        panel.center()
        phase = .awaitingReview
        panel.orderFrontRegardless()
    }
}
