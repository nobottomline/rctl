import RctlProtocol
import RctlRealtime
import RctlTerminal
import XCTest
@testable import Rctl

/// An in-memory `controller-terminal` channel: records frames and lets tests
/// play the device.
final class FakeTerminalChannel: RemoteTerminalChannel, ControllerTerminalLane, @unchecked Sendable {
    private let lock = NSLock()
    private var current: ControllerTerminalAttachment?
    private var epoch: UInt64 = 0
    private var recorded: [Data] = []
    private var attachCount = 0
    var isOpen = true

    var attachment: ControllerTerminalAttachment? {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    var frames: [Data] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    private var outputLimit = 0
    var attachedOutputLimit: Int {
        lock.lock(); defer { lock.unlock() }
        return outputLimit
    }

    var attaches: Int {
        lock.lock(); defer { lock.unlock() }
        return attachCount
    }

    func attachControllerTerminal(limits: ControllerTerminalAttachment.Limits,
                                  events: @escaping ControllerTerminalAttachment.EventHandler) -> ControllerTerminalAttachment? {
        lock.lock()
        guard isOpen else {
            lock.unlock()
            return nil
        }
        epoch &+= 1
        attachCount += 1
        outputLimit = limits.pendingOutputBytes
        let next = ControllerTerminalAttachment(lane: self, epoch: epoch, limits: limits, events: events)
        current = next
        lock.unlock()
        return next
    }

    func sendTerminalFrame(_ frame: Data, epoch expected: UInt64) -> ControllerTerminalSendResult {
        lock.lock(); defer { lock.unlock() }
        guard expected == epoch, current != nil else { return .closed }
        recorded.append(frame)
        return .sent
    }

    func terminalAttachmentDidEnd(epoch ended: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard current?.epoch == ended else { return }
        current = nil
        epoch &+= 1
    }

    func deviceSends(_ text: String) {
        attachment?.receive(Data(text.utf8), binary: true)
    }

    func deviceExits(_ status: Int?) {
        attachment?.receive(Data("{\"v\":1,\"exit\":\(status.map(String.init) ?? "null")}".utf8), binary: false)
    }

    func dropChannel() {
        lock.lock()
        let previous = current
        current = nil
        epoch &+= 1
        lock.unlock()
        previous?.laneDidClose()
    }
}

private let issuedToken = #"{"token":"tok-1","expires_in":30}"#

@MainActor
final class RelayTerminalConnectionTests: XCTestCase {
    private func makeConnection(
        authentication: DeviceOwnerAuthenticating = StubDeviceOwnerAuthentication(result: .authorized),
        available: Bool = true,
        limits: ControllerTerminalAttachment.Limits = .init(),
        responder: (@Sendable (RemoteFakeOperationsPeer.Request) -> String?)? = nil
    ) -> (RelayTerminalConnection, RemoteFakeOperationsPeer, FakeTerminalChannel) {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient(responder ?? { request in
            request.op == "confirmation.issue" ? issuedToken : #"{"ok":true}"#
        })
        let channel = FakeTerminalChannel()
        let connection = RelayTerminalConnection(operations: client, channel: channel, authentication: authentication,
                                                 deviceName: "Lab iPad", isAvailable: { available },
                                                 attachmentLimits: limits)
        return (connection, peer, channel)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out: \(what)")
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func open(_ connection: RelayTerminalConnection, size: TerminalGridSize = .init(columns: 80, rows: 24)) async throws {
        connection.connect(size: size)
        try await waitUntil("open") { connection.state == .open }
    }

    // MARK: Confirmation at the point of use

    func testCancelledConfirmationSendsNothing() async throws {
        let auth = StubDeviceOwnerAuthentication(result: .cancelled)
        let (connection, peer, channel) = makeConnection(authentication: auth)
        var states: [TerminalSocket.State] = []
        connection.onStateChange = { states.append($0) }
        connection.connect(size: .init(columns: 80, rows: 24))
        XCTAssertEqual(connection.state, .connecting)
        try await waitUntil("failed") { if case .failed = connection.state { true } else { false } }
        XCTAssertEqual(connection.failureDetail, "Confirm it is you to open the shell.")
        XCTAssertEqual(auth.reasons, ["open a root shell on “Lab iPad”"])
        XCTAssertTrue(peer.requests.isEmpty, "no token is requested without the owner")
        XCTAssertEqual(channel.attaches, 0)
        XCTAssertEqual(states.count, 2)
    }

    func testFailedConfirmationShowsWhy() async throws {
        let auth = StubDeviceOwnerAuthentication(result: .failed("Face ID or Touch ID is locked."))
        let (connection, peer, _) = makeConnection(authentication: auth)
        connection.connect(size: .init(columns: 80, rows: 24))
        try await waitUntil("failed") { if case .failed = connection.state { true } else { false } }
        XCTAssertEqual(connection.failureDetail, "Face ID or Touch ID is locked.")
        XCTAssertTrue(peer.requests.isEmpty)
    }

    func testClosingWhileConfirmingDismissesThePromptAndSendsNothing() async throws {
        let auth = HeldDeviceOwnerAuthentication()
        let (connection, peer, channel) = makeConnection(authentication: auth)
        connection.connect(size: .init(columns: 80, rows: 24))
        try await waitUntil("prompt") { auth.isPrompting }
        connection.close()
        XCTAssertEqual(connection.state, .closed)
        try await waitUntil("prompt dismissed") { auth.cancellations == 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(peer.requests.isEmpty)
        XCTAssertEqual(channel.attaches, 0)
        XCTAssertEqual(connection.state, .closed, "a late answer cannot reopen")
    }

    // MARK: Opening

    func testOpenIssuesATokenForTheSizeThenRunsTheLANFraming() async throws {
        let (connection, peer, channel) = makeConnection()
        var outputs = 0
        connection.onOutput = { outputs += 1 }
        try await open(connection)
        XCTAssertEqual(peer.operations, ["confirmation.issue", "terminal.open"])
        XCTAssertEqual(peer.requests[0].args["operation"] as? String, "terminal.open")
        XCTAssertEqual(peer.requests[0].args["args"] as? [String: Int], ["cols": 80, "rows": 24])
        XCTAssertEqual(peer.requests[1].args["token"] as? String, "tok-1")
        XCTAssertEqual(peer.requests[1].args["cols"] as? Int, 80)
        try await waitUntil("resize frame") { !channel.frames.isEmpty }
        XCTAssertEqual(channel.frames.first, Data([2, 0, 80, 0, 24]))

        XCTAssertTrue(connection.send(Array("ls\r".utf8)))
        try await waitUntil("input frame") { channel.frames.count == 2 }
        XCTAssertEqual(channel.frames.last, Data([1]) + Data("ls\r".utf8))

        channel.deviceSends("Documents\r\n")
        try await waitUntil("output") { outputs == 1 }
        XCTAssertEqual(connection.drainOutput(maxBytes: 1_024), [Data("Documents\r\n".utf8)])

        connection.resize(.init(columns: 100, rows: 30))
        try await waitUntil("resize") { channel.frames.count == 3 }
        XCTAssertEqual(channel.frames.last, Data([2, 0, 100, 0, 30]))
    }

    func testOutputPrintedBeforeTheReplyIsKept() async throws {
        let box = ChannelBox()
        let (connection, _, channel) = makeConnection { request in
            switch request.op {
            case "confirmation.issue": return issuedToken
            case "terminal.open":
                box.channel?.deviceSends("/var/root # ")
                return #"{"ok":true}"#
            default: return #"{"ok":true}"#
            }
        }
        box.channel = channel
        try await open(connection)
        try await waitUntil("prompt") { connection.hasPendingOutput }
        XCTAssertEqual(connection.drainOutput(maxBytes: 1_024), [Data("/var/root # ".utf8)])
    }

    func testRefusalsExplainWhyAndDetach() async throws {
        let cases: [(String, String)] = [
            ("terminal_limit", "The device already runs as many root shells as it allows. Close one and try again."),
            ("permission_denied", "This controller is not allowed to use the terminal."),
            ("operation_unavailable", "The device does not offer a terminal over the relay."),
            ("invalid_or_expired_confirmation", "The confirmation expired before the shell opened. Try again."),
            ("access_ended", "Access to the device ended. Reconnect to continue."),
        ]
        for (code, message) in cases {
            let (connection, peer, channel) = makeConnection { request in
                request.op == "confirmation.issue" ? issuedToken : "error:\(code)"
            }
            connection.connect(size: .init(columns: 80, rows: 24))
            try await waitUntil(code) { if case .failed = connection.state { true } else { false } }
            XCTAssertEqual(connection.failureDetail, message, code)
            XCTAssertEqual(peer.operations, ["confirmation.issue", "terminal.open"], code)
            XCTAssertNil(channel.attachment, "\(code): the attachment ends with the attempt")
        }
    }

    func testAnAlreadyOpenShellIsHungUpSoTheNextAttemptWorks() async throws {
        let (connection, peer, _) = makeConnection { request in
            switch request.op {
            case "confirmation.issue": issuedToken
            case "terminal.open": "error:terminal_already_open"
            default: #"{"ok":true}"#
            }
        }
        connection.connect(size: .init(columns: 80, rows: 24))
        try await waitUntil("failed") { if case .failed = connection.state { true } else { false } }
        XCTAssertEqual(connection.failureDetail, "The previous shell was still closing. Try again.")
        try await waitUntil("close") { peer.operations.last == "terminal.close" }
    }

    func testScopeRefusalWhileIssuingNeverOpens() async throws {
        let (connection, peer, _) = makeConnection { _ in "error:permission_denied" }
        connection.connect(size: .init(columns: 80, rows: 24))
        try await waitUntil("failed") { if case .failed = connection.state { true } else { false } }
        XCTAssertEqual(peer.operations, ["confirmation.issue"])
        XCTAssertEqual(connection.failureDetail, "This controller is not allowed to use the terminal.")
    }

    func testClosedChannelOrLostCapabilityFailsWithoutOperations() async throws {
        let (closedChannel, peer, channel) = makeConnection()
        channel.isOpen = false
        closedChannel.connect(size: .init(columns: 80, rows: 24))
        try await waitUntil("failed") { if case .failed = closedChannel.state { true } else { false } }
        XCTAssertEqual(closedChannel.failureDetail, "The terminal channel is not open. Reconnect the session and try again.")
        XCTAssertTrue(peer.requests.isEmpty)

        let (unavailable, otherPeer, otherChannel) = makeConnection(available: false)
        unavailable.connect(size: .init(columns: 80, rows: 24))
        try await waitUntil("failed") { if case .failed = unavailable.state { true } else { false } }
        XCTAssertTrue(otherPeer.requests.isEmpty)
        XCTAssertEqual(otherChannel.attaches, 0)
    }

    // MARK: Lifecycle

    func testClosingHangsUpTheShellAndStopsInput() async throws {
        let (connection, peer, channel) = makeConnection()
        try await open(connection)
        connection.close()
        XCTAssertEqual(connection.state, .closed)
        XCTAssertNil(channel.attachment, "detached at once")
        XCTAssertFalse(connection.send(Array("x".utf8)))
        try await waitUntil("terminal.close") { peer.operations.last == "terminal.close" }
        channel.deviceSends("late")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(connection.hasPendingOutput)
        connection.close()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(peer.operations.filter { $0 == "terminal.close" }.count, 1, "one hang-up per shell")
    }

    func testExitIsACloseWithoutAHangUp() async throws {
        let (connection, peer, channel) = makeConnection()
        try await open(connection)
        channel.deviceSends("exit\r\n")
        channel.deviceExits(0)
        try await waitUntil("closed") { connection.state == .closed }
        XCTAssertEqual(connection.drainOutput(maxBytes: 1_024), [Data("exit\r\n".utf8)], "the last output still shows")
        connection.close()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(peer.operations.contains("terminal.close"), "the device already reaped the shell")
    }

    func testLostChannelFailsAndHangsUp() async throws {
        let (connection, peer, channel) = makeConnection()
        try await open(connection)
        channel.dropChannel()
        try await waitUntil("failed") { connection.state == .failed(.connectionLost) }
        XCTAssertEqual(connection.failureDetail, "The terminal channel closed. Reconnect the session and try again.")
        try await waitUntil("terminal.close") { peer.operations.last == "terminal.close" }
    }

    func testDefaultConnectionAllowsEightMiBOfPendingOutput() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            request.op == "confirmation.issue" ? issuedToken : #"{"ok":true}"#
        }
        let channel = FakeTerminalChannel()
        let connection = RelayTerminalConnection(operations: client, channel: channel,
                                                 authentication: StubDeviceOwnerAuthentication(result: .authorized),
                                                 deviceName: "Lab iPad", isAvailable: { true })
        defer { connection.close() }
        try await open(connection)
        XCTAssertEqual(peer.operations.last, "terminal.open")
        XCTAssertEqual(channel.attachedOutputLimit, 8 * 1_024 * 1_024)
    }

