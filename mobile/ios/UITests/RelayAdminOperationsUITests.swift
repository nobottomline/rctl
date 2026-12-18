import XCTest

/// End-to-end UI tests for Relay Administration Operations: Sessions, Activity
/// and Updates against the in-memory demo relay (`--rctl-demo`).
final class RelayAdminOperationsUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testSessionsDetailRecentGuardAndSignOutAll() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--rctl-appearance=warm",
            "--rctl-demo",
            "--rctl-route=relay-admin",
            "--rctl-admin-section=sessions",
            "--rctl-device-auth=allow",
        ]
        app.launch()

        let laptopRow = app.buttons["admin-session-sess_demo_laptop"]
        let tabletRow = app.buttons["admin-session-sess_demo_tablet"]
        XCTAssertTrue(laptopRow.waitForExistence(timeout: 10), "Sessions list shows demo browser sessions")
        XCTAssertTrue(tabletRow.exists)

        // Recent session detail explains the 10-minute guard and disables sign-out.
        tabletRow.tap()
        let recentNote = app.otherElements["admin-session-recent-note"].exists
            ? app.otherElements["admin-session-recent-note"]
            : app.staticTexts["admin-session-recent-note"]
        XCTAssertTrue(recentNote.waitForExistence(timeout: 5), "Recent sign-in note appears on session detail")
        let detailSignOut = app.buttons["admin-session-sign-out"]
        XCTAssertTrue(detailSignOut.exists)
        XCTAssertFalse(detailSignOut.isEnabled, "Recent browser session cannot be signed out from a controller")

        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(laptopRow.waitForExistence(timeout: 5))

        // Top-bar "Sign out all" confirms and revokes non-recent sessions while keeping the recent one.
        let signOutAll = app.buttons["admin-sessions-sign-out-all"]
        XCTAssertTrue(signOutAll.waitForExistence(timeout: 5))
        signOutAll.tap()

        XCTAssertTrue(app.staticTexts["Sign out all browser sessions?"].waitForExistence(timeout: 5))
        let confirmSignOutAll = app.buttons.matching(
            NSPredicate(format: "label == %@ AND identifier != %@", "Sign out all", "admin-sessions-sign-out-all")
        ).firstMatch
        XCTAssertTrue(confirmSignOutAll.waitForExistence(timeout: 5))
        confirmSignOutAll.tap()

        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: laptopRow)
        wait(for: [gone], timeout: 10)
        XCTAssertTrue(tabletRow.exists, "Recent sign-in stays active after Sign out all")
    }

    @MainActor
    func testActivityFilterDetailSheetAndClear() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--rctl-appearance=warm",
            "--rctl-demo",
            "--rctl-route=relay-admin",
            "--rctl-admin-section=activity",
            "--rctl-device-auth=allow",
        ]
        app.launch()

        let list = app.collectionViews["admin-activity-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        let firstCell = list.cells.firstMatch
        XCTAssertTrue(firstCell.waitForExistence(timeout: 10), "Activity feed loads events")

        // Tapping a row opens the Event Detail sheet.
        firstCell.tap()
        let closeButton = app.buttons["admin-activity-detail-close"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 5), "Event detail sheet opens")
        closeButton.tap()
        XCTAssertTrue(list.waitForExistence(timeout: 5))

        // Local search filters loaded events and exposes Clear + Load older events.
        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
        searchField.tap()
        searchField.typeText("dev-studio")

        let clearChip = app.buttons["admin-activity-filter-clear"]
        XCTAssertTrue(clearChip.waitForExistence(timeout: 5), "Clear appears while filters are active")
        let statusText = app.staticTexts["admin-activity-status"]
        XCTAssertTrue(statusText.waitForExistence(timeout: 5))
        XCTAssertTrue(statusText.label.contains("Showing "), "Got \(statusText.label)")

        clearChip.tap()
        let clearGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: clearChip)
        wait(for: [clearGone], timeout: 5)
    }

    @MainActor
    func testUpdatesAutomaticToggleAndRelayInstallConfirmation() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--rctl-appearance=console",
            "--rctl-demo",
            "--rctl-route=relay-admin",
            "--rctl-admin-section=updates",
            "--rctl-device-auth=allow",
        ]
        app.launch()

        let installButton = app.buttons["admin-updates-install"]
        XCTAssertTrue(installButton.waitForExistence(timeout: 10), "Updates screen loads relay status")
        XCTAssertTrue(app.buttons["admin-updates-release-notes"].exists)

        // Enabling automatic updates confirms first (device-owner auth is stubbed to allow).
        let autoToggle = app.buttons["admin-updates-automatic-toggle"]
        XCTAssertTrue(autoToggle.waitForExistence(timeout: 5))
        XCTAssertEqual(autoToggle.value as? String, "Off")
        autoToggle.tap()

        XCTAssertTrue(app.staticTexts["Enable automatic relay updates?"].waitForExistence(timeout: 5))
        app.buttons["Enable"].firstMatch.tap()

        let enabled = expectation(for: NSPredicate(format: "value == 'On'"), evaluatedWith: autoToggle)
        wait(for: [enabled], timeout: 10)

        // Disabling automatic updates applies immediately without confirmation.
        autoToggle.tap()
        let disabled = expectation(for: NSPredicate(format: "value == 'Off'"), evaluatedWith: autoToggle)
        wait(for: [disabled], timeout: 10)

        // Starting a relay update confirms naming the target version and runs install.
        installButton.tap()
        XCTAssertTrue(app.staticTexts["Update relay to 1.5.0?"].waitForExistence(timeout: 5))
        app.buttons["Install update"].firstMatch.tap()

        let busyDisabled = expectation(for: NSPredicate(format: "isEnabled == false"), evaluatedWith: installButton)
        wait(for: [busyDisabled], timeout: 10)
    }
}
