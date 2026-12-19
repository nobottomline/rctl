import XCTest

/// Tools on a relay session in the debug demo. The demo device answers the
/// `controller-operations` channel from memory, so these runs exercise the
/// relay services, the capability gate and the UI without a network.
final class RemoteRelayToolsUITests: RctlUITestCase {
    private func launch(tool: String) -> XCUIApplication {
        launchApp(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-demo-path=relay",
                   "--rctl-remote-tool=\(tool)"])
    }

    func testRelayConsoleReadsTheDeviceAndKeepsScriptsLocal() {
        let app = launch(tool: "console")
        let runDiagnostics = app.buttons["console-diagnostics-run"]
        XCTAssertTrue(runDiagnostics.waitForExistence(timeout: 10), "Console opens on a relay session")
        let version = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS %@", "14.8")).firstMatch
        XCTAssertTrue(version.waitForExistence(timeout: 5), "device.info answers over the relay")

        scrollAndTap(runDiagnostics, in: app, timeout: 5)
        XCTAssertTrue(app.staticTexts["Performance"].waitForExistence(timeout: 5), "device.diagnostics answers")

        let apps = app.buttons["console-browse-apps"]
        scroll(to: apps, in: app)
        tapWhenHittable(apps, timeout: 5)
        // Twelve apps arrive in two pages of `apps.list`; the last is on the second.
        let search = app.searchFields["console-apps-search"]
        tapWhenHittable(search, timeout: 5)
        search.typeText("Weather")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Weather"))
            .firstMatch.waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)
        XCTAssertTrue(waitForDisappearance(search, timeout: 5))

        let script = app.buttons["console-run-script"]
        scroll(to: script, in: app)
        tapWhenHittable(script, timeout: 5)
        XCTAssertFalse(app.textViews["console-script-input"].waitForExistence(timeout: 1.5),
                       "/v1/script is never exposed to relay controllers")
        let respring = app.buttons["console-respring"]
        scroll(to: respring, in: app)
        XCTAssertTrue(respring.isEnabled, "Respring is the confirmed system.respring with system.destructive")
    }

    func testRelayClipboardFetchesAndSends() {
        let app = launch(tool: "clipboard")
        XCTAssertTrue(app.staticTexts["Clipboard"].waitForExistence(timeout: 10))
        let text = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "relay-notes", "relay-notes")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5), "clipboard.read fills the draft")
        let send = app.buttons["Send to device"]
        XCTAssertTrue(waitForHittable(send, timeout: 5))
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "isEnabled == true"), on: send, timeout: 5))
        send.tap()
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 5))
    }

    private func scroll(to element: XCUIElement, in app: XCUIApplication) {
        var attempts = 0
        while (!element.exists || !element.isHittable) && attempts < 8 {
            app.swipeUp()
            attempts += 1
        }
    }
}
