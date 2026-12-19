import XCTest

final class RemoteFilesUITests: RctlUITestCase {
    private func launchFilesDemo() -> XCUIApplication {
        launchApp([
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-tool=files",
        ])
    }

    func testBrowseFoldersOpenDetailAndConfirmDeleteCancel() {
        let app = launchFilesDemo()

        let list = app.collectionViews["files-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "Files screen must open from demo launch")

        // Navigate into /var -> /var/mobile
        let varRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "var")).firstMatch
        tapWhenHittable(varRow, timeout: 5)

        let mobileRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "mobile")).firstMatch
        tapWhenHittable(mobileRow, timeout: 5)

        // Tap a file to open its detail sheet
        let notesRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "notes.txt")).firstMatch
        tapWhenHittable(notesRow, timeout: 5)

        let deleteButton = app.buttons["file-detail-delete"]
        scrollAndTap(deleteButton, in: app, timeout: 5, "File detail sheet must present actions")

        // Confirm dialog names exact path and Cancel keeps the file
        let cancel = app.buttons["Cancel"].firstMatch
        tapWhenHittable(cancel, timeout: 5)
        XCTAssertTrue(waitForDisappearance(cancel, timeout: 5))
        XCTAssertTrue(notesRow.waitForExistence(timeout: 5))

        // Navigate up using Parent folder button
        let up = app.buttons["files-up"]
        tapWhenHittable(up, timeout: 5)
        XCTAssertTrue(mobileRow.waitForExistence(timeout: 5))
    }
}
