import XCTest

/// End-to-end Enrollment flows against the in-memory demo relay:
/// listing, pairing a device (token-only reveal + copy), revoking an active
/// token with confirmation, and clearing token history with confirmation.
final class RelayAdminEnrollmentUITests: RctlUITestCase {
    func testCreateTokenRevokeActiveAndClearHistory() {
        let app = launchApp([
            "--rctl-appearance=warm",
            "--rctl-demo",
            "--rctl-route=relay-admin",
            "--rctl-admin-section=enrollment",
            "--rctl-device-auth=allow",
        ])

        // Active segment loads demo tokens.
        let hallToken = app.buttons["admin-enrollment-enr_demo_hall"]
        XCTAssertTrue(waitForHittable(hallToken, timeout: 10), "Active enrollment tokens load")
        XCTAssertTrue(app.buttons["admin-enrollment-enr_demo_spare"].exists)

        // Open Pair a device, fill name, pick lifetime and jailbreak, create token.
        let pairButton = app.buttons["admin-enrollment-pair"]
        tapWhenHittable(pairButton, timeout: 5)

        let nameField = app.textFields["admin-enrollment-device-name"]
        tapWhenHittable(nameField, timeout: 5, "Pair a device form opens")
        nameField.typeText("Bench iPad")

        let lifetimeRow = app.buttons["admin-enrollment-lifetime-row"]
        scrollAndTap(lifetimeRow, in: app, timeout: 5)
        let sevenDays = app.buttons["7 days"].firstMatch
        tapWhenHittable(sevenDays, timeout: 5)

        let architectureRow = app.buttons["admin-enrollment-architecture-row"]
        scrollAndTap(architectureRow, in: app, timeout: 5, "Jailbreak selector appears when packages are available")
        let rootless = app.buttons["Rootless (Dopamine)"].firstMatch
        tapWhenHittable(rootless, timeout: 5)

        let tokenOnlyButton = app.buttons["admin-enrollment-token-only"]
        scrollAndTap(tokenOnlyButton, in: app, timeout: 5)

        // Token reveal screen shows relay.env, copies config, and Done returns without revoking.
        let envView = app.textViews["admin-enrollment-token-env"]
        XCTAssertTrue(envView.waitForExistence(timeout: 5), "Token reveal screen opens")
        let envText = envView.value as? String ?? ""
        XCTAssertTrue(envText.contains("RELAY_URL="))
        XCTAssertTrue(envText.contains("ENROLL_TOKEN="))

        let copyButton = app.buttons["admin-enrollment-token-copy"]
        scrollAndTap(copyButton, in: app, timeout: 5)
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 5))

        scrollAndTap(app.buttons["admin-enrollment-token-done"], in: app, timeout: 5)
        XCTAssertTrue(waitForHittable(hallToken, timeout: 5), "Done returns to Enrollment")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "Bench iPad")).firstMatch.waitForExistence(timeout: 5),
                      "Newly created token stays active after closing reveal")

        // Revoke an active token with confirmation naming the token.
        hallToken.tap()
        let revokeMenuItem = app.buttons["Revoke token"].firstMatch
        tapWhenHittable(revokeMenuItem, timeout: 5)

        XCTAssertTrue(app.staticTexts["Revoke enrollment token?"].waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Revoke token"].firstMatch, timeout: 5)
        XCTAssertTrue(waitForDisappearance(hallToken, timeout: 5), "Revoked token leaves Active")

        // Switch to History and clear history with confirmation.
        // The segment's title carries its count ("History 2").
        let historySegment = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "History ")).firstMatch
        tapWhenHittable(historySegment, timeout: 5)

        let clearHistory = app.buttons["admin-enrollment-clear-history"]
        XCTAssertTrue(waitForHittable(clearHistory, timeout: 5), "History shows Clear history action")
        XCTAssertTrue(app.staticTexts["admin-enrollment-footnote"].exists, "History shows retention footnote")
        clearHistory.tap()

        XCTAssertTrue(app.staticTexts["Clear token history?"].waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Clear history"].firstMatch, timeout: 5)

        XCTAssertTrue(app.staticTexts["No token history"].waitForExistence(timeout: 5),
                      "Clearing history leaves History empty while active tokens remain")
    }
}
