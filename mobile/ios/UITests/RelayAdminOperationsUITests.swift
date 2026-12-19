import XCTest

/// End-to-end UI tests for Relay Administration Operations: Sessions, Activity
/// and Updates against the in-memory demo relay (`--rctl-demo`).
final class RelayAdminOperationsUITests: RctlUITestCase {
    func testSessionsDetailRecentGuardAndSignOutAll() {
        let app = launchApp([
            "--rctl-appearance=warm",
            "--rctl-demo",
            "--rctl-route=relay-admin",
            "--rctl-admin-section=sessions",
            "--rctl-device-auth=allow",
        ])

        let laptopRow = app.buttons["admin-session-sess_demo_laptop"]
        let tabletRow = app.buttons["admin-session-sess_demo_tablet"]
        XCTAssertTrue(laptopRow.waitForExistence(timeout: 10), "Sessions list shows demo browser sessions")
        XCTAssertTrue(waitForHittable(tabletRow, timeout: 5))

        // Recent session detail explains the 10-minute guard and disables sign-out.
        tabletRow.tap()
        let recentNote = app.descendants(matching: .any)["admin-session-recent-note"].firstMatch
        XCTAssertTrue(recentNote.waitForExistence(timeout: 5), "Recent sign-in note appears on session detail")
        let detailSignOut = app.buttons["admin-session-sign-out"]
        XCTAssertTrue(detailSignOut.waitForExistence(timeout: 5))
        XCTAssertFalse(detailSignOut.isEnabled, "Recent browser session cannot be signed out from a controller")

        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)
        XCTAssertTrue(laptopRow.waitForExistence(timeout: 5))

        // Top-bar "Sign out all" confirms and revokes non-recent sessions while keeping the recent one.
        let signOutAll = app.buttons["admin-sessions-sign-out-all"]
        tapWhenHittable(signOutAll, timeout: 5)

        XCTAssertTrue(app.staticTexts["Sign out all browser sessions?"].waitForExistence(timeout: 5))
        let confirmSignOutAll = app.buttons.matching(
            NSPredicate(format: "label == %@ AND identifier != %@", "Sign out all", "admin-sessions-sign-out-all")
        ).firstMatch
        tapWhenHittable(confirmSignOutAll, timeout: 5)

        XCTAssertTrue(waitForDisappearance(laptopRow, timeout: 10))
        XCTAssertTrue(tabletRow.exists, "Recent sign-in stays active after Sign out all")
    }

    func testActivityFilterDetailSheetAndClear() {
        let app = launchApp([
            "--rctl-appearance=warm",
            "--rctl-demo",
            "--rctl-route=relay-admin",
            "--rctl-admin-section=activity",
            "--rctl-device-auth=allow",
        ])

        let list = app.collectionViews["admin-activity-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        let firstCell = list.cells.firstMatch
        tapWhenHittable(firstCell, timeout: 10, "Activity feed loads events")

        // Tapping a row opens the Event Detail sheet.
        let closeButton = app.buttons["admin-activity-detail-close"]
        tapWhenHittable(closeButton, timeout: 5, "Event detail sheet opens")
        XCTAssertTrue(waitForDisappearance(closeButton, timeout: 5))
        XCTAssertTrue(list.waitForExistence(timeout: 5))

        // Local search filters loaded events and exposes Clear + Load older events.
        let searchField = app.searchFields.firstMatch
        tapWhenHittable(searchField, timeout: 5)
        searchField.typeText("dev-studio")

        let clearChip = app.buttons["admin-activity-filter-clear"]
        XCTAssertTrue(waitForHittable(clearChip, timeout: 5), "Clear appears while filters are active")
        let statusText = app.staticTexts["admin-activity-status"]
        XCTAssertTrue(statusText.waitForExistence(timeout: 5))
        XCTAssertTrue(statusText.label.contains("Showing "), "Got \(statusText.label)")

        clearChip.tap()
        XCTAssertTrue(waitForDisappearance(clearChip, timeout: 5))
    }

    func testUpdatesAutomaticToggleAndRelayInstallConfirmation() {
        let app = launchApp([
            "--rctl-appearance=console",
            "--rctl-demo",
            "--rctl-route=relay-admin",
            "--rctl-admin-section=updates",
            "--rctl-device-auth=allow",
        ])

        let installButton = app.buttons["admin-updates-install"]
        XCTAssertTrue(installButton.waitForExistence(timeout: 10), "Updates screen loads relay status")
        XCTAssertTrue(app.buttons["admin-updates-release-notes"].exists)

        // Enabling automatic updates confirms first (device-owner auth is stubbed to allow).
        let autoToggle = app.buttons["admin-updates-automatic-toggle"]
        XCTAssertTrue(autoToggle.waitForExistence(timeout: 5))
        XCTAssertEqual(autoToggle.value as? String, "Off")
        scrollAndTap(autoToggle, in: app, timeout: 5)

        XCTAssertTrue(app.staticTexts["Enable automatic relay updates?"].waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Enable"].firstMatch, timeout: 5)

        XCTAssertTrue(waitForPredicate(NSPredicate(format: "value == 'On'"), on: autoToggle, timeout: 10))

        // Disabling automatic updates applies immediately without confirmation.
        scrollAndTap(autoToggle, in: app, timeout: 5)
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "value == 'Off'"), on: autoToggle, timeout: 10))

        // Starting a relay update confirms naming the target version and runs install.
        scrollAndTap(installButton, in: app, timeout: 5)
        XCTAssertTrue(app.staticTexts["Update relay to 1.5.0?"].waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Install update"].firstMatch, timeout: 5)

        XCTAssertTrue(waitForPredicate(NSPredicate(format: "isEnabled == false"), on: installButton, timeout: 10))
    }
}
