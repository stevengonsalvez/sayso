import Foundation

/// User-facing instructions for grounded actions that will not be dispatched.
enum ControlActionPreview {
    static func instruction(
        for action: DesktopAction, snapshot: DesktopSnapshot,
        applications: [InstalledDesktopApplication]
    ) -> String {
        func control(_ id: String, fallback: String = "the visible control") -> String {
            label(snapshot.elements.first { $0.id == id }?.title) ?? fallback
        }

        func app(_ bundleIdentifier: String) -> String {
            if bundleIdentifier == ControlTryNowPolicy.calculatorBundleIdentifier { return "Calculator" }
            let name = applications.first { $0.bundleIdentifier == bundleIdentifier }?.name
            return label(name) ?? "the requested app"
        }

        switch action {
        case let .press(id, _), let .clickAt(id, _): return "Click \(control(id))."
        case let .focus(id, _): return "Focus \(control(id))."
        case let .select(id, _): return "Select \(control(id))."
        case let .drag(source, destination, _):
            let sourceLabel = control(source, fallback: "the source control")
            let destinationLabel = control(destination, fallback: "the destination control")
            return "Drag \(sourceLabel) to \(destinationLabel)."
        case .type, .typeInto: return "Enter the requested text."
        case .open: return "Open the requested website."
        case .openFolder: return "Open the requested folder."
        case let .activate(bundle), let .activateApplication(bundle, _): return "Open \(app(bundle))."
        case let .quit(bundle): return "Quit \(app(bundle))."
        case let .scroll(lines, _): return lines < 0 ? "Scroll down." : "Scroll up."
        case let .key(key, _):
            switch key {
            case .up, .down, .left, .right: return "Press the \(key.rawValue) arrow."
            case .tab, .space, .return, .escape: return "Press \(key.rawValue.capitalized)."
            case .undo: return "Undo the last change."
            case .redo: return "Redo the last change."
            case .closeWindow: return "Close the current window."
            case .goBack: return "Go back."
            case .goForward: return "Go forward."
            case .nextTab: return "Switch to the next tab."
            case .previousTab: return "Switch to the previous tab."
            }
        }
    }

    private static func label(_ name: String?) -> String? {
        guard let name, !name.isEmpty, name.count <= 64 else { return nil }
        if ["+", "-", "−", "×", "÷", "="].contains(name) { return "“\(name)”" }

        // A suffix can mark a control label. Dots inside the label can expose hosts or filenames.
        let suffix = ["…", "...", " →"].first { name.hasSuffix($0) } ?? ""
        let title = name.dropLast(suffix.count)
        guard title.contains(where: { $0.isLetter || $0.isNumber }),
              title.allSatisfy({ $0.isLetter || $0.isNumber || " -'’".contains($0) }) else { return nil }
        return "“\(name)”"
    }
}
