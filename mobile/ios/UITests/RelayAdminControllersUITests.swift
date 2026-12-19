import XCTest

/// Controllers administration on the in-memory demo relay: real taps through
/// the list, detail, confirmations, the pairing form and code, and the
/// permissions editor. Device-owner prompts are answered by the demo stub.
final class RelayAdminControllersUITests: RctlUITestCase {
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        launchApp(["--rctl-appearance=warm", "--rctl-demo", "--rctl-route=relay-admin",
                   "--rctl-admin-section=controllers", "--rctl-device-auth=allow"] + extra)
    }

    func testListMarksThisPhoneAndSwitchesToRevoked() {
        let app = launch()
        let mine = app.buttons["admin-controller-ctl_demo_this"]
        XCTAssertTrue(waitForHittable(mine, timeout: 10), "Authorized controllers are listed")
        XCTAssertTrue((mine.value as? String ?? "").contains("This iPhone"), "This phone's own row says so")
        XCTAssertTrue(app.buttons["admin-controller-ctl_demo_field"].exists)
        XCTAssertFalse(app.buttons["admin-controller-ctl_demo_lost"].exists, "Revoked controllers wait under Revoked")

        tapWhenHittable(app.buttons["Revoked 1"], timeout: 5)
        let lost = app.buttons["admin-controller-ctl_demo_lost"]
        XCTAssertTrue(waitForHittable(lost, timeout: 5))
        XCTAssertTrue(app.buttons["admin-controllers-clear-history"].exists, "Revoked history can be cleared")

        lost.tap()
        XCTAssertTrue(app.buttons["admin-controller-action-delete"].waitForExistence(timeout: 5), "A revoked record offers only deletion")
        XCTAssertFalse(app.buttons["admin-controller-action-revoke"].exists)
    }

    func testRevokingAControllerAsksFirstAndMovesItToRevoked() {
        let app = launch()
        let field = app.buttons["admin-controller-ctl_demo_field"]
        tapWhenHittable(field, timeout: 10)

        let revoke = app.buttons["admin-controller-action-revoke"]
        scrollAndTap(revoke, in: app, timeout: 5)
        XCTAssertTrue(app.staticTexts["Revoke controller access?"].waitForExistence(timeout: 5), "Revocation is confirmed first")
        let confirmRevoke = app.buttons["Revoke access"].firstMatch
        tapWhenHittable(confirmRevoke, timeout: 5)

        XCTAssertTrue(app.buttons["admin-controller-action-delete"].waitForExistence(timeout: 5),
                      "Once revoked, the record offers deletion instead")
        // The confirmation toast (spoken, not an element) covers the top bar for four seconds.
        Thread.sleep(forTimeInterval: 4.8)
        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)
        XCTAssertTrue(app.buttons["Revoked 2"].waitForExistence(timeout: 5), "The list counts the newly revoked controller")
    }

    func testThisPhoneIsDisconnectedThroughItsOwnFlow() {
        let app = launch()
        let mine = app.buttons["admin-controller-ctl_demo_this"]
        tapWhenHittable(mine, timeout: 10)
        XCTAssertTrue(app.buttons["admin-controller-action-disconnect"].waitForExistence(timeout: 5),
                      "This phone's record offers its own disconnect")
        XCTAssertFalse(app.buttons["admin-controller-action-revoke"].exists, "The admin revoke route is never offered for this phone")
    }

    func testPairingCodeIsCreatedAndClosed() {
        let app = launch()
        let pair = app.buttons["admin-pair-controller"]
        tapWhenHittable(pair, timeout: 10)

        XCTAssertTrue(app.textFields["admin-pairing-name"].waitForExistence(timeout: 5))
        scrollAndTap(app.buttons["Owner"], in: app, timeout: 5)
        let ownerNote = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ OR label == %@", "admin-pairing-owner-note",
                        "Owner access includes terminal, updates, and destructive system actions.")
        ).firstMatch
        XCTAssertTrue(ownerNote.waitForExistence(timeout: 5), "Owner access explains what it includes")
        scrollAndTap(app.buttons["admin-pairing-scope-terminal"], in: app, timeout: 5)
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "selected == true"), on: app.buttons["Custom"], timeout: 5),
                      "Changing a permission makes the selection custom")

        scrollAndTap(app.buttons["admin-pairing-create"], in: app, timeout: 5)
        let qr = app.descendants(matching: .any)["admin-pairing-qr"].firstMatch
        XCTAssertTrue(qr.waitForExistence(timeout: 5), "The code is shown after the owner confirmed")
        XCTAssertTrue(app.buttons["admin-pairing-copy"].isEnabled)

        scrollAndTap(app.buttons["admin-pairing-done"], in: app, timeout: 5)
        XCTAssertTrue(pair.waitForExistence(timeout: 5), "Done closes the code and returns to Controllers")
    }

    func testClaimedCodeShowsTheNewController() {
        let app = launch(["--rctl-demo-pairing=claim"])
        let pair = app.buttons["admin-pair-controller"]
        tapWhenHittable(pair, timeout: 10)
        let create = app.buttons["admin-pairing-create"]
        scrollAndTap(create, in: app, timeout: 5)
        let paired = app.descendants(matching: .any)["admin-pairing-paired"]
        XCTAssertTrue(paired.waitForExistence(timeout: 15), "A claimed code turns into a confirmation")
        scrollAndTap(app.buttons["admin-pairing-done"], in: app, timeout: 5)
        XCTAssertTrue(app.buttons["Authorized 4"].waitForExistence(timeout: 5), "The new controller is listed")
    }

    func testPermissionsAreSavedWithTheirRevision() {
        let app = launch()
        let field = app.buttons["admin-controller-ctl_demo_field"]
        tapWhenHittable(field, timeout: 10)
        let permissions = app.buttons["admin-controller-action-permissions"]
        scrollAndTap(permissions, in: app, timeout: 5)

        let save = app.buttons["admin-permissions-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled, "Nothing to save before a change")
        scrollAndTap(app.buttons["admin-permission-terminal"], in: app, timeout: 5)
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "isEnabled == true"), on: save, timeout: 5))
        scrollAndTap(save, in: app, timeout: 5)
        XCTAssertTrue(permissions.waitForExistence(timeout: 5), "Saving returns to the controller")
    }
}
