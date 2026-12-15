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
        XCTAssertEqual(isOn(toggle), false)
        let capture = app.buttons["Capture desktop"]
        XCTAssertFalse(capture.isEnabled)
        toggle.click()
        XCTAssertEqual(isOn(toggle), true)
        XCTAssertTrue(capture.isEnabled)
        toggle.click()
        XCTAssertEqual(isOn(toggle), false)
        XCTAssertFalse(capture.isEnabled)
    }

    private func isOn(_ toggle: XCUIElement) -> Bool? {
        switch toggle.value {
        case let number as NSNumber: number.boolValue
        case let text as String where text == "0" || text == "1": text == "1"
        default: nil
        }
    }
}
