import XCTest

/// Real-touch smoke tests: taps, long presses, typing and swipes through the
/// system event pipeline, which unit tests cannot exercise. They never contact
/// a relay; the seeded LAN device uses an unroutable private address.
final class RctlSmokeUITests: RctlUITestCase {
    /// JSON for one saved local device, passed through the launch argument
    /// domain so no stored data is touched.
    private static let seededDeviceHex = "5b7b226964223a2236463941374437452d314232432d344535462d394138422d304331443245334634413542222c226e616d65223a2253747564696f2069506164222c2261646472657373223a2231302e3235352e3235352e313a38303830227d5d"

    private func launch(_ arguments: [String] = [], seedDevice: Bool = false) -> XCUIApplication {
        var launchArguments = ["--rctl-appearance=warm"] + arguments
        if seedDevice {
            launchArguments += ["-rctl.controller.local-devices.v1", "<\(Self.seededDeviceHex)>"]
        }
        return launchApp(launchArguments)
    }

    func testAddMenuItemTapOpensLocalEditorAndBackReturns() {
        let app = launch()
        let add = app.buttons["add-device-menu"]
        tapWhenHittable(add, timeout: 10)
        let item = app.buttons["Add local device"].firstMatch
        tapWhenHittable(item, timeout: 5, "Tapping the + button must open its menu")
        XCTAssertTrue(app.textFields["local-address"].waitForExistence(timeout: 5), "Menu actions must run after dismissal")
        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)
        XCTAssertTrue(waitForHittable(add, timeout: 5))
    }

    func testFirstRunRowTapOpensPairing() {
        let app = launch()
        let pairRow = app.buttons["pair-relay"].firstMatch
        tapWhenHittable(pairRow, timeout: 10)
        XCTAssertTrue(app.buttons["scan-pairing-code"].waitForExistence(timeout: 10), "List rows must respond to real taps")
    }

    func testEditorTypingAndSubmitShowsValidationError() {
        let app = launch(["--rctl-route=local"])
        let address = app.textFields["local-address"]
        tapWhenHittable(address, timeout: 10)
        address.typeText("example.com")
        let connect = app.buttons["local-connect"]
        XCTAssertTrue(waitForHittable(connect, timeout: 5))
        XCTAssertTrue(connect.isEnabled)
        connect.tap()
        let error = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "private IPv4")).firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 5), "Invalid addresses must show the validation message")
    }

    func testSavedDeviceLongPressShowsContextMenuAndEditOpensEditor() {
        let app = launch(seedDevice: true)
        let row = app.buttons["Studio iPad"].firstMatch
        XCTAssertTrue(waitForHittable(row, timeout: 10))
        row.press(forDuration: 1.0)
        let edit = app.buttons["Edit"].firstMatch
        tapWhenHittable(edit, timeout: 5, "Long press must lift the context menu")
        let name = app.textFields["local-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "Studio iPad")
    }

    func testPullToRefreshKeepsScreenResponsive() {
        let app = launch(seedDevice: true)
        let row = app.buttons["Studio iPad"].firstMatch
        XCTAssertTrue(waitForHittable(row, timeout: 10))
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 260)))
        XCTAssertTrue(waitForHittable(app.buttons["add-device-menu"], timeout: 5))
        XCTAssertTrue(waitForHittable(row, timeout: 5))
    }

    func testRemoteDemoOpensAndClosesSessionControls() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live"])
        let tools = app.buttons["Session controls"].firstMatch
        tapWhenHittable(tools, timeout: 10)
        let done = app.buttons["Done"].firstMatch
        tapWhenHittable(done, timeout: 5, "The tools button must present the Session controls sheet")
        XCTAssertTrue(waitForDisappearance(done, timeout: 5), "Done must dismiss the Session controls sheet")
        XCTAssertTrue(tools.waitForExistence(timeout: 10))
    }

    func testRemoveFromContextMenuConfirmsThenRemovesDevice() {
        let app = launch(seedDevice: true)
        let row = app.buttons["Studio iPad"].firstMatch
        XCTAssertTrue(waitForHittable(row, timeout: 10))
        row.press(forDuration: 1.0)
        let remove = app.buttons["Remove"].firstMatch
        tapWhenHittable(remove, timeout: 5)
        let confirmTitle = app.staticTexts["Remove saved local device?"]
        XCTAssertTrue(confirmTitle.waitForExistence(timeout: 5), "The removal must ask for confirmation")
        let cancel = app.buttons["Cancel"].firstMatch
        tapWhenHittable(cancel, timeout: 5, "The removal must ask for confirmation")
        XCTAssertTrue(waitForDisappearance(cancel, timeout: 5))
        XCTAssertTrue(waitForHittable(row, timeout: 5), "Cancel must keep the device")

        row.press(forDuration: 1.0)
        tapWhenHittable(app.buttons["Remove"].firstMatch, timeout: 5)
        XCTAssertTrue(confirmTitle.waitForExistence(timeout: 5), "The removal must ask for confirmation")
        let destructive = app.buttons["Remove"].firstMatch
        tapWhenHittable(destructive, timeout: 5)
        XCTAssertTrue(waitForDisappearance(row, timeout: 5))
    }

    func testNearbySheetDismissesWithDownwardSwipe() {
        let app = launch(["--rctl-demo", "--rctl-demo-sheet"])
        let open = app.buttons["nearby-open"]
        XCTAssertTrue(waitForHittable(open, timeout: 10))
        let title = app.staticTexts["Bedroom iPad"].firstMatch
        XCTAssertTrue(waitForHittable(title, timeout: 5))
        let start = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 700)))
        XCTAssertTrue(waitForDisappearance(open, timeout: 5))
        XCTAssertTrue(app.buttons["add-device-menu"].waitForExistence(timeout: 5))
    }

    func testMenuPressAndDragSelectsItem() {
        let app = launch()
        let add = app.buttons["add-device-menu"]
        XCTAssertTrue(waitForHittable(add, timeout: 10))
        let addFrame = add.frame
        let addCenter = CGPoint(x: addFrame.midX, y: addFrame.midY)
        // Learn where the item sits (placement is deterministic), then close the menu.
        add.tap()
        let item = app.buttons["Add local device"].firstMatch
        XCTAssertTrue(waitForHittable(item, timeout: 5))
        let itemFrame = item.frame
        let itemCenter = CGPoint(x: itemFrame.midX, y: itemFrame.midY)
        // The open menu is accessibility-modal, so `add` cannot be tapped as an
        // element until it closes (XCUITest fails to scroll it into view). Close
        // the menu the way a person does: tap the scrim well below the panel,
        // whose last row is the item.
        let outside = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.85))
        XCTAssertGreaterThan(outside.screenPoint.y, itemFrame.maxY + 44, "The dismissal tap must land outside the menu")
        outside.tap()
        XCTAssertTrue(waitForDisappearance(item, timeout: 5))
        XCTAssertTrue(waitForHittable(add, timeout: 5))
        // Hold the control until the menu opens under the finger, slide onto the item, release.
        let start = add.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.6, thenDragTo: start.withOffset(CGVector(dx: itemCenter.x - addCenter.x, dy: itemCenter.y - addCenter.y)))
        XCTAssertTrue(app.textFields["local-address"].waitForExistence(timeout: 5),
                      "Releasing over a menu item after press-and-drag must select it")
    }

    func testCameraDeniedStateBackReturnsToPairing() {
        let app = launch(["--rctl-route=scan", "--rctl-scanner-state=denied"])
        let back = app.buttons["Back"].firstMatch
        tapWhenHittable(back, timeout: 10)
        XCTAssertTrue(app.buttons["scan-pairing-code"].waitForExistence(timeout: 10))
    }
}
