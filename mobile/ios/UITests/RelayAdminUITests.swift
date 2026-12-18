import XCTest

/// Relay administration on the in-memory demo relay: no network, no stored
/// data, no Keychain. Real taps through the system event pipeline.
final class RelayAdminUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testHubOpensAnAreaAndReturns() {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-appearance=warm", "--rctl-demo", "--rctl-route=relay-admin", "--rctl-device-auth=allow"]
        app.launch()

        let devices = app.buttons["admin-section-devices"]
        XCTAssertTrue(devices.waitForExistence(timeout: 10), "The hub lists the administration areas")
        XCTAssertTrue(app.staticTexts["Relay"].firstMatch.exists)
        let pending = app.buttons["admin-attention-pending"]
        XCTAssertTrue(pending.waitForExistence(timeout: 5), "Pending approvals are surfaced as an attention item")

        devices.tap()
        let row = app.buttons["admin-device-dev-hall"]
        XCTAssertTrue(row.waitForExistence(timeout: 5), "The Devices area lists the demo relay's devices")

        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(devices.waitForExistence(timeout: 5), "Back returns to the hub")
    }
}
