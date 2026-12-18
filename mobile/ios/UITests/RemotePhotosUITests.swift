import XCTest

final class RemotePhotosUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launchPhotosDemo() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-tool=photos",
        ]
        app.launch()
        return app
    }

    @MainActor
    func testFilterGridOpenViewerAndCancelDelete() {
        let app = launchPhotosDemo()

        let grid = app.collectionViews["photos-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 10), "Photos grid must open from demo launch")
        XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 5))

        // Switch segmented filter to Videos then back to All
        let videosSegment = app.buttons["Videos"].firstMatch
        XCTAssertTrue(videosSegment.waitForExistence(timeout: 5))
        videosSegment.tap()
        XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 5))

        let allSegment = app.buttons["All"].firstMatch
        XCTAssertTrue(allSegment.waitForExistence(timeout: 5))
        allSegment.tap()
        XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 5))

        // Open first item in the detail viewer
        grid.cells.firstMatch.tap()
        let pager = app.collectionViews["photos-viewer-pager"]
        XCTAssertTrue(pager.waitForExistence(timeout: 5), "Tapping a tile must open the Photos viewer")

        // Delete button shows confirmation dialog; Cancel returns cleanly
        let deleteButton = app.buttons["photo-viewer-delete"]
        XCTAssertTrue(deleteButton.waitForExistence(timeout: 5))
        deleteButton.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()

        // Back returns to the grid
        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
    }
}
