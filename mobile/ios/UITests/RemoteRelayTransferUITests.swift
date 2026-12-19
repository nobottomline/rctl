import XCTest

/// Files and Photos on a relay session in the debug demo. The demo device
/// answers `controller-operations` and streams `controller-transfer` frames
/// from memory, so these runs exercise the transfer client, the relay
/// services, confirmation tokens and the UI without a network.
final class RemoteRelayTransferUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launch(tool: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-demo-path=relay",
                               "--rctl-remote-tool=\(tool)", "--rctl-device-auth=allow"]
        app.launch()
        return app
    }

    /// A toast's label is "<tone>: <title>"; its message is the value.
    @MainActor
    private func toast(_ app: XCUIApplication, label: String? = nil, value: String? = nil) -> XCUIElement {
        let predicate = label.map { NSPredicate(format: "label CONTAINS %@", $0) }
            ?? NSPredicate(format: "value CONTAINS %@", value ?? "")
        return app.descendants(matching: .any).matching(predicate).firstMatch
    }

    @MainActor
    private func row(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    }

    @MainActor
    func testRelayFilesBrowseAndDeleteWithAConfirmedToken() {
        let app = launch(tool: "files")
        let list = app.collectionViews["files-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10), "Files opens on a relay session")
        // files.list pages arrive over controller-operations.
        let varRow = row("var", in: app)
        XCTAssertTrue(varRow.waitForExistence(timeout: 5))
        varRow.tap()
        let mobileRow = row("mobile", in: app)
        XCTAssertTrue(mobileRow.waitForExistence(timeout: 5))
        mobileRow.tap()

        let notes = row("notes.txt", in: app)
        XCTAssertTrue(notes.waitForExistence(timeout: 5))
        notes.tap()
        let delete = app.buttons["file-detail-delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        let confirm = app.buttons["Delete"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "The dialog names the exact target first")
        confirm.tap()
        // confirmation.issue then files.delete with that token.
        XCTAssertTrue(toast(app, label: "Deleted notes.txt").waitForExistence(timeout: 8))
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: notes)
        waitForExpectations(timeout: 8)
    }

    /// The demo grant holds `terminal`, so a write outside /var/mobile goes
    /// through after the owner check (`--rctl-device-auth=allow`) and a
    /// token. A grant without it is refused before sending (unit tests).
    @MainActor
    func testRelayFilesWithTerminalWriteOutsideTheUserAreaAfterTheOwnerCheck() {
        let app = launch(tool: "files")
        XCTAssertTrue(app.collectionViews["files-list"].waitForExistence(timeout: 10))
        let etc = row("etc", in: app)
        XCTAssertTrue(etc.waitForExistence(timeout: 5))
        etc.tap()
        let hosts = row("hosts", in: app)
        XCTAssertTrue(hosts.waitForExistence(timeout: 5), "Reads see the whole filesystem")
        hosts.tap()
        let delete = app.buttons["file-detail-delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        let confirm = app.buttons["Delete"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(toast(app, label: "Deleted hosts").waitForExistence(timeout: 8))
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: hosts)
        waitForExpectations(timeout: 8)
    }

    @MainActor
    func testRelayPhotosGridViewerAndDelete() {
        let app = launch(tool: "photos")
        let grid = app.collectionViews["photos-grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 10), "Photos opens on a relay session")
        // media.browse, then thumbnails as media.preview transfers.
        XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 8))
        let first = grid.cells.firstMatch
        let label = first.label
        first.tap()
        XCTAssertTrue(app.collectionViews["photos-viewer-pager"].waitForExistence(timeout: 8))
        let delete = app.buttons["photo-viewer-delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        let confirm = app.buttons["Delete"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let deleted = toast(app, label: "Moved to Recently Deleted")
        XCTAssertTrue(deleted.waitForExistence(timeout: 8), "media.delete with a confirmation token")
        // The toast covers the top bar until it leaves; the viewer shows the next item.
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: deleted)
        waitForExpectations(timeout: 8)
        if app.collectionViews["photos-viewer-pager"].exists { app.buttons["Back"].firstMatch.tap() }
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
        XCTAssertFalse(grid.cells.matching(NSPredicate(format: "label == %@", label)).firstMatch.waitForExistence(timeout: 2))
    }
}
