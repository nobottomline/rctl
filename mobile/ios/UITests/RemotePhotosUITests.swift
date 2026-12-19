import XCTest

final class RemotePhotosUITests: RctlUITestCase {
    private func launchPhotosDemo() -> XCUIApplication {
        launchApp([
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-tool=photos",
        ])
    }

    func testFilterGridOpenViewerAndCancelDelete() {
        let app = launchPhotosDemo()

        let grid = app.collectionViews["photos-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 10), "Photos grid must open from demo launch")
        XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 5))

        // Switch segmented filter to Videos then back to All
        let videosSegment = app.buttons["Videos"].firstMatch
        tapWhenHittable(videosSegment, timeout: 5)
        XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 5))

        let allSegment = app.buttons["All"].firstMatch
        tapWhenHittable(allSegment, timeout: 5)
        XCTAssertTrue(waitForHittable(grid.cells.firstMatch, timeout: 5))

        // Open first item in the detail viewer
        grid.cells.firstMatch.tap()
        let pager = app.collectionViews["photos-viewer-pager"]
        XCTAssertTrue(pager.waitForExistence(timeout: 5), "Tapping a tile must open the Photos viewer")

        // Delete button shows confirmation dialog; Cancel returns cleanly
        let deleteButton = app.buttons["photo-viewer-delete"]
        tapWhenHittable(deleteButton, timeout: 5)
        let cancel = app.buttons["Cancel"].firstMatch
        tapWhenHittable(cancel, timeout: 5)
        XCTAssertTrue(waitForDisappearance(cancel, timeout: 5))

        // Back returns to the grid
        tapWhenHittable(app.buttons["Back"].firstMatch, timeout: 5)
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
    }
}
