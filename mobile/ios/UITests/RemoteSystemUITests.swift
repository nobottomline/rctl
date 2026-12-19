import XCTest

final class RemoteSystemUITests: RctlUITestCase {
    private func launchSystem() -> XCUIApplication {
        launchApp([
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-tool=system",
        ])
    }

    func testSystemBrowsePackagesFilesTweaksToggleOwnerLookupAndDylibs() {
        let app = launchSystem()

        // Packages tab loads demo packages
        let springGrid = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "SpringGrid")).firstMatch
        tapWhenHittable(springGrid, timeout: 10, "System packages should load in demo mode")

        // Open package detail -> installed files -> back -> back
        let filesRow = app.buttons["system-package-files"]
        scrollAndTap(filesRow, in: app, timeout: 5)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "SpringGrid.dylib")).firstMatch.waitForExistence(timeout: 5))
        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)
        XCTAssertTrue(waitForHittable(filesRow, timeout: 5))
        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)

        // Owner lookup from top bar
        let ownerBtn = app.buttons["system-owner-lookup"]
        tapWhenHittable(ownerBtn, timeout: 5)
        let pathField = app.textFields["system-owner-path-field"]
        tapWhenHittable(pathField, timeout: 5)
        pathField.typeText("/usr/libexec/rctld")
        tapWhenHittable(app.buttons["system-owner-submit"], timeout: 5)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "com.example.rctl")).firstMatch.waitForExistence(timeout: 5))
        let close = app.buttons["Close"].firstMatch
        tapWhenHittable(close, timeout: 5)
        XCTAssertTrue(waitForDisappearance(close, timeout: 5))

        // Switch to Tweaks tab and toggle SpringGrid with confirmation
        let tweaksTab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Tweaks")).firstMatch
        tapWhenHittable(tweaksTab, timeout: 5)
        tapWhenHittable(springGrid, timeout: 5)

        let toggleBtn = app.buttons["system-tweak-toggle"]
        scrollAndTap(toggleBtn, in: app, timeout: 5)
        let confirmDisable = app.buttons["Disable"].firstMatch
        tapWhenHittable(confirmDisable, timeout: 5, "Toggling a tweak must confirm via RCDialog")

        // Respring prompt appears after toggle
        let later = app.buttons["Later"].firstMatch
        tapWhenHittable(later, timeout: 5, "Tweak toggle must prompt to respring")
        XCTAssertTrue(waitForDisappearance(later, timeout: 5))
        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)

        // Respring banner stays visible on System screen
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@", "system-respring-banner")).firstMatch.waitForExistence(timeout: 5))

        // Switch to Dylibs tab
        let dylibsTab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Dylibs")).firstMatch
        tapWhenHittable(dylibsTab, timeout: 5)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "libhooker.dylib")).firstMatch.waitForExistence(timeout: 5))
    }
}
