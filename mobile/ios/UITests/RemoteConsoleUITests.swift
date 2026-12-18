import XCTest

final class RemoteConsoleUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launchConsole() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-tool=console",
        ]
        app.launch()
        return app
    }

    @MainActor
    func testConsoleLoadsDeviceInfoRunsDiagnosticsBrowsesAppsValidatesURLAndConfirmsRespring() {
        let app = launchConsole()

        // Device info loaded
        let runDiag = app.buttons["console-diagnostics-run"]
        XCTAssertTrue(runDiag.waitForExistence(timeout: 10), "Console should open from demo launch argument")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS %@", "14.8")).firstMatch.waitForExistence(timeout: 5))

        // Run diagnostics on demand
        runDiag.tap()
        XCTAssertTrue(app.staticTexts["Performance"].waitForExistence(timeout: 5), "Diagnostics categories should appear after tapping Run")

        // Open Applications list and search
        let appsRow = app.buttons["console-browse-apps"]
        scrollToElement(appsRow, in: app)
        appsRow.tap()
        let search = app.searchFields["console-apps-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Safari")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Safari")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Back"].firstMatch.tap()

        // Open URL sheet rejects invalid URL
        let openURL = app.buttons["console-open-url"]
        scrollToElement(openURL, in: app)
        openURL.tap()
        let urlField = app.textFields["console-open-url-field"]
        XCTAssertTrue(urlField.waitForExistence(timeout: 5))
        urlField.tap()
        urlField.typeText("javascript:alert(1)")
        app.buttons["console-sheet-submit"].tap()
        let errorText = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "not allowed")).firstMatch
        XCTAssertTrue(errorText.waitForExistence(timeout: 5), "Blocked URL schemes must show a validation error")
        app.buttons["Close"].firstMatch.tap()

        // Respring asks for confirmation naming the device
        let respring = app.buttons["console-respring"]
        scrollToElement(respring, in: app)
        respring.tap()
        XCTAssertTrue(app.buttons["Cancel"].firstMatch.waitForExistence(timeout: 5), "Respring must show a confirmation dialog")
        app.buttons["Cancel"].firstMatch.tap()
    }

    @MainActor
    private func scrollToElement(_ element: XCUIElement, in app: XCUIApplication) {
        var attempts = 0
        while (!element.exists || !element.isHittable) && attempts < 8 {
            app.swipeUp()
            attempts += 1
        }
    }
}
