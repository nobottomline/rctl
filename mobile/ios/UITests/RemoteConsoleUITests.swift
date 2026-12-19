import XCTest

final class RemoteConsoleUITests: RctlUITestCase {
    private func launchConsole() -> XCUIApplication {
        launchApp([
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-tool=console",
        ])
    }

    func testConsoleLoadsDeviceInfoRunsDiagnosticsBrowsesAppsValidatesURLAndConfirmsRespring() {
        let app = launchConsole()

        // Device info loaded
        let runDiag = app.buttons["console-diagnostics-run"]
        XCTAssertTrue(runDiag.waitForExistence(timeout: 10), "Console should open from demo launch argument")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS %@", "14.8")).firstMatch.waitForExistence(timeout: 5))

        // Run diagnostics on demand
        scrollAndTap(runDiag, in: app, timeout: 5)
        XCTAssertTrue(app.staticTexts["Performance"].waitForExistence(timeout: 5), "Diagnostics categories should appear after tapping Run")

        // Open Applications list and search
        let appsRow = app.buttons["console-browse-apps"]
        scrollToElement(appsRow, in: app)
        tapWhenHittable(appsRow, timeout: 5)
        let search = app.searchFields["console-apps-search"]
        tapWhenHittable(search, timeout: 5)
        search.typeText("Safari")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Safari")).firstMatch.waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)
        XCTAssertTrue(waitForDisappearance(search, timeout: 5))

        // Open URL sheet rejects invalid URL
        let openURL = app.buttons["console-open-url"]
        scrollToElement(openURL, in: app)
        tapWhenHittable(openURL, timeout: 5)
        let urlField = app.textFields["console-open-url-field"]
        tapWhenHittable(urlField, timeout: 5)
        urlField.typeText("javascript:alert(1)")
        tapWhenHittable(app.buttons["console-sheet-submit"], timeout: 5)
        let errorText = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "not allowed")).firstMatch
        XCTAssertTrue(errorText.waitForExistence(timeout: 5), "Blocked URL schemes must show a validation error")
        let close = app.buttons["Close"].firstMatch
        tapWhenHittable(close, timeout: 5)
        XCTAssertTrue(waitForDisappearance(close, timeout: 5))

        // Respring asks for confirmation naming the device
        let respring = app.buttons["console-respring"]
        scrollToElement(respring, in: app)
        tapWhenHittable(respring, timeout: 5)
        let cancel = app.buttons["Cancel"].firstMatch
        tapWhenHittable(cancel, timeout: 5, "Respring must show a confirmation dialog")
        XCTAssertTrue(waitForDisappearance(cancel, timeout: 5))
    }

    private func scrollToElement(_ element: XCUIElement, in app: XCUIApplication) {
        var attempts = 0
        while (!element.exists || !element.isHittable) && attempts < 8 {
            app.swipeUp()
            attempts += 1
        }
    }
}
