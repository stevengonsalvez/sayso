import XCTest

/// Run only in an isolated macOS test account: the app also reads history and keychain state.
final class DesktopControlSettingUITests: XCTestCase {
    func testControlToggleStartsOffAndEnablesActions() {
        let path = ProcessInfo.processInfo.environment["SAYSO_APP_PATH"] ?? "\(NSHomeDirectory())/.artifacts/Sayso Notch.app"
        let app = XCUIApplication(url: URL(fileURLWithPath: path))
        app.launchArguments = ["--ui-test-fresh-settings"]
        app.launch()
        defer { app.terminate() }
        let tab = app.descendants(matching: .any)["studio-tab-control"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.click()
        let toggle = app.descendants(matching: .any)["settings-desktop-control-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let capture = app.buttons["Capture desktop"]
        XCTAssertTrue(waitForState(false, toggle: toggle, capture: capture))
        toggle.click()
        XCTAssertTrue(waitForState(true, toggle: toggle, capture: capture))
        toggle.click()
        XCTAssertTrue(waitForState(false, toggle: toggle, capture: capture))
    }

    private func waitForState(_ enabled: Bool, toggle: XCUIElement, capture: XCUIElement) -> Bool {
        let predicate = NSPredicate { _, _ in
            capture.exists && self.isOn(toggle) == enabled && capture.isEnabled == enabled
        }
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 5) == .completed
    }

    private func isOn(_ toggle: XCUIElement) -> Bool? {
        switch toggle.value {
        case let number as NSNumber: number.boolValue
        case let text as String where text == "0" || text == "1": text == "1"
        default: nil
        }
    }
}
