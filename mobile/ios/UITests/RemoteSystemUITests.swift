import XCTest

final class RemoteSystemUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launchSystem() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-tool=system",
        ]
        app.launch()
        return app
    }

    @MainActor
    func testSystemBrowsePackagesFilesTweaksToggleOwnerLookupAndDylibs() {
        let app = launchSystem()

        // Packages tab loads demo packages
        let springGrid = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "SpringGrid")).firstMatch
        XCTAssertTrue(springGrid.waitForExistence(timeout: 10), "System packages should load in demo mode")

        // Open package detail -> installed files -> back -> back
        springGrid.tap()
        let filesRow = app.buttons["system-package-files"]
        XCTAssertTrue(filesRow.waitForExistence(timeout: 5))
        filesRow.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "SpringGrid.dylib")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(filesRow.waitForExistence(timeout: 5))
        app.buttons["Back"].firstMatch.tap()

        // Owner lookup from top bar
        let ownerBtn = app.buttons["system-owner-lookup"]
        XCTAssertTrue(ownerBtn.waitForExistence(timeout: 5))
        ownerBtn.tap()
        let pathField = app.textFields["system-owner-path-field"]
        XCTAssertTrue(pathField.waitForExistence(timeout: 5))
        pathField.tap()
        pathField.typeText("/usr/libexec/rctld")
        app.buttons["system-owner-submit"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "com.example.rctl")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Close"].firstMatch.tap()

        // Switch to Tweaks tab and toggle SpringGrid with confirmation
        let tweaksTab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Tweaks")).firstMatch
        XCTAssertTrue(tweaksTab.waitForExistence(timeout: 5))
        tweaksTab.tap()
        XCTAssertTrue(springGrid.waitForExistence(timeout: 5))
        springGrid.tap()

        let toggleBtn = app.buttons["system-tweak-toggle"]
        XCTAssertTrue(toggleBtn.waitForExistence(timeout: 5))
        toggleBtn.tap()
        let confirmDisable = app.buttons["Disable"].firstMatch
        XCTAssertTrue(confirmDisable.waitForExistence(timeout: 5), "Toggling a tweak must confirm via RCDialog")
        confirmDisable.tap()

        // Respring prompt appears after toggle
        let later = app.buttons["Later"].firstMatch
        XCTAssertTrue(later.waitForExistence(timeout: 5), "Tweak toggle must prompt to respring")
        later.tap()
        app.buttons["Back"].firstMatch.tap()

        // Respring banner stays visible on System screen
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@", "system-respring-banner")).firstMatch.waitForExistence(timeout: 5))

        // Switch to Dylibs tab
        let dylibsTab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Dylibs")).firstMatch
        XCTAssertTrue(dylibsTab.waitForExistence(timeout: 5))
        dylibsTab.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "libhooker.dylib")).firstMatch.waitForExistence(timeout: 5))
    }
}
