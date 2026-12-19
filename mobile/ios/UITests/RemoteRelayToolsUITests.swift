import XCTest

/// Tools on a relay session in the debug demo. The demo device answers the
/// `controller-operations` channel from memory, so these runs exercise the
/// relay services, the capability gate and the UI without a network.
final class RemoteRelayToolsUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launch(tool: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-demo-path=relay",
                               "--rctl-remote-tool=\(tool)"]
        app.launch()
        return app
    }

    @MainActor
    func testRelayConsoleReadsTheDeviceAndKeepsScriptsLocal() {
        let app = launch(tool: "console")
        let runDiagnostics = app.buttons["console-diagnostics-run"]
        XCTAssertTrue(runDiagnostics.waitForExistence(timeout: 10), "Console opens on a relay session")
        let version = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS %@", "14.8")).firstMatch
        XCTAssertTrue(version.waitForExistence(timeout: 5), "device.info answers over the relay")

        runDiagnostics.tap()
        XCTAssertTrue(app.staticTexts["Performance"].waitForExistence(timeout: 5), "device.diagnostics answers")

        let apps = app.buttons["console-browse-apps"]
        scroll(to: apps, in: app)
        apps.tap()
        // Twelve apps arrive in two pages of `apps.list`; the last is on the second.
        let search = app.searchFields["console-apps-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Weather")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Weather"))
            .firstMatch.waitForExistence(timeout: 5))
        app.buttons["Back"].firstMatch.tap()

        let script = app.buttons["console-run-script"]
        scroll(to: script, in: app)
        script.tap()
        XCTAssertFalse(app.textViews["console-script-input"].waitForExistence(timeout: 1.5),
                       "/v1/script is never exposed to relay controllers")
        let respring = app.buttons["console-respring"]
        scroll(to: respring, in: app)
        XCTAssertTrue(respring.isEnabled, "Respring is the confirmed system.respring with system.destructive")
    }

    @MainActor
    func testRelayClipboardFetchesAndSends() {
        let app = launch(tool: "clipboard")
        XCTAssertTrue(app.staticTexts["Clipboard"].waitForExistence(timeout: 10))
        let text = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "relay-notes", "relay-notes")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5), "clipboard.read fills the draft")
        let send = app.buttons["Send to device"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertTrue(send.isEnabled)
        send.tap()
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    private func scroll(to element: XCUIElement, in app: XCUIApplication) {
        var attempts = 0
        while (!element.exists || !element.isHittable) && attempts < 8 {
            app.swipeUp()
            attempts += 1
        }
    }
}
