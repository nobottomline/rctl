import XCTest

/// Real-touch checks of the stage input tools in the Debug demo (no device,
/// no network): the trackpad takes over the stage and gives it back, and a
/// recording runs on the stage with pause, resume and stop.
final class RemoteInputUITests: RctlUITestCase {
    private func launch(_ arguments: [String]) -> XCUIApplication {
        launchApp(["--rctl-appearance=warm", "--rctl-route=remote"] + arguments)
    }

    func testTrackpadTurnsOnOverTheStageAndExits() {
        let app = launch(["--rctl-remote-demo=control", "--rctl-remote-tool=pointer"])
        let exit = app.buttons["Exit trackpad"].firstMatch
        XCTAssertTrue(waitForHittable(exit, timeout: 10), "Tools → Trackpad shows the trackpad pill")
        let surface = app.otherElements["Trackpad"].firstMatch
        XCTAssertTrue(waitForHittable(surface, timeout: 5), "The trackpad surface covers the stage")
        surface.tap()
        surface.swipeLeft()
        tapWhenHittable(exit, timeout: 5)
        XCTAssertTrue(waitForDisappearance(exit, timeout: 5), "Exit gives the stage back")
    }

    func testTrackpadIsRefusedInViewMode() {
        let app = launch(["--rctl-remote-demo=live", "--rctl-remote-tool=pointer"])
        XCTAssertTrue(app.buttons["Session controls"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Exit trackpad"].firstMatch.waitForExistence(timeout: 2), "View mode never starts input")
    }

    func testRecordingPillPausesResumesAndStops() {
        let app = launch(["--rctl-remote-demo=control", "--rctl-remote-tool=macros"])
        let record = app.buttons["Record"].firstMatch
        tapWhenHittable(record, timeout: 10, "Tools → Macros opens the sheet")
        let pause = app.buttons["Pause recording"].firstMatch
        tapWhenHittable(pause, timeout: 5, "Recording runs on the stage with its own controls")
        let resume = app.buttons["Resume recording"].firstMatch
        tapWhenHittable(resume, timeout: 5)
        XCTAssertTrue(waitForHittable(pause, timeout: 5), "Resuming restores the Pause recording control")
        let stop = app.buttons["Stop recording"].firstMatch
        tapWhenHittable(stop, timeout: 5)
        XCTAssertTrue(waitForDisappearance(stop, timeout: 5), "Stop removes the pill")
    }
}
