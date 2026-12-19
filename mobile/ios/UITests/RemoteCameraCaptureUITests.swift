import XCTest

final class RemoteCameraCaptureUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-appearance=console"] + arguments
        app.launch()
        return app
    }

    @MainActor
    func testCameraDemoControlsStillAndRecording() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=camera"])
        XCTAssertTrue(app.staticTexts["Camera"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Watch live camera"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Rear photo"].waitForExistence(timeout: 5))

        // Capture a still photo while live camera is off -> opens preview with Save to Photos & Share.
        app.buttons["Rear photo"].tap()
        XCTAssertTrue(app.staticTexts["Rear photo"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Save to Photos"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 5))
        app.buttons["Save to Photos"].tap()
        XCTAssertTrue(app.buttons["Saved to Photos"].waitForExistence(timeout: 5))
        app.buttons["Close preview"].firstMatch.tap()

        // Start live camera, switch lens to Front, and start/stop recording.
        XCTAssertTrue(app.buttons["Watch live camera"].waitForExistence(timeout: 5))
        app.buttons["Watch live camera"].tap()
        XCTAssertTrue(app.buttons["Stop live camera"].waitForExistence(timeout: 5))
        app.buttons["Front camera"].tap()
        XCTAssertTrue(app.buttons["Start new recording"].waitForExistence(timeout: 5) || app.buttons["Start recording"].waitForExistence(timeout: 5))
        let startButton = app.buttons["Start new recording"].exists ? app.buttons["Start new recording"] : app.buttons["Start recording"]
        startButton.tap()
        XCTAssertTrue(app.buttons["Stop recording"].waitForExistence(timeout: 5))
        app.buttons["Stop recording"].tap()
        XCTAssertTrue(app.buttons["Save MP4"].waitForExistence(timeout: 5))
    }

    @MainActor
    /// The relay demo's device keeps its camera running (as if another
    /// viewer watched it), so switching travels as `camera.live.position`.
    /// Watching stays a media switch; stills are `camera.snapshot` transfers.
    func testCameraRelayDemoSwitchesOverOperationsAndOffersStills() {
        let app = launch([
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-demo-path=relay",
            "--rctl-remote-tool=camera",
        ])
        XCTAssertTrue(app.staticTexts["Camera"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Watch camera"].waitForExistence(timeout: 5))
        let stillNote = app.staticTexts["The camera is live. A still works once no one is watching it."]
        XCTAssertTrue(stillNote.waitForExistence(timeout: 5), "Stills travel on the transfer channel")
        let live = NSPredicate(format: "label CONTAINS %@", "Live")
        XCTAssertTrue(app.descendants(matching: .any).matching(live).firstMatch.waitForExistence(timeout: 5),
                      "camera.live.status answers over the relay")
        let front = app.buttons["Front camera"].firstMatch
        XCTAssertTrue(front.waitForExistence(timeout: 5))
        XCTAssertTrue(front.isEnabled)
        front.tap()
        let switched = NSPredicate(format: "label CONTAINS %@", "Front")
        XCTAssertTrue(app.staticTexts.matching(switched).firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    func testScreenshotDemoShowsPreviewSaveAndShare() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=screenshot"])
        XCTAssertTrue(app.staticTexts["Screenshot"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Save to Photos"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 5))
        app.buttons["Save to Photos"].tap()
        XCTAssertTrue(app.buttons["Saved to Photos"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testScreenshotRelayDemoCapturesFullResolution() {
        let app = launch([
            "--rctl-route=remote",
            "--rctl-remote-demo=live",
            "--rctl-remote-demo-path=relay",
            "--rctl-remote-tool=screenshot",
        ])
        XCTAssertTrue(app.staticTexts["Screenshot"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Save to Photos"].waitForExistence(timeout: 8))
        let full = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Full resolution")).firstMatch
        XCTAssertTrue(full.waitForExistence(timeout: 5), "screen.snapshot streams on the transfer channel")
        XCTAssertFalse(app.staticTexts["Captured from the live video stream."].exists)
    }

    @MainActor
    func testClipboardDemoLoadsAndSendsText() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=clipboard"])
        XCTAssertTrue(app.staticTexts["Clipboard"].waitForExistence(timeout: 10))
        let send = app.buttons["Send to device"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertTrue(send.isEnabled)
        send.tap()
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    func testQualityDemoAppliesPresetAndShowsEncoderNote() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=quality"])
        XCTAssertTrue(app.staticTexts["Quality"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["The device shares one video encoder across all viewers."].waitForExistence(timeout: 5))
        let balanced = app.buttons["Balanced"]
        XCTAssertTrue(balanced.waitForExistence(timeout: 5))
        balanced.tap()
        XCTAssertTrue(balanced.isSelected || app.staticTexts["50%"].waitForExistence(timeout: 5))
    }
}
