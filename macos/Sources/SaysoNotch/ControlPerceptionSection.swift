import AppKit
import SaysoCore
import SwiftUI

struct ControlPerceptionSection: View {
    @ObservedObject var model: SaysoAppModel
    @State private var target: ControlWindowBinding?
    @State private var applicationName: String?
    @State private var perception: ControlPerception?
    @State private var captureTask: Task<Void, Never>?
    @State private var image: CGImage?
    @State private var status: String?
    @State private var needsScreenPermission = false

    private var isPrivate: Bool {
        target.map { model.settings.controlPrivateApplications.contains($0.bundleIdentifier) } ?? false
    }

    var body: some View {
        ControlPerceptionCard(
            applicationName: applicationName, isPrivate: isPrivate, busy: captureTask != nil && image == nil,
            image: image, status: status, needsScreenPermission: needsScreenPermission,
            selectWindow: selectWindow, togglePrivate: togglePrivate, preview: preview, clear: clear,
            requestPermission: { _ = CGRequestScreenCaptureAccess() }
        )
        .disabled(!model.settings.desktopControlEnabled)
        .onChange(of: model.settings.desktopControlEnabled) { _, enabled in
            if !enabled { clear() }
        }
        .onChange(of: isPrivate) { _, isPrivate in
            if isPrivate { clear() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in clear() }
        .onDisappear(perform: clear)
    }

    private func selectWindow() {
        clear()
        target = nil
        applicationName = nil
        guard CGPreflightScreenCaptureAccess() else {
            needsScreenPermission = true
            status = "Allow Screen Recording in macOS to select a window."
            return
        }
        captureTask = Task { @MainActor in
            defer { if !Task.isCancelled { captureTask = nil } }
            do {
                let application = try model.controlTarget()
                target = try await ControlWindowCapture.bindFocusedWindow(of: application)
                applicationName = application.localizedName ?? "Selected app"
            } catch {
                guard !Task.isCancelled else { return }
                status = "Focus a window in another app, then return here. Window preview needs Accessibility access."
            }
        }
    }

    private func togglePrivate() {
        guard let bundle = target?.bundleIdentifier else { return }
        clear()
        if isPrivate {
            model.settings.controlPrivateApplications.remove(bundle)
        } else {
            model.settings.controlPrivateApplications.insert(bundle)
        }
        model.save()
    }

    private func preview() {
        guard let target, model.settings.desktopControlEnabled, !isPrivate else { return }
        stopPreview()
        let capture = perception ?? ControlPerception { [weak model] bundle in
            guard let model, model.settings.desktopControlEnabled else { return true }
            return model.settings.controlPrivateApplications.contains(bundle)
        }
        perception = capture
        captureTask = Task { @MainActor in
            defer { if !Task.isCancelled, perception === capture { captureTask = nil } }
            do {
                try capture.grantPreview(for: target)
                if let frame = try await capture.capture(binding: target) {
                    let previewImage = try await capture.localPreview(of: frame)
                    try Task.checkCancellation()
                    image = previewImage
                    try await Task.sleep(for: .seconds(5))
                } else {
                    status = "Window unchanged. Try another preview in a moment."
                }
                capture.discardFrame()
                image = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, perception === capture else { return }
                capture.revoke()
                image = nil
                switch error {
                case ControlPerceptionError.screenPermissionRequired:
                    needsScreenPermission = true
                    status = "Allow Screen Recording in macOS to preview a window."
                case ControlPerceptionError.protectedContent:
                    status = "Preview blocked. This window contains a secure field."
                case ControlPerceptionError.secureInputActive:
                    status = "Preview paused while macOS secure keyboard entry is active."
                case ControlPerceptionError.verificationLimit:
                    status = "This window is too complex to verify safely."
                case ControlPerceptionError.verificationUnavailable:
                    status = "Accessibility could not verify this window safely."
                default:
                    status = "Preview unavailable. Select a visible window entirely on one display and try again."
                }
            }
        }
    }

    private func clear() {
        stopPreview()
        perception?.revoke()
        perception = nil
    }

    private func stopPreview() {
        captureTask?.cancel()
        captureTask = nil
        perception?.discardFrame()
        image = nil
        status = nil
        needsScreenPermission = false
    }
}

struct ControlPerceptionCard: View {
    let applicationName: String?
    let isPrivate: Bool
    let busy: Bool
    let image: CGImage?
    let status: String?
    let needsScreenPermission: Bool
    let selectWindow: () -> Void
    let togglePrivate: () -> Void
    let preview: () -> Void
    let clear: () -> Void
    let requestPermission: () -> Void

    var body: some View {
        SaysoSectionHeader(text: "Window Preview")
        SaysoCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Preview one window on this Mac. Private mode blocks capture for the selected app.")
                    .font(.callout)
                    .foregroundStyle(SaysoPalette.muted)
                HStack {
                    Button("Select last used window", action: selectWindow)
                    if let applicationName {
                        Label(applicationName, systemImage: "macwindow")
                            .foregroundStyle(.white)
                    }
                }
                if applicationName != nil {
                    Toggle("Private mode for this app", isOn: Binding(
                        get: { isPrivate }, set: { _ in togglePrivate() }
                    ))
                    HStack {
                        Button("Preview once", action: preview)
                            .buttonStyle(.borderedProminent)
                            .tint(SaysoPalette.cobalt)
                            .disabled(isPrivate || busy)
                        if busy || image != nil {
                            Button(busy ? "Cancel Preview" : "Clear Preview", action: clear)
                        }
                    }
                }
                if let status {
                    Text(status).font(.caption).foregroundStyle(SaysoPalette.muted)
                }
                if needsScreenPermission {
                    Button("Request Screen Recording Access", action: requestPermission)
                }
                if let image {
                    Image(image, scale: 1, label: Text("Local preview of selected window"))
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 240)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}
