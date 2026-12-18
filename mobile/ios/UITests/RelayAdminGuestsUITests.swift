import XCTest

/// Guest access on the in-memory demo relay with real taps: create a link,
/// copy it, return, then revoke a grant through its confirmation.
final class RelayAdminGuestsUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testCreateALinkThenRevokeAGrant() {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-appearance=warm", "--rctl-demo", "--rctl-route=relay-admin",
                               "--rctl-admin-section=guests", "--rctl-device-auth=allow"]
        app.launch()

        let support = app.buttons["admin-guest-gst_demo_support"]
        XCTAssertTrue(support.waitForExistence(timeout: 10), "The section lists the demo relay's guest grants")

        // Create: expand Input, add Touch, create, and land on the invitation.
        let create = app.buttons["guest-create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        let enabled = NSPredicate(format: "isEnabled == true")
        expectation(for: enabled, evaluatedWith: create)
        waitForExpectations(timeout: 5)
        create.tap()

        let submit = app.buttons["guest-create-submit"]
        XCTAssertTrue(submit.waitForExistence(timeout: 5), "The create form opens")
        let input = app.buttons["guest-category-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        scrollUntilHittable(input, in: app)
        input.tap()
        let touch = app.buttons["guest-permission-input.touch"]
        XCTAssertTrue(touch.waitForExistence(timeout: 5), "Expanding a category shows its permissions in place")
        scrollUntilHittable(touch, in: app)
        touch.tap()
        XCTAssertTrue(app.staticTexts["2 permissions selected"].waitForExistence(timeout: 5), "The commit bar counts the selection")
        submit.tap()

        let copy = app.buttons["guest-invitation-copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 10), "The invitation replaces the form")
        XCTAssertTrue(app.staticTexts["The link is shown only once."].exists || app.otherElements["guest-invitation-once"].exists)
        copy.tap()
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 3), "Copy confirms on the button")
        app.buttons["guest-invitation-done"].tap()
        XCTAssertTrue(support.waitForExistence(timeout: 5), "Done returns to the list, not to the form")
        XCTAssertFalse(submit.exists)

        // Revoke through the row menu and its confirmation.
        support.tap()
        let menuRevoke = app.buttons["Revoke access"].firstMatch
        XCTAssertTrue(menuRevoke.waitForExistence(timeout: 5), "The row menu offers Revoke access")
        menuRevoke.tap()
        XCTAssertTrue(app.staticTexts["Revoke guest access?"].waitForExistence(timeout: 5), "Revoking asks first")
        app.buttons["Revoke access"].firstMatch.tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: support)
        waitForExpectations(timeout: 10)
    }

    @MainActor
    private func scrollUntilHittable(_ element: XCUIElement, in app: XCUIApplication) {
        var attempts = 0
        while !element.isHittable, attempts < 8 {
            app.swipeUp(velocity: .slow)
            attempts += 1
        }
    }
}
