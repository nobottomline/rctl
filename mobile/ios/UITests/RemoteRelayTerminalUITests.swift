import XCTest

/// The terminal on a relay session in the debug demo. The demo device answers
/// `confirmation.issue` / `terminal.open` on its operations channel and runs
/// an invented shell behind an in-memory `controller-terminal` channel, so
/// these runs cover the confirmation gate, the token flow and the channel
/// framing through the real screen without a network.
final class RemoteRelayTerminalUITests: RctlUITestCase {
    private func launch(auth: String) -> XCUIApplication {
        launchApp(["--rctl-route=remote", "--rctl-remote-demo=live", "--rctl-remote-demo-path=relay",
                   "--rctl-remote-tool=terminal", "--rctl-device-auth=\(auth)"])
    }

    private func terminal(in app: XCUIApplication, containing text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ AND value CONTAINS %@", "Terminal", text)).firstMatch
    }

    func testConfirmedOpenRunsTheShellOverTheRelayChannel() {
        let app = launch(auth: "allow")
        XCTAssertTrue(terminal(in: app, containing: "Demo shell, not a device.").waitForExistence(timeout: 15),
                      "the shell opens after the confirmation and its greeting arrives on the channel")
        app.typeText("ls\n")
        XCTAssertTrue(terminal(in: app, containing: "Documents").waitForExistence(timeout: 5), "input and output travel the channel")

        app.typeText("exit\n")
        XCTAssertTrue(app.staticTexts["The shell ended."].waitForExistence(timeout: 5))
        let reconnect = app.buttons["Reconnect"]
        tapWhenHittable(reconnect, timeout: 5)
        XCTAssertTrue(terminal(in: app, containing: "/var/root # ").waitForExistence(timeout: 5),
                      "a new confirmation and token open a new shell")
    }

    func testCancelledConfirmationOpensNothing() {
        let app = launch(auth: "cancel")
        XCTAssertTrue(app.staticTexts["Confirm it is you to open the shell."].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Try again"].exists)
        XCTAssertFalse(terminal(in: app, containing: "Demo shell").exists, "no shell without the owner")
    }
}
