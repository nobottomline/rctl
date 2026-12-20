import RctlRealtime
import RctlTerminal
import UIKit
import XCTest
@testable import Rctl

/// A connection that records what the screen sends and lets tests drive its state.
@MainActor
private final class SpyTerminalConnection: TerminalConnection {
    var state: TerminalSocket.State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((TerminalSocket.State) -> Void)?
    var onOutput: (() -> Void)?
    private(set) var sent: [[UInt8]] = []
    private(set) var resizes: [TerminalGridSize] = []
    private(set) var connects: [TerminalGridSize] = []
    private(set) var closes = 0
    var output: [Data] = []

    func connect(size: TerminalGridSize) {
        connects.append(size)
        state = .connecting
    }

    func close() {
        closes += 1
        if state.isActive { state = .closed }
    }

    func send(_ bytes: [UInt8]) -> Bool {
        guard state == .open else { return false }
        sent.append(bytes)
        return true
    }

    func resize(_ size: TerminalGridSize) { resizes.append(size) }

    func drainOutput(maxBytes: Int) -> [Data] {
        defer { output.removeAll() }
        return output
    }

    func emit(_ text: String) {
        output.append(Data(text.utf8))
        onOutput?()
    }
}

@MainActor
final class TerminalScreenTests: XCTestCase {
    private func makeServices(local: Bool, terminal: Bool = true, demo: Bool = false) -> RemoteDeviceServices {
        RemoteDeviceServices(
            http: nil, realtime: RctlRealtimeSession { _ in }, deviceName: "Test device",
            featureContext: RemoteFeatureContext(
                isLocal: local, scopes: local ? nil : ["screen.view", "device.control"],
                deviceFeatures: terminal ? ["terminal.pty"] : [], channels: [:], connected: true
            ),
            isDemo: demo
        )
    }

    /// Lays the screen out at `size` without putting it on screen, so
    /// appearance callbacks never connect on their own; tests call `connect()`.
    private func host(_ controller: TerminalViewController, size: CGSize = CGSize(width: 390, height: 844)) -> UIWindow {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        return window
    }

    func testRelayWithoutTheTerminalFeatureNeverOpensAConnection() {
        var made = 0
        let services = makeServices(local: false)
        let controller = TerminalViewController(services: services) {
            made += 1
            return SpyTerminalConnection()
        }
        let window = host(controller)
        controller.connect()
        XCTAssertEqual(made, 0)
        XCTAssertNil(controller.connection)
        guard case let .unavailable(message) = controller.status else {
            return XCTFail("expected unavailable, got \(controller.status)")
        }
        XCTAssertEqual(message, RemoteFeatureBlock.deviceUpdateRequired("controller.operations_v1").message)
        XCTAssertNil(controller.statusView.status.actionTitle, "no way around the relay boundary")
        window.isHidden = true
    }

    func testDevicesWithoutAPTYAreUnsupported() {
        let controller = TerminalViewController(services: makeServices(local: true, terminal: false)) { SpyTerminalConnection() }
        let window = host(controller)
        controller.connect()
        XCTAssertNil(controller.connection)
        XCTAssertEqual(controller.status, .unavailable(RemoteFeatureBlock.deviceUnsupported("terminal.pty").message))
        window.isHidden = true
    }

