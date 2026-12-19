import XCTest

/// Audio tool in the debug demo: real taps and holds through the event
/// pipeline. The demo has no device, network or audio session.
final class RemoteAudioUITests: RctlUITestCase {
    private func launchAudio(_ extra: [String] = []) -> XCUIApplication {
        launchApp(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=audio"] + extra)
    }

    private func waitForValue(_ element: XCUIElement, _ value: String, timeout: TimeInterval = 5) -> Bool {
        waitForPredicate(NSPredicate(format: "value == %@", value), on: element, timeout: timeout)
    }

    func testListenTalkAndStageStop() {
        let app = launchAudio()
        let listen = app.buttons["Device audio"].firstMatch
        XCTAssertTrue(waitForHittable(listen, timeout: 10))
        XCTAssertEqual(listen.value as? String, "Off")
        listen.tap()
        XCTAssertTrue(waitForValue(listen, "On"), "Listen turns on once both ends confirm")

        let talk = app.buttons["Talk"].firstMatch
        tapWhenHittable(talk, timeout: 5)
        XCTAssertTrue(waitForValue(talk, "On"), "A tap keeps Talk on")
        talk.tap()
        XCTAssertTrue(waitForValue(talk, "Off"), "The next tap stops it")

        // Holding talks only while pressed.
        talk.press(forDuration: 1.2)
        XCTAssertTrue(waitForValue(talk, "Off"), "Releasing a hold stops Talk")

        let done = app.buttons["Done"].firstMatch
        tapWhenHittable(done, timeout: 5)
        XCTAssertTrue(waitForDisappearance(done, timeout: 5))
        let stop = app.buttons["Stop audio"].firstMatch
        tapWhenHittable(stop, timeout: 5, "The stage shows live audio after the sheet closes")
        XCTAssertTrue(waitForDisappearance(stop, timeout: 5),
                      "One tap stops every lane and the indicator leaves")
    }

    /// The relay demo's device answers controller operations in memory:
    /// Listen joins shared capture with `audio.playback.start`.
    func testRelayListensThroughControllerOperations() {
        let app = launchAudio(["--rctl-remote-demo-path=relay"])
        let listen = app.buttons["Device audio"].firstMatch
        XCTAssertTrue(waitForHittable(listen, timeout: 10))
        XCTAssertTrue(listen.isEnabled, "Listen works over the relay with the operations channel")
        listen.tap()
        XCTAssertTrue(waitForValue(listen, "On"), "Listen turns on once the device confirms")
        let talk = app.buttons["Talk"].firstMatch
        XCTAssertTrue(waitForHittable(talk, timeout: 5))
        XCTAssertTrue(talk.isEnabled)
        talk.tap()
        XCTAssertTrue(waitForValue(talk, "On"))
        talk.tap()
        XCTAssertTrue(waitForValue(talk, "Off"))
        listen.tap()
        XCTAssertTrue(waitForValue(listen, "Off"))
    }
}
