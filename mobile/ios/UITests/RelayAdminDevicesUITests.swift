import XCTest

/// Relay device administration on the in-memory demo relay, driven through
/// real long presses, taps and dialogs. Device-owner prompts answer "allow".
final class RelayAdminDevicesUITests: RctlUITestCase {
    private func launchDevices(appearance: String = "warm") -> XCUIApplication {
        launchApp(["--rctl-appearance=\(appearance)", "--rctl-demo", "--rctl-route=relay-admin",
                   "--rctl-admin-section=devices", "--rctl-device-auth=allow"])
    }

    private func toast(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication, attempts: Int = 6) {
        var remaining = attempts
        while !element.isHittable, remaining > 0 {
            app.swipeUp(velocity: .slow)
            remaining -= 1
        }
    }

    func testApprovingAPendingDeviceFromItsMenuConfirmsFirst() {
        let app = launchDevices()
        let row = app.buttons["admin-device-dev-hall"]
        XCTAssertTrue(waitForHittable(row, timeout: 10), "Pending devices are listed")
        XCTAssertTrue(app.descendants(matching: .any)["admin-devices-banner-pending"].exists,
                      "Pending approvals are announced above the list")
        XCTAssertTrue((row.value as? String ?? "").contains("Pending"), "The status is spoken, not only colored")

        row.press(forDuration: 1.0)
        let approve = app.buttons["Approve device"].firstMatch
        XCTAssertTrue(waitForHittable(approve, timeout: 5), "The row menu offers approval for a pending device")
        XCTAssertFalse(app.buttons["Revoke access"].exists, "Revoking applies only to approved devices")
        approve.tap()

        XCTAssertTrue(app.staticTexts["Approve device?"].waitForExistence(timeout: 5), "Approval asks for confirmation")
        let cancel = app.buttons["Cancel"].firstMatch
        tapWhenHittable(cancel, timeout: 5)
        XCTAssertTrue(waitForDisappearance(cancel, timeout: 5))
        XCTAssertTrue((row.value as? String ?? "").contains("Pending"), "Cancel leaves the device pending")

        XCTAssertTrue(waitForHittable(row, timeout: 5))
        row.press(forDuration: 1.0)
        tapWhenHittable(app.buttons["Approve device"].firstMatch, timeout: 5)
        XCTAssertTrue(app.staticTexts["Approve device?"].waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Approve device"].firstMatch, timeout: 5)

        XCTAssertTrue(toast(app, containing: "Hall iPad approved").waitForExistence(timeout: 5), "Approval confirms with a toast")
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "value CONTAINS 'Online'"), on: row, timeout: 8))
    }

    func testDetailStartsAnUpdateAndTracksIt() {
        let app = launchDevices()
        let row = app.buttons["admin-device-dev-kitchen"]
        XCTAssertTrue(waitForHittable(row, timeout: 10))
        XCTAssertTrue((row.value as? String ?? "").contains("Update available"))
        row.tap()

        XCTAssertTrue(app.staticTexts["Kitchen iPad"].firstMatch.waitForExistence(timeout: 5), "The detail is titled with the device name")
        let update = app.buttons["admin-device-action-update"]
        XCTAssertTrue(update.waitForExistence(timeout: 5), "An update is offered when the relay has a newer release")
        scrollTo(update, in: app)
        tapWhenHittable(update, timeout: 5)

        XCTAssertTrue(app.staticTexts["Update device?"].waitForExistence(timeout: 5), "Starting an update asks first")
        tapWhenHittable(app.buttons["Start update"].firstMatch, timeout: 5)
        XCTAssertTrue(toast(app, containing: "Update started").waitForExistence(timeout: 5))

        let phase = app.descendants(matching: .any)["admin-device-update-phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 10), "The detail shows the running update")
    }

    func testRelayOnlyModeWarnsThenApplies() {
        let app = launchDevices(appearance: "console")
        let row = app.buttons["admin-device-dev-studio"]
        tapWhenHittable(row, timeout: 10)

        let access = app.buttons["admin-device-action-localAccess"]
        XCTAssertTrue(access.waitForExistence(timeout: 5))
        scrollTo(access, in: app)
        tapWhenHittable(access, timeout: 5)

        let relayOnly = app.buttons["admin-local-access-relay-only"]
        XCTAssertTrue(waitForHittable(relayOnly, timeout: 5), "The sheet offers both modes")
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "selected == true"), on: app.buttons["admin-local-access-lan"], timeout: 5),
                      "The current mode starts selected")
        relayOnly.tap()
        XCTAssertTrue(app.descendants(matching: .any)["admin-local-access-warning"].waitForExistence(timeout: 5),
                      "Relay only explains what stops working")
        scrollAndTap(app.buttons["admin-local-access-apply"], in: app, timeout: 5)

        XCTAssertTrue(toast(app, containing: "Relay-only mode enabled").waitForExistence(timeout: 8))
        XCTAssertTrue(waitForDisappearance(relayOnly, timeout: 5), "The sheet closes after applying")
    }

    func testDeletingADeviceFromItsDetailReturnsToTheList() {
        let app = launchDevices()
        let row = app.buttons["admin-device-dev-lent"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        scrollTo(row, in: app)
        tapWhenHittable(row, timeout: 5)

        let delete = app.buttons["admin-device-action-delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["admin-device-action-revoke"].exists, "A revoked device cannot be revoked again")
        scrollTo(delete, in: app)
        tapWhenHittable(delete, timeout: 5)

        XCTAssertTrue(app.staticTexts["Delete device?"].waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Delete device"].firstMatch, timeout: 5)
        XCTAssertTrue(toast(app, containing: "Lent iPad deleted").waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["admin-device-dev-hall"].waitForExistence(timeout: 5), "Deleting returns to the list")
        XCTAssertTrue(waitForDisappearance(app.buttons["admin-device-dev-lent"], timeout: 5))
    }
}