    func testOutputIsDrawnAndInputIsEncodedForThePTY() throws {
        let spy = SpyTerminalConnection()
        let controller = TerminalViewController(services: makeServices(local: true)) { spy }
        let window = host(controller)
        controller.connect()
        let size = try XCTUnwrap(spy.connects.first)
        XCTAssertTrue(TerminalGridSize.columnRange.contains(size.columns))
        XCTAssertGreaterThanOrEqual(size.columns, 40, "a phone in portrait fits at least 40 columns at the default size")
        XCTAssertEqual(controller.status, .connecting)

        spy.state = .open
        XCTAssertEqual(controller.status, .live)
        spy.emit("\u{1b}[1;32mready\u{1b}[0m\r\n$ ")
        controller.renderFrame()
        XCTAssertEqual(controller.terminalView.screenText, "ready\n$")

        controller.terminalView.insertText("l")
        controller.terminalView.insertText("\n")
        controller.terminalView.deleteBackward()
        XCTAssertEqual(spy.sent, [[UInt8(ascii: "l")], [0x0D], [0x7F]])

        // Application cursor mode changes what the arrow key bar sends.
        spy.emit("\u{1b}[?1h")
        controller.renderFrame()
        _ = controller.keyBar.buttons.first { $0.key.action == .key(.up) }?.accessibilityActivate()
        XCTAssertEqual(spy.sent.last, Array("\u{1b}OA".utf8))
        window.isHidden = true
    }

    func testControlLatchAppliesToTheNextKeyOnly() {
        let spy = SpyTerminalConnection()
        let controller = TerminalViewController(services: makeServices(local: true)) { spy }
        let window = host(controller)
        controller.connect()
        spy.state = .open
        let control = controller.keyBar.buttons.first { $0.key.action == .control }!
        _ = control.accessibilityActivate()
        XCTAssertTrue(controller.keyBar.isControlLatched)
        XCTAssertEqual(control.accessibilityValue, "On")
        controller.terminalView.insertText("c")
        XCTAssertEqual(spy.sent.last, [0x03])
        XCTAssertFalse(controller.keyBar.isControlLatched)
        controller.terminalView.insertText("c")
        XCTAssertEqual(spy.sent.last, [UInt8(ascii: "c")])

        _ = controller.keyBar.buttons.first { $0.key.action == .alt }!.accessibilityActivate()
        controller.terminalView.insertText("b")
        XCTAssertEqual(spy.sent.last, [0x1B, UInt8(ascii: "b")])

        _ = controller.keyBar.buttons.first { $0.key.action == .controlCode("c") }!.accessibilityActivate()
        XCTAssertEqual(spy.sent.last, [0x03])
        window.isHidden = true
    }

    func testBackgroundingClosesTheShellAndReconnectNeedsATap() {
        let spy = SpyTerminalConnection()
        let controller = TerminalViewController(services: makeServices(local: true)) { spy }
        let window = host(controller)
        controller.connect()
        spy.state = .open
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(spy.closes, 1)
        XCTAssertEqual(controller.status, .closed("Closed while rctl was in the background."))
        XCTAssertEqual(controller.statusView.status.actionTitle, "Reconnect")
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertEqual(spy.connects.count, 1, "no automatic reconnect")

        controller.connect()
        XCTAssertEqual(spy.connects.count, 2)
        window.isHidden = true
    }

    func testFailuresShowTheReasonAndOfferARetry() {
        let spy = SpyTerminalConnection()
        let controller = TerminalViewController(services: makeServices(local: true)) { spy }
        let window = host(controller)
        controller.connect()
        spy.state = .failed(.refused(status: 404))
        XCTAssertEqual(controller.status, .failed("This device's rctl version has no terminal."))
        XCTAssertEqual(controller.statusView.status.actionTitle, "Try again")
        window.isHidden = true
    }

    func testEndingTheSessionReleasesEverything() {
        let spy = SpyTerminalConnection()
        let services = makeServices(local: true)
        let controller = TerminalViewController(services: services) { spy }
        let window = host(controller)
        controller.connect()
        spy.state = .open
        XCTAssertNotNil(controller.engine)
        services.invalidate()
        XCTAssertTrue(controller.isTornDown)
        XCTAssertEqual(spy.closes, 1)
        XCTAssertNil(controller.engine)
        XCTAssertNil(controller.connection)
        XCTAssertNil(spy.onOutput, "no callback can reach a closed screen")
        controller.connect()
        XCTAssertEqual(spy.connects.count, 1, "a torn-down screen never reconnects")
        window.isHidden = true
    }