    func testOutputBeyondTheBoundFailsInsteadOfGrowing() async throws {
        var limits = ControllerTerminalAttachment.Limits()
        limits.pendingOutputBytes = 32
        let box = ChannelBox()
        let (connection, _, channel) = makeConnection(limits: limits) { request in
            if request.op == "terminal.open" { box.channel?.deviceSends(String(repeating: "x", count: 64)) }
            return request.op == "confirmation.issue" ? issuedToken : #"{"ok":true}"#
        }
        box.channel = channel
        connection.connect(size: .init(columns: 80, rows: 24))
        try await waitUntil("failed") { connection.state == .failed(.connectionLost) }
        XCTAssertEqual(connection.failureDetail, "The terminal fell behind the device output. Reconnect to continue.")
    }

    func testReconnectingAsksAgainAndSpendsANewToken() async throws {
        let auth = StubDeviceOwnerAuthentication(result: .authorized)
        let counter = TokenCounter()
        let (connection, peer, _) = makeConnection(authentication: auth) { request in
            request.op == "confirmation.issue" ? #"{"token":"tok-\#(counter.next())","expires_in":30}"# : #"{"ok":true}"#
        }
        try await open(connection)
        connection.close()
        try await waitUntil("hung up") { peer.operations.last == "terminal.close" }
        try await open(connection)
        XCTAssertEqual(auth.reasons.count, 2, "every open asks for the owner")
        let tokens = peer.requests.filter { $0.op == "terminal.open" }.compactMap { $0.args["token"] as? String }
        XCTAssertEqual(tokens, ["tok-1", "tok-2"])
        XCTAssertEqual(peer.operations, ["confirmation.issue", "terminal.open", "terminal.close", "confirmation.issue", "terminal.open"])
    }

    func testASizeChangeWhileConfirmingIsTheSizeThatOpens() async throws {
        let auth = HeldDeviceOwnerAuthentication()
        let (connection, peer, channel) = makeConnection(authentication: auth)
        connection.connect(size: .init(columns: 80, rows: 24))
        try await waitUntil("prompt") { auth.isPrompting }
        connection.resize(.init(columns: 120, rows: 40))
        auth.answer(.authorized)
        try await waitUntil("open") { connection.state == .open }
        XCTAssertEqual(peer.requests.last?.args["cols"] as? Int, 120)
        try await waitUntil("resize frame") { !channel.frames.isEmpty }
        XCTAssertEqual(channel.frames.first, Data([2, 0, 120, 0, 40]))
    }
}

private final class ChannelBox: @unchecked Sendable {
    var channel: FakeTerminalChannel?
}

private final class TokenCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}
