import XCTest

/// End-to-end Enrollment flows against the in-memory demo relay:
/// listing, pairing a device (token-only reveal + copy), revoking an active
/// token with confirmation, and clearing token history with confirmation.
final class RelayAdminEnrollmentUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testCreateTokenRevokeActiveAndClearHistory() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--rctl-appearance=warm",
            "--rctl-demo",
            "--rctl-route=relay-admin",
            "--rctl-admin-section=enrollment",
            "--rctl-device-auth=allow",
        ]
        app.launch()

        // Active segment loads demo tokens.
        let hallToken = app.buttons["admin-enrollment-enr_demo_hall"]
        XCTAssertTrue(hallToken.waitForExistence(timeout: 10), "Active enrollment tokens load")
        XCTAssertTrue(app.buttons["admin-enrollment-enr_demo_spare"].exists)

        // Open Pair a device, fill name, pick lifetime and jailbreak, create token.
        let pairButton = app.buttons["admin-enrollment-pair"]
        XCTAssertTrue(pairButton.exists)
        pairButton.tap()

        let nameField = app.textFields["admin-enrollment-device-name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5), "Pair a device form opens")
        nameField.tap()
        nameField.typeText("Bench iPad")

        let lifetimeRow = app.buttons["admin-enrollment-lifetime-row"]
        XCTAssertTrue(lifetimeRow.exists)
        lifetimeRow.tap()
        let sevenDays = app.buttons["7 days"].firstMatch
        XCTAssertTrue(sevenDays.waitForExistence(timeout: 3))
        sevenDays.tap()

        let architectureRow = app.buttons["admin-enrollment-architecture-row"]
        XCTAssertTrue(architectureRow.waitForExistence(timeout: 5), "Jailbreak selector appears when packages are available")
        architectureRow.tap()
        let rootless = app.buttons["Rootless (Dopamine)"].firstMatch
        XCTAssertTrue(rootless.waitForExistence(timeout: 3))
        rootless.tap()

        let tokenOnlyButton = app.buttons["admin-enrollment-token-only"]
        XCTAssertTrue(tokenOnlyButton.waitForExistence(timeout: 3))
        tokenOnlyButton.tap()

        // Token reveal screen shows relay.env, copies config, and Done returns without revoking.
        let envView = app.textViews["admin-enrollment-token-env"]
        XCTAssertTrue(envView.waitForExistence(timeout: 5), "Token reveal screen opens")
        let envText = envView.value as? String ?? ""
        XCTAssertTrue(envText.contains("RELAY_URL="))
        XCTAssertTrue(envText.contains("ENROLL_TOKEN="))

        let copyButton = app.buttons["admin-enrollment-token-copy"]
        XCTAssertTrue(copyButton.exists)
        copyButton.tap()
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 3))

        app.buttons["admin-enrollment-token-done"].tap()
        XCTAssertTrue(hallToken.waitForExistence(timeout: 5), "Done returns to Enrollment")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "Bench iPad")).firstMatch.waitForExistence(timeout: 5),
                      "Newly created token stays active after closing reveal")

        // Revoke an active token with confirmation naming the token.
        hallToken.tap()
        let revokeMenuItem = app.buttons["Revoke token"].firstMatch
        XCTAssertTrue(revokeMenuItem.waitForExistence(timeout: 3))
        revokeMenuItem.tap()

        XCTAssertTrue(app.staticTexts["Revoke enrollment token?"].waitForExistence(timeout: 3))
        app.buttons["Revoke token"].firstMatch.tap()
        XCTAssertTrue(hallToken.waitForNonExistence(timeout: 5), "Revoked token leaves Active")

        // Switch to History and clear history with confirmation.
        // The segment's title carries its count ("History 2").
        let historySegment = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "History ")).firstMatch
        XCTAssertTrue(historySegment.exists)
        historySegment.tap()

        let clearHistory = app.buttons["admin-enrollment-clear-history"]
        XCTAssertTrue(clearHistory.waitForExistence(timeout: 5), "History shows Clear history action")
        XCTAssertTrue(app.staticTexts["admin-enrollment-footnote"].exists, "History shows retention footnote")
        clearHistory.tap()

        XCTAssertTrue(app.staticTexts["Clear token history?"].waitForExistence(timeout: 3))
        app.buttons["Clear history"].firstMatch.tap()

        XCTAssertTrue(app.staticTexts["No token history"].waitForExistence(timeout: 5),
                      "Clearing history leaves History empty while active tokens remain")
    }
}