    func testScreenIsReleasedAfterTearDown() {
        weak var released: TerminalViewController?
        var window: UIWindow?
        do {
            let spy = SpyTerminalConnection()
            let controller = TerminalViewController(services: makeServices(local: true)) { spy }
            window = host(controller)
            controller.connect()
            spy.state = .open
            spy.emit("hello")
            controller.renderFrame()
            controller.tearDown()
            released = controller
        }
        window?.isHidden = true
        window = nil
        XCTAssertNil(released)
    }

    func testDemoShellRunsThroughTheRealEngine() {
        let controller = TerminalViewController(services: makeServices(local: true, demo: true)) {
            let demo = DemoTerminalConnection()
            demo.openDelay = 0
            return demo
        }
        let window = host(controller)
        controller.connect()
        XCTAssertEqual(controller.status, .live)
        controller.renderFrame()
        XCTAssertTrue(controller.terminalView.screenText.hasPrefix("Demo shell, not a device."))
        for character in "ls" { controller.terminalView.insertText(String(character)) }
        controller.terminalView.insertText("\n")
        controller.renderFrame()
        XCTAssertTrue(controller.terminalView.screenText.contains("Documents"))
        window.isHidden = true
    }

    func testPhoneAndPadWidthsFitTheGrid() {
        for size in [CGSize(width: 320, height: 568), CGSize(width: 390, height: 844), CGSize(width: 1180, height: 820)] {
            let spy = SpyTerminalConnection()
            let controller = TerminalViewController(services: makeServices(local: true)) { spy }
            let window = host(controller, size: size)
            controller.connect()
            let grid = spy.connects.first!
            let cell = controller.terminalView.metrics.cell
            XCTAssertLessThanOrEqual(CGFloat(grid.columns) * cell.width + 12, size.width, "\(size)")
            XCTAssertGreaterThanOrEqual(grid.rows, TerminalGridSize.rowRange.lowerBound)
            window.isHidden = true
        }
    }

    func testRotationResizesTheDeviceAfterTheLayoutSettles() throws {
        let spy = SpyTerminalConnection()
        let controller = TerminalViewController(services: makeServices(local: true)) { spy }
        let window = host(controller)
        controller.connect()
        spy.state = .open
        let portrait = try XCTUnwrap(controller.engine?.size)
        window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let landscape = try XCTUnwrap(controller.engine?.size)
        XCTAssertGreaterThan(landscape.columns, portrait.columns)
        XCTAssertTrue(spy.resizes.isEmpty, "the device hears about it once the layout settles")
        let settled = expectation(description: "resize sent")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        XCTAssertEqual(spy.resizes, [landscape])
        window.isHidden = true
    }

    func testKeyBarFitsAtPhoneWidthAndAccessibilitySizes() {
        for category in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
            let bar = TerminalKeyBar()
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            let height = TerminalKeyBar.keyHeight(for: traits)
            XCTAssertGreaterThanOrEqual(height, category.isAccessibilityCategory ? 44 : 36)
            bar.frame = CGRect(x: 0, y: 0, width: 320, height: height + 12)
            bar.layoutIfNeeded()
            var previousMaxX: CGFloat = 0
            for button in bar.buttons {
                XCTAssertGreaterThanOrEqual(button.frame.width, 44, button.key.accessibilityLabel)
                XCTAssertGreaterThanOrEqual(button.frame.minX, previousMaxX, "keys never overlap")
                XCTAssertNotNil(button.accessibilityLabel)
                previousMaxX = button.frame.maxX
            }
            XCTAssertEqual(Set(bar.buttons.map(\.key.accessibilityLabel)).count, bar.buttons.count, "labels are distinct")
        }
    }

    func testPasteWithNewlinesAsksFirst() {
        let spy = SpyTerminalConnection()
        let controller = TerminalViewController(services: makeServices(local: true)) { spy }
        let window = host(controller)
        controller.connect()
        spy.state = .open
        controller.paste("echo one", allowUnsafe: false)
        XCTAssertEqual(spy.sent.last, Array("echo one".utf8))
        let count = spy.sent.count
        controller.paste("echo one\necho two\n", allowUnsafe: false)
        XCTAssertEqual(spy.sent.count, count, "nothing is sent before the person confirms")
        controller.paste("echo one\necho two\n", allowUnsafe: true)
        XCTAssertEqual(spy.sent.count, count + 1)
        window.isHidden = true
    }
}

