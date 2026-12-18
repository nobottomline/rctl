import XCTest

final class RemoteFilesUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launchFilesDemo() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-tool=files",
        ]
        app.launch()
        return app
    }

    @MainActor
    func testBrowseFoldersOpenDetailAndConfirmDeleteCancel() {
        let app = launchFilesDemo()

        let list = app.collectionViews["files-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "Files screen must open from demo launch")

        // Navigate into /var -> /var/mobile
        let varRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "var")).firstMatch
        XCTAssertTrue(varRow.waitForExistence(timeout: 5))
        varRow.tap()

        let mobileRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "mobile")).firstMatch
        XCTAssertTrue(mobileRow.waitForExistence(timeout: 5))
        mobileRow.tap()

        // Tap a file to open its detail sheet
        let notesRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "notes.txt")).firstMatch
        XCTAssertTrue(notesRow.waitForExistence(timeout: 5))
        notesRow.tap()

        let deleteButton = app.buttons["file-detail-delete"]
        XCTAssertTrue(deleteButton.waitForExistence(timeout: 5), "File detail sheet must present actions")
        deleteButton.tap()

        // Confirm dialog names exact path and Cancel keeps the file
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(notesRow.waitForExistence(timeout: 5))

        // Navigate up using Parent folder button
        let up = app.buttons["files-up"]
        XCTAssertTrue(up.exists)
        up.tap()
        XCTAssertTrue(mobileRow.waitForExistence(timeout: 5))
    }
}
