import XCTest

final class RemoteCameraCaptureUITests: RctlUITestCase {
    private func launch(_ arguments: [String]) -> XCUIApplication {
        launchApp(["--rctl-appearance=console"] + arguments)
    }

    func testCameraDemoControlsStillAndRecording() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=camera"])
        XCTAssertTrue(app.staticTexts["Camera"].waitForExistence(timeout: 10))
        let watch = app.buttons["Watch live camera"]
        XCTAssertTrue(watch.waitForExistence(timeout: 5))
        let rearPhoto = app.buttons["Rear photo"]
        scrollAndTap(rearPhoto, in: app, timeout: 5)

        // Capture a still photo while live camera is off -> opens preview with Save to Photos & Share.
        XCTAssertTrue(app.staticTexts["Rear photo"].waitForExistence(timeout: 5))
        let save = app.buttons["Save to Photos"]
        XCTAssertTrue(waitForHittable(save, timeout: 5))
        XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 5))
        save.tap()
        XCTAssertTrue(app.buttons["Saved to Photos"].waitForExistence(timeout: 5))
        let closePreview = app.buttons["Close preview"].firstMatch
        tapWhenHittable(closePreview, timeout: 5)
        XCTAssertTrue(waitForDisappearance(closePreview, timeout: 5))

        // Start live camera, switch lens to Front, and start/stop recording.
        scrollAndTap(watch, in: app, timeout: 5)
        XCTAssertTrue(app.buttons["Stop live camera"].waitForExistence(timeout: 5))
        scrollAndTap(app.buttons["Front camera"], in: app, timeout: 5)
        let startButton = app.buttons.matching(
            NSPredicate(format: "label == %@ OR label == %@", "Start new recording", "Start recording")
        ).firstMatch
        scrollAndTap(startButton, in: app, timeout: 5)
        let stopRecording = app.buttons["Stop recording"]
        scrollAndTap(stopRecording, in: app, timeout: 5)
        XCTAssertTrue(app.buttons["Save MP4"].waitForExistence(timeout: 5))
    }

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
        XCTAssertTrue(waitForHittable(front, timeout: 5))
        XCTAssertTrue(front.isEnabled)
        front.tap()
        let switched = NSPredicate(format: "label CONTAINS %@", "Front")
        XCTAssertTrue(app.staticTexts.matching(switched).firstMatch.waitForExistence(timeout: 5))
    }

    func testScreenshotDemoShowsPreviewSaveAndShare() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=screenshot"])
        XCTAssertTrue(app.staticTexts["Screenshot"].waitForExistence(timeout: 10))
        let save = app.buttons["Save to Photos"]
        XCTAssertTrue(waitForHittable(save, timeout: 8))
        XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 5))
        save.tap()
        XCTAssertTrue(app.buttons["Saved to Photos"].waitForExistence(timeout: 5))
    }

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

    func testClipboardDemoLoadsAndSendsText() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=clipboard"])
        XCTAssertTrue(app.staticTexts["Clipboard"].waitForExistence(timeout: 10))
        let send = app.buttons["Send to device"]
        XCTAssertTrue(waitForHittable(send, timeout: 5))
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "isEnabled == true"), on: send, timeout: 5))
        send.tap()
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 5))
    }

    func testQualityDemoAppliesPresetAndShowsEncoderNote() {
        let app = launch(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=quality"])
        XCTAssertTrue(app.staticTexts["Quality"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["The device shares one video encoder across all viewers."].waitForExistence(timeout: 5))
        let balanced = app.buttons["Balanced"]
        tapWhenHittable(balanced, timeout: 5)
        XCTAssertTrue(waitForPredicate(NSPredicate(format: "selected == true"), on: balanced, timeout: 5))
    }
}