@MainActor
final class DemoTerminalConnectionTests: XCTestCase {
    func testDemoShellEchoesRunsCommandsAndExits() {
        let demo = DemoTerminalConnection()
        demo.openDelay = 0
        var states: [TerminalSocket.State] = []
        demo.onStateChange = { states.append($0) }
        XCTAssertFalse(demo.send([0x61]), "nothing is accepted before connecting")
        demo.connect(size: TerminalGridSize(columns: 80, rows: 24))
        XCTAssertEqual(states, [.connecting, .open])
        _ = demo.drainOutput(maxBytes: .max)

        XCTAssertTrue(demo.send(Array("é\u{7f}echo hi\r".utf8)))
        let text = demo.drainOutput(maxBytes: .max).reduce(Data(), +)
        let output = String(decoding: text, as: UTF8.self)
        XCTAssertTrue(output.contains("\u{8} \u{8}"))
        XCTAssertTrue(output.contains("hi\r\n"))

        XCTAssertTrue(demo.send([0x04]))
        XCTAssertEqual(demo.state, .closed)
        XCTAssertFalse(demo.send([0x61]))
    }
}

extension TerminalScreenTests {
    func testCtrlAndAltLatchesDoNotSurviveTheShell() {
        let spy = SpyTerminalConnection()
        let controller = TerminalViewController(services: makeServices(local: true)) { spy }
        let window = host(controller)
        controller.connect()
        spy.state = .open
        _ = controller.keyBar.buttons.first { $0.key.action == .control }!.accessibilityActivate()
        _ = controller.keyBar.buttons.first { $0.key.action == .alt }!.accessibilityActivate()
        XCTAssertTrue(controller.keyBar.isControlLatched)
        XCTAssertTrue(controller.keyBar.isAltLatched)

        spy.state = .closed
        XCTAssertFalse(controller.keyBar.isControlLatched, "closing the shell clears Ctrl")
        XCTAssertFalse(controller.keyBar.isAltLatched, "closing the shell clears Alt")

        // A latch set while disconnected does not reach the next shell.
        _ = controller.keyBar.buttons.first { $0.key.action == .control }!.accessibilityActivate()
        controller.connect()
        spy.state = .open
        XCTAssertFalse(controller.keyBar.isControlLatched)
        controller.terminalView.insertText("c")
        XCTAssertEqual(spy.sent.last, [UInt8(ascii: "c")], "no stale Ctrl on the first key")
        window.isHidden = true
    }

    func testStatusCardReadsOnlyWhatItShows() {
        let card = TerminalStatusView()
        card.apply(.connecting)
        XCTAssertEqual(card.accessibilityElements?.count, 1, "title only while connecting")
        card.apply(.closed("You closed this session."))
        XCTAssertEqual(card.accessibilityElements?.count, 3, "title, reason and Reconnect")
        card.apply(.unavailable("Available on a local network connection."))
        XCTAssertEqual(card.accessibilityElements?.count, 2, "no hidden button")
    }
}

// MARK: - Relay terminal

