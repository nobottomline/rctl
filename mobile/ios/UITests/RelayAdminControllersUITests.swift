import XCTest

/// Controllers administration on the in-memory demo relay: real taps through
/// the list, detail, confirmations, the pairing form and code, and the
/// permissions editor. Device-owner prompts are answered by the demo stub.
final class RelayAdminControllersUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-appearance=warm", "--rctl-demo", "--rctl-route=relay-admin",
                               "--rctl-admin-section=controllers", "--rctl-device-auth=allow"] + extra
        app.launch()
        return app
    }

    @MainActor
    func testListMarksThisPhoneAndSwitchesToRevoked() {
        let app = launch()
        let mine = app.buttons["admin-controller-ctl_demo_this"]
        XCTAssertTrue(mine.waitForExistence(timeout: 10), "Authorized controllers are listed")
        XCTAssertTrue((mine.value as? String ?? "").contains("This iPhone"), "This phone's own row says so")
        XCTAssertTrue(app.buttons["admin-controller-ctl_demo_field"].exists)
        XCTAssertFalse(app.buttons["admin-controller-ctl_demo_lost"].exists, "Revoked controllers wait under Revoked")

        app.buttons["Revoked 1"].tap()
        let lost = app.buttons["admin-controller-ctl_demo_lost"]
        XCTAssertTrue(lost.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["admin-controllers-clear-history"].exists, "Revoked history can be cleared")

        lost.tap()
        XCTAssertTrue(app.buttons["admin-controller-action-delete"].waitForExistence(timeout: 5), "A revoked record offers only deletion")
        XCTAssertFalse(app.buttons["admin-controller-action-revoke"].exists)
    }

    @MainActor
    func testRevokingAControllerAsksFirstAndMovesItToRevoked() {
        let app = launch()
        let field = app.buttons["admin-controller-ctl_demo_field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()

        let revoke = app.buttons["admin-controller-action-revoke"]
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        revoke.tap()
        XCTAssertTrue(app.staticTexts["Revoke controller access?"].waitForExistence(timeout: 5), "Revocation is confirmed first")
        app.buttons["Revoke access"].firstMatch.tap()

        XCTAssertTrue(app.buttons["admin-controller-action-delete"].waitForExistence(timeout: 5),
                      "Once revoked, the record offers deletion instead")
        // The confirmation toast (spoken, not an element) covers the top bar for four seconds.
        Thread.sleep(forTimeInterval: 4.8)
        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Revoked 2"].waitForExistence(timeout: 5), "The list counts the newly revoked controller")
    }

    @MainActor
    func testThisPhoneIsDisconnectedThroughItsOwnFlow() {
        let app = launch()
        let mine = app.buttons["admin-controller-ctl_demo_this"]
        XCTAssertTrue(mine.waitForExistence(timeout: 10))
        mine.tap()
        XCTAssertTrue(app.buttons["admin-controller-action-disconnect"].waitForExistence(timeout: 5),
                      "This phone's record offers its own disconnect")
        XCTAssertFalse(app.buttons["admin-controller-action-revoke"].exists, "The admin revoke route is never offered for this phone")
    }

    @MainActor
    func testPairingCodeIsCreatedAndClosed() {
        let app = launch()
        let pair = app.buttons["admin-pair-controller"]
        XCTAssertTrue(pair.waitForExistence(timeout: 10))
        pair.tap()

        XCTAssertTrue(app.textFields["admin-pairing-name"].waitForExistence(timeout: 5))
        app.buttons["Owner"].tap()
        XCTAssertTrue(app.otherElements["admin-pairing-owner-note"].waitForExistence(timeout: 3)
            || app.staticTexts[ "Owner access includes terminal, updates, and destructive system actions."].exists,
                      "Owner access explains what it includes")
        app.buttons["admin-pairing-scope-terminal"].tap()
        XCTAssertTrue(app.buttons["Custom"].isSelected, "Changing a permission makes the selection custom")

        app.buttons["admin-pairing-create"].tap()
        let qr = app.otherElements["admin-pairing-qr"].firstMatch
        XCTAssertTrue(qr.waitForExistence(timeout: 5) || app.images["admin-pairing-qr"].exists, "The code is shown after the owner confirmed")
        XCTAssertTrue(app.buttons["admin-pairing-copy"].isEnabled)

        app.buttons["admin-pairing-done"].tap()
        XCTAssertTrue(pair.waitForExistence(timeout: 5), "Done closes the code and returns to Controllers")
    }

    @MainActor
    func testClaimedCodeShowsTheNewController() {
        let app = launch(["--rctl-demo-pairing=claim"])
        let pair = app.buttons["admin-pair-controller"]
        XCTAssertTrue(pair.waitForExistence(timeout: 10))
        pair.tap()
        let create = app.buttons["admin-pairing-create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        let paired = app.descendants(matching: .any)["admin-pairing-paired"]
        XCTAssertTrue(paired.waitForExistence(timeout: 15), "A claimed code turns into a confirmation")
        app.buttons["admin-pairing-done"].tap()
        XCTAssertTrue(app.buttons["Authorized 4"].waitForExistence(timeout: 5), "The new controller is listed")
    }

    @MainActor
    func testPermissionsAreSavedWithTheirRevision() {
        let app = launch()
        let field = app.buttons["admin-controller-ctl_demo_field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let permissions = app.buttons["admin-controller-action-permissions"]
        XCTAssertTrue(permissions.waitForExistence(timeout: 5))
        permissions.tap()

        let save = app.buttons["admin-permissions-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled, "Nothing to save before a change")
        app.buttons["admin-permission-terminal"].tap()
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(permissions.waitForExistence(timeout: 5), "Saving returns to the controller")
    }
}
