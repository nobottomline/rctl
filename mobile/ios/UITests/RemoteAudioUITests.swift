import XCTest

/// Audio tool in the debug demo: real taps and holds through the event
/// pipeline. The demo has no device, network or audio session.
final class RemoteAudioUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launchAudio(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-tool=audio"] + extra
        app.launch()
        return app
    }

    @MainActor
    private func waitForValue(_ element: XCUIElement, _ value: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    @MainActor
    func testListenTalkAndStageStop() {
        let app = launchAudio()
        let listen = app.buttons["Device audio"].firstMatch
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        XCTAssertEqual(listen.value as? String, "Off")
        listen.tap()
        XCTAssertTrue(waitForValue(listen, "On"), "Listen turns on once both ends confirm")

        let talk = app.buttons["Talk"].firstMatch
        talk.tap()
        XCTAssertTrue(waitForValue(talk, "On"), "A tap keeps Talk on")
        talk.tap()
        XCTAssertTrue(waitForValue(talk, "Off"), "The next tap stops it")

        // Holding talks only while pressed.
        talk.press(forDuration: 1.2)
        XCTAssertTrue(waitForValue(talk, "Off"), "Releasing a hold stops Talk")

        app.buttons["Done"].firstMatch.tap()
        let stop = app.buttons["Stop audio"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "The stage shows live audio after the sheet closes")
        stop.tap()
        XCTAssertTrue(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                                                        object: stop)], timeout: 5) == .completed,
                      "One tap stops every lane and the indicator leaves")
    }

    /// The relay demo's device answers controller operations in memory:
    /// Listen joins shared capture with `audio.playback.start`.
    @MainActor
    func testRelayListensThroughControllerOperations() {
        let app = launchAudio(["--rctl-remote-demo-path=relay"])
        let listen = app.buttons["Device audio"].firstMatch
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        XCTAssertTrue(listen.isEnabled, "Listen works over the relay with the operations channel")
        listen.tap()
        XCTAssertTrue(waitForValue(listen, "On"), "Listen turns on once the device confirms")
        let talk = app.buttons["Talk"].firstMatch
        XCTAssertTrue(talk.isEnabled)
        talk.tap()
        XCTAssertTrue(waitForValue(talk, "On"))
        talk.tap()
        listen.tap()
        XCTAssertTrue(waitForValue(listen, "Off"))
    }
}
