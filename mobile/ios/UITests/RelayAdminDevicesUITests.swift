import XCTest

/// Relay device administration on the in-memory demo relay, driven through
/// real long presses, taps and dialogs. Device-owner prompts answer "allow".
final class RelayAdminDevicesUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launchDevices(appearance: String = "warm") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-appearance=\(appearance)", "--rctl-demo", "--rctl-route=relay-admin",
                               "--rctl-admin-section=devices", "--rctl-device-auth=allow"]
        app.launch()
        return app
    }

    @MainActor
    private func toast(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    @MainActor
    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication, attempts: Int = 6) {
        var remaining = attempts
        while !element.isHittable, remaining > 0 {
            app.swipeUp(velocity: .slow)
            remaining -= 1
        }
    }

    @MainActor
    func testApprovingAPendingDeviceFromItsMenuConfirmsFirst() {
        let app = launchDevices()
        let row = app.buttons["admin-device-dev-hall"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Pending devices are listed")
        XCTAssertTrue(app.descendants(matching: .any)["admin-devices-banner-pending"].exists,
                      "Pending approvals are announced above the list")
        XCTAssertTrue((row.value as? String ?? "").contains("Pending"), "The status is spoken, not only colored")

        row.press(forDuration: 1.0)
        let approve = app.buttons["Approve device"].firstMatch
        XCTAssertTrue(approve.waitForExistence(timeout: 5), "The row menu offers approval for a pending device")
        XCTAssertFalse(app.buttons["Revoke access"].exists, "Revoking applies only to approved devices")
        approve.tap()

        XCTAssertTrue(app.staticTexts["Approve device?"].waitForExistence(timeout: 5), "Approval asks for confirmation")
        let cancel = app.buttons["Cancel"].firstMatch
        cancel.tap()
        XCTAssertTrue((row.value as? String ?? "").contains("Pending"), "Cancel leaves the device pending")

        row.press(forDuration: 1.0)
        app.buttons["Approve device"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Approve device?"].waitForExistence(timeout: 5))
        app.buttons["Approve device"].firstMatch.tap()

        XCTAssertTrue(toast(app, containing: "Hall iPad approved").waitForExistence(timeout: 5), "Approval confirms with a toast")
        let approved = NSPredicate(format: "value CONTAINS 'Online'")
        expectation(for: approved, evaluatedWith: row)
        waitForExpectations(timeout: 8)
    }

    @MainActor
    func testDetailStartsAnUpdateAndTracksIt() {
        let app = launchDevices()
        let row = app.buttons["admin-device-dev-kitchen"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue((row.value as? String ?? "").contains("Update available"))
        row.tap()

        XCTAssertTrue(app.staticTexts["Kitchen iPad"].firstMatch.waitForExistence(timeout: 5), "The detail is titled with the device name")
        let update = app.buttons["admin-device-action-update"]
        XCTAssertTrue(update.waitForExistence(timeout: 5), "An update is offered when the relay has a newer release")
        scrollTo(update, in: app)
        update.tap()

        XCTAssertTrue(app.staticTexts["Update device?"].waitForExistence(timeout: 5), "Starting an update asks first")
        app.buttons["Start update"].firstMatch.tap()
        XCTAssertTrue(toast(app, containing: "Update started").waitForExistence(timeout: 5))

        let phase = app.descendants(matching: .any)["admin-device-update-phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 10), "The detail shows the running update")
    }

    @MainActor
    func testRelayOnlyModeWarnsThenApplies() {
        let app = launchDevices(appearance: "console")
        let row = app.buttons["admin-device-dev-studio"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()

        let access = app.buttons["admin-device-action-localAccess"]
        XCTAssertTrue(access.waitForExistence(timeout: 5))
        scrollTo(access, in: app)
        access.tap()

        let relayOnly = app.buttons["admin-local-access-relay-only"]
        XCTAssertTrue(relayOnly.waitForExistence(timeout: 5), "The sheet offers both modes")
        XCTAssertTrue(app.buttons["admin-local-access-lan"].isSelected, "The current mode starts selected")
        relayOnly.tap()
        XCTAssertTrue(app.descendants(matching: .any)["admin-local-access-warning"].waitForExistence(timeout: 2),
                      "Relay only explains what stops working")
        app.buttons["admin-local-access-apply"].tap()

        XCTAssertTrue(toast(app, containing: "Relay-only mode enabled").waitForExistence(timeout: 8))
        XCTAssertFalse(relayOnly.exists, "The sheet closes after applying")
    }

    @MainActor
    func testDeletingADeviceFromItsDetailReturnsToTheList() {
        let app = launchDevices()
        let row = app.buttons["admin-device-dev-lent"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        scrollTo(row, in: app)
        row.tap()

        let delete = app.buttons["admin-device-action-delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["admin-device-action-revoke"].exists, "A revoked device cannot be revoked again")
        scrollTo(delete, in: app)
        delete.tap()

        XCTAssertTrue(app.staticTexts["Delete device?"].waitForExistence(timeout: 5))
        app.buttons["Delete device"].firstMatch.tap()
        XCTAssertTrue(toast(app, containing: "Lent iPad deleted").waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["admin-device-dev-hall"].waitForExistence(timeout: 5), "Deleting returns to the list")
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: app.buttons["admin-device-dev-lent"])
        waitForExpectations(timeout: 5)
    }
}
