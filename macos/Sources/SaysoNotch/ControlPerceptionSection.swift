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
        do {
            let application = try model.controlTarget()
            target = try ControlWindowCapture.bindFocusedWindow(of: application)
            applicationName = application.localizedName ?? "Selected app"
        } catch {
            status = "Focus a window in another app, then return here. Window preview needs Accessibility access."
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
        clear()
        let capture = ControlPerception { [weak model] bundle in
            guard let model, model.settings.desktopControlEnabled else { return true }
            return model.settings.controlPrivateApplications.contains(bundle)
        }
        perception = capture
        captureTask = Task { @MainActor in
            defer { if perception === capture { captureTask = nil } }
            do {
                try capture.grantPreview(for: target)
                if let frame = try await capture.capture(binding: target) {
                    image = try capture.localPreview(of: frame)
                    try await Task.sleep(for: .seconds(5))
                }
                clear()
            } catch is CancellationError {
                return
            } catch {
                guard perception === capture else { return }
                capture.revoke()
                image = nil
                switch error {
                case ControlPerceptionError.screenPermissionRequired:
                    needsScreenPermission = true
                    status = "Allow Screen Recording in macOS to preview a window."
                case ControlPerceptionError.protectedContent:
                    status = "Preview blocked. The window contains secure content or could not be checked."
                default:
                    status = "Preview unavailable. Select a visible window entirely on one display and try again."
                }
            }
        }
    }

    private func clear() {
        captureTask?.cancel()
        captureTask = nil
        perception?.revoke()
        perception = nil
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
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 240)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Local preview of selected window")
                }
            }
        }
    }
}

struct ControlStatusSummary: View {
    let grounded: Bool
    let status: String
    let tint: Color

    var body: some View {
        HStack {
            Label("Status", systemImage: "scope")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Spacer()
            Text(grounded ? "Grounded" : "Awaiting capture")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(tint, in: Capsule())
        }
        Text(status)
            .font(.body.weight(.medium))
            .foregroundStyle(.white)
    }
}
