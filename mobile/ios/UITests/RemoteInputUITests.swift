import XCTest

/// Real-touch checks of the stage input tools in the Debug demo (no device,
/// no network): the trackpad takes over the stage and gives it back, and a
/// recording runs on the stage with pause, resume and stop.
final class RemoteInputUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-appearance=warm", "--rctl-route=remote"] + arguments
        app.launch()
        return app
    }

    @MainActor
    func testTrackpadTurnsOnOverTheStageAndExits() {
        let app = launch(["--rctl-remote-demo=control", "--rctl-remote-tool=pointer"])
        let exit = app.buttons["Exit trackpad"].firstMatch
        XCTAssertTrue(exit.waitForExistence(timeout: 10), "Tools → Trackpad shows the trackpad pill")
        let surface = app.otherElements["Trackpad"].firstMatch
        XCTAssertTrue(surface.exists, "The trackpad surface covers the stage")
        surface.tap()
        surface.swipeLeft()
        exit.tap()
        XCTAssertFalse(exit.waitForExistence(timeout: 1.5), "Exit gives the stage back")
    }

    @MainActor
    func testTrackpadIsRefusedInViewMode() {
        let app = launch(["--rctl-remote-demo=live", "--rctl-remote-tool=pointer"])
        XCTAssertTrue(app.buttons["Session controls"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Exit trackpad"].firstMatch.waitForExistence(timeout: 2), "View mode never starts input")
    }

    @MainActor
    func testRecordingPillPausesResumesAndStops() {
        let app = launch(["--rctl-remote-demo=control", "--rctl-remote-tool=macros"])
        let record = app.buttons["Record"].firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 10), "Tools → Macros opens the sheet")
        record.tap()
        let pause = app.buttons["Pause recording"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5), "Recording runs on the stage with its own controls")
        pause.tap()
        let resume = app.buttons["Resume recording"].firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 2))
        resume.tap()
        let stop = app.buttons["Stop recording"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 2))
        stop.tap()
        XCTAssertFalse(stop.waitForExistence(timeout: 1.5), "Stop removes the pill")
    }
}
