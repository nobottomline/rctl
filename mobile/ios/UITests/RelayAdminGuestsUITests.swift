import XCTest

/// Guest access on the in-memory demo relay with real taps: create a link,
/// copy it, return, then revoke a grant through its confirmation.
final class RelayAdminGuestsUITests: RctlUITestCase {
    func testCreateALinkThenRevokeAGrant() {
        let app = launchApp(["--rctl-appearance=warm", "--rctl-demo", "--rctl-route=relay-admin",
                             "--rctl-admin-section=guests", "--rctl-device-auth=allow"])

        let support = app.buttons["admin-guest-gst_demo_support"]
        XCTAssertTrue(support.waitForExistence(timeout: 10), "The section lists the demo relay's guest grants")

        // Create: expand Input, add Touch, create, and land on the invitation.
        let create = app.buttons["guest-create"]
        XCTAssertTrue(waitForHittable(create, timeout: 5))
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "isEnabled == true"), on: create, timeout: 5))
        create.tap()

        let submit = app.buttons["guest-create-submit"]
        XCTAssertTrue(submit.waitForExistence(timeout: 5), "The create form opens")
        let input = app.buttons["guest-category-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        scrollUntilHittable(input, in: app)
        tapWhenHittable(input, timeout: 5)
        let touch = app.buttons["guest-permission-input.touch"]
        XCTAssertTrue(touch.waitForExistence(timeout: 5), "Expanding a category shows its permissions in place")
        scrollUntilHittable(touch, in: app)
        tapWhenHittable(touch, timeout: 5)
        XCTAssertTrue(app.staticTexts["2 permissions selected"].waitForExistence(timeout: 5), "The commit bar counts the selection")
        tapWhenHittable(submit, timeout: 5)

        let copy = app.buttons["guest-invitation-copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 10), "The invitation replaces the form")
        XCTAssertTrue(app.staticTexts["The link is shown only once."].exists || app.otherElements["guest-invitation-once"].exists)
        scrollAndTap(copy, in: app, timeout: 5)
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 5), "Copy confirms on the button")
        scrollAndTap(app.buttons["guest-invitation-done"], in: app, timeout: 5)
        XCTAssertTrue(waitForHittable(support, timeout: 5), "Done returns to the list, not to the form")
        XCTAssertTrue(waitForDisappearance(submit, timeout: 5))

        // Revoke through the row menu and its confirmation.
        support.tap()
        let menuRevoke = app.buttons["Revoke access"].firstMatch
        tapWhenHittable(menuRevoke, timeout: 5, "The row menu offers Revoke access")
        XCTAssertTrue(app.staticTexts["Revoke guest access?"].waitForExistence(timeout: 5), "Revoking asks first")
        tapWhenHittable(app.buttons["Revoke access"].firstMatch, timeout: 5)
        XCTAssertTrue(waitForDisappearance(support, timeout: 10))
    }

    private func scrollUntilHittable(_ element: XCUIElement, in app: XCUIApplication) {
        var attempts = 0
        while !element.isHittable, attempts < 8 {
            app.swipeUp(velocity: .slow)
            attempts += 1
        }
    }
}