extension TerminalScreenTests {
    private func makeRelayServices(client: ControllerOperationsClient) -> RemoteDeviceServices {
        let open = RctlRealtimeChannelState.open
        return RemoteDeviceServices(
            http: nil, operations: client, realtime: RctlRealtimeSession { _ in }, deviceName: "Test device",
            featureContext: RemoteFeatureContext(
                isLocal: false, scopes: ["screen.view", "device.control", "terminal"],
                deviceFeatures: ["terminal.pty", "controller.operations_v1", "controller.terminal_v1"],
                channels: ["controller-operations": open, "controller-terminal": open], connected: true
            )
        )
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out: \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// The relay demo device behind both channels, through the real engine,
    /// screen and transport.
    func testRelayTerminalRunsThroughTheRealScreenAfterConfirmation() async throws {
        let device = RemoteRelayDemoOperations.makeDevice()
        let services = makeRelayServices(client: device.client)
        let auth = StubDeviceOwnerAuthentication(result: .authorized)
        let controller = TerminalViewController.make(services: services, authentication: auth, relayChannel: device.terminal)
        let window = host(controller)
        controller.connect()
        XCTAssertEqual(controller.status, .connecting)
        try await waitFor("live") { controller.status == .live }
        XCTAssertEqual(auth.reasons, ["open a root shell on “Test device”"])
        try await waitFor("greeting") {
            controller.renderFrame()
            return controller.terminalView.screenText.hasPrefix("Demo shell, not a device.")
        }
        for character in "ls" { controller.terminalView.insertText(String(character)) }
        controller.terminalView.insertText("\n")
        try await waitFor("ls output") {
            controller.renderFrame()
            return controller.terminalView.screenText.contains("Documents")
        }
        XCTAssertTrue(device.terminal.isShellOpen)

        // Leaving the screen hangs up the device shell.
        controller.tearDown()
        try await waitFor("hang-up") { !device.terminal.isShellOpen }
        window.isHidden = true
    }

    func testRelayConfirmationRefusedShowsWhyAndOffersARetry() async throws {
        let device = RemoteRelayDemoOperations.makeDevice()
        let services = makeRelayServices(client: device.client)
        let auth = StubDeviceOwnerAuthentication(result: .cancelled)
        let controller = TerminalViewController.make(services: services, authentication: auth, relayChannel: device.terminal)
        let window = host(controller)
        controller.connect()
        try await waitFor("failed") { if case .failed = controller.status { true } else { false } }
        XCTAssertEqual(controller.status, .failed("Confirm it is you to open the shell."))
        XCTAssertEqual(controller.statusView.status.actionTitle, "Try again")
        XCTAssertEqual(device.terminal.opens, 0)

        auth.result = .authorized
        controller.connect()
        try await waitFor("live") { controller.status == .live }
        XCTAssertEqual(auth.reasons.count, 2)
        XCTAssertEqual(device.terminal.opens, 1)
        controller.tearDown()
        window.isHidden = true
    }

    func testRelayBackgroundingHangsUpAndReconnectAsksAgain() async throws {
        let device = RemoteRelayDemoOperations.makeDevice()
        let services = makeRelayServices(client: device.client)
        let auth = StubDeviceOwnerAuthentication(result: .authorized)
        let controller = TerminalViewController.make(services: services, authentication: auth, relayChannel: device.terminal)
        let window = host(controller)
        controller.connect()
        try await waitFor("live") { controller.status == .live }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(controller.status, .closed("Closed while rctl was in the background."))
        try await waitFor("hang-up") { !device.terminal.isShellOpen }
        XCTAssertEqual(auth.reasons.count, 1, "no automatic reconnect")

        controller.connect()
        try await waitFor("live again") { controller.status == .live }
        XCTAssertEqual(auth.reasons.count, 2, "reconnecting asks for the owner again")
        XCTAssertEqual(device.terminal.opens, 2)

        // The session ending hangs up too.
        services.invalidate()
        XCTAssertTrue(controller.isTornDown)
        try await waitFor("hang-up at session end") { !device.terminal.isShellOpen }
        window.isHidden = true
    }
}
