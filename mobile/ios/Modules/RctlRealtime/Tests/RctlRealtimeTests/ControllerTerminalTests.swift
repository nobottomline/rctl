@preconcurrency import Foundation
@preconcurrency import LiveKitWebRTC
import RctlProtocol
import XCTest
@testable import RctlRealtime

/// An in-memory `controller-terminal` lane: records frames and lets tests
/// choose what a send returns.
final class MemoryTerminalLane: ControllerTerminalLane, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []
    private var endedEpochs: [UInt64] = []
    var result: ControllerTerminalSendResult = .sent

    var sent: [Data] {
        lock.lock(); defer { lock.unlock() }
        return frames
    }

    var ended: [UInt64] {
        lock.lock(); defer { lock.unlock() }
        return endedEpochs
    }

    func sendTerminalFrame(_ frame: Data, epoch: UInt64) -> ControllerTerminalSendResult {
        lock.lock(); defer { lock.unlock() }
        if result == .sent { frames.append(frame) }
        return result
    }

    func terminalAttachmentDidEnd(epoch: UInt64) {
        lock.lock(); defer { lock.unlock() }
        endedEpochs.append(epoch)
    }
}

/// Collects attachment events from any thread.
final class TerminalEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ControllerTerminalEvent] = []

    var events: [ControllerTerminalEvent] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func append(_ event: ControllerTerminalEvent) {
        lock.lock(); defer { lock.unlock() }
        recorded.append(event)
    }

    func wait(for event: ControllerTerminalEvent, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !events.contains(event) {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(event); got \(events)")
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

final class ControllerTerminalTests: XCTestCase {
    private func makeAttachment(limits: ControllerTerminalAttachment.Limits = .init())
        -> (ControllerTerminalAttachment, MemoryTerminalLane, TerminalEventLog) {
        let lane = MemoryTerminalLane()
        let log = TerminalEventLog()
        let attachment = ControllerTerminalAttachment(lane: lane, epoch: 7, limits: limits) { log.append($0) }
        return (attachment, lane, log)
    }

    // MARK: Golden frames (protocol/fixtures/controller-terminal-v1.json)

    private struct FixtureFrame {
        let data: Data
        let binary: Bool
    }

    private func fixtureCases() throws -> [(name: String, from: String, frames: [FixtureFrame], expect: [String: Any])] {
        let root = try JSONSerialization.jsonObject(with: ProtocolFixtures.data("fixtures/controller-terminal-v1.json")) as? [String: Any]
        let cases = try XCTUnwrap(root?["cases"] as? [[String: Any]])
        return try cases.map { item in
            let frames = try XCTUnwrap(item["frames"] as? [[String: Any]]).map { frame -> FixtureFrame in
                if let text = frame["text"] as? String { return FixtureFrame(data: Data(text.utf8), binary: false) }
                var data = Data(hex: frame["hex"] as? String ?? "")
                if let fill = frame["payload_fill"] as? [String: Any],
                   let byte = (fill["byte"] as? NSNumber)?.uint8Value, let count = (fill["count"] as? NSNumber)?.intValue {
                    data.append(Data(repeating: byte, count: count))
                }
                return FixtureFrame(data: data, binary: true)
            }
            return (try XCTUnwrap(item["name"] as? String), try XCTUnwrap(item["from"] as? String), frames,
                    try XCTUnwrap(item["expect"] as? [String: Any]))
        }
    }

    func testControllerFramesFollowTheGoldenFixtures() throws {
        let cases = try fixtureCases().filter { $0.from == "controller" }
        XCTAssertFalse(cases.isEmpty)
        for fixture in cases {
            let valid = fixture.expect["valid"] as? Bool == true
            for frame in fixture.frames {
                XCTAssertEqual(ControllerTerminalAttachment.isValidControllerFrame(frame.data, frameBytes: WireLimits.controllerTerminalFrameBytes),
                               valid, fixture.name)
                // A frame the device would drop is never sent.
                let (attachment, lane, _) = makeAttachment()
                XCTAssertEqual(attachment.send(frame.data), valid ? .sent : .closed, fixture.name)
                XCTAssertEqual(lane.sent, valid ? [frame.data] : [], fixture.name)
            }
        }
    }

    func testDeviceFramesFollowTheGoldenFixtures() throws {
        let cases = try fixtureCases().filter { $0.from == "device" }
        XCTAssertFalse(cases.isEmpty)
        for fixture in cases {
            let (attachment, _, log) = makeAttachment()
            for frame in fixture.frames { attachment.receive(frame.data, binary: frame.binary) }
            let output = attachment.drainOutput(maxBytes: .max).reduce(Data(), +)
            switch fixture.name {
            case "output", "largest-output":
                XCTAssertEqual(output, fixture.frames[0].data, fixture.name)
                XCTAssertEqual(log.events, [.output], fixture.name)
                XCTAssertFalse(attachment.isEnded)
            case "oversized-output":
                XCTAssertTrue(output.isEmpty)
                XCTAssertEqual(log.events, [.protocolViolation], fixture.name)
                XCTAssertTrue(attachment.isEnded)
            case "exit-status":
                XCTAssertEqual(log.events, [.exited(status: 0)])
            case "exit-by-signal":
                XCTAssertEqual(log.events, [.exited(status: nil)])
            case "exit-unknown-version":
                XCTAssertEqual(log.events, [], "an invalid text frame is dropped")
                XCTAssertFalse(attachment.isEnded)
            default:
                XCTFail("Unhandled fixture \(fixture.name)")
            }
        }
    }

    func testMalformedExitMessagesAreDropped() {
        for text in [#"{"v":1}"#, #"{"v":true,"exit":0}"#, #"{"v":1,"exit":"0"}"#, #"{"v":1,"exit":true}"#,
                     #"{"v":1,"exit":1.5}"#, "[1]", "exit", ""] {
            let (attachment, _, log) = makeAttachment()
            attachment.receive(Data(text.utf8), binary: false)
            XCTAssertEqual(log.events, [], text)
            XCTAssertFalse(attachment.isEnded, text)
        }
        let (attachment, _, log) = makeAttachment()
        attachment.receive(Data(#"{"v":1,"exit":130,"extra":"ignored"}"#.utf8), binary: false)
        XCTAssertEqual(log.events, [.exited(status: 130)])
    }

    // MARK: Output queue

    func testOutputIsAnnouncedOnceUntilDrainedAndKeptInOrder() {
        let (attachment, _, log) = makeAttachment()
        attachment.receive(Data("one".utf8), binary: true)
        attachment.receive(Data("two".utf8), binary: true)
        attachment.receive(Data(), binary: true)
        XCTAssertEqual(log.events, [.output])
        XCTAssertEqual(attachment.pendingOutputBytes, 6)
        XCTAssertEqual(attachment.drainOutput(maxBytes: 3), [Data("one".utf8)])
        attachment.receive(Data("three".utf8), binary: true)
        XCTAssertEqual(log.events, [.output], "still not drained empty")
        XCTAssertEqual(attachment.drainOutput(maxBytes: 100), [Data("two".utf8), Data("three".utf8)])
        attachment.receive(Data("four".utf8), binary: true)
        XCTAssertEqual(log.events, [.output, .output])
        XCTAssertEqual(attachment.drainOutput(maxBytes: 1), [Data("four".utf8)], "at least one frame")
        XCTAssertEqual(attachment.pendingOutputBytes, 0)
    }

    func testOutputBeyondTheBoundEndsTheAttachmentInsteadOfGrowing() {
        var limits = ControllerTerminalAttachment.Limits()
        limits.pendingOutputBytes = 40_000
        let (attachment, lane, log) = makeAttachment(limits: limits)
        let frame = Data(repeating: 0x2E, count: 16_384)
        attachment.receive(frame, binary: true)
        attachment.receive(frame, binary: true)
        XCTAssertEqual(attachment.pendingOutputBytes, 32_768)
        attachment.receive(frame, binary: true)
        XCTAssertEqual(log.events, [.output, .overflow])
        XCTAssertEqual(attachment.pendingOutputBytes, 0, "queued output is released")
        XCTAssertTrue(attachment.isEnded)
        XCTAssertEqual(lane.ended, [7])
        attachment.receive(frame, binary: true)
        XCTAssertEqual(attachment.pendingOutputBytes, 0, "nothing is accepted after the end")
        XCTAssertEqual(attachment.sendInput(Data("x".utf8)), .closed)
    }

    func testExitKeepsTheLastOutputButStopsInput() {
        let (attachment, lane, log) = makeAttachment()
        attachment.receive(Data("bye\r\n".utf8), binary: true)
        attachment.receive(Data(#"{"v":1,"exit":0}"#.utf8), binary: false)
        XCTAssertEqual(log.events, [.output, .exited(status: 0)])
        XCTAssertEqual(attachment.drainOutput(maxBytes: 100), [Data("bye\r\n".utf8)])
        XCTAssertEqual(attachment.sendInput(Data("ls".utf8)), .closed)
        XCTAssertTrue(lane.sent.isEmpty)
        attachment.receive(Data(#"{"v":1,"exit":1}"#.utf8), binary: false)
        XCTAssertEqual(log.events.count, 2, "one end only")
    }

    // MARK: Sending

    func testInputUsesTheLANFramingAndIsBounded() {
        let (attachment, lane, _) = makeAttachment()
        XCTAssertEqual(attachment.sendInput(Data("ls -la\r".utf8)), .sent)
        XCTAssertEqual(lane.sent.first, Data(hex: "016c73202d6c610d"))
        XCTAssertEqual(attachment.sendInput(Data()), .closed, "empty input is never sent")
        XCTAssertEqual(attachment.sendInput(Data(repeating: 0x61, count: 16_385)), .closed)
        XCTAssertEqual(attachment.send(Data(hex: "0200500018")), .sent)
        XCTAssertEqual(lane.sent.last, Data(hex: "0200500018"))
    }

    func testCongestionWakesTheSenderOnceTheBufferDrains() {
        let (attachment, lane, log) = makeAttachment()
        lane.result = .congested
        XCTAssertEqual(attachment.sendInput(Data("a".utf8)), .congested)
        attachment.bufferedAmountDidChange(200 * 1_024)
        XCTAssertEqual(log.events, [], "still above the low-water mark")
        attachment.bufferedAmountDidChange(64 * 1_024)
        XCTAssertEqual(log.events, [.writable])
        attachment.bufferedAmountDidChange(0)
        XCTAssertEqual(log.events, [.writable], "one wake-up per congestion")
        lane.result = .sent
        XCTAssertEqual(attachment.sendInput(Data("a".utf8)), .sent)
        attachment.bufferedAmountDidChange(0)
        XCTAssertEqual(log.events, [.writable], "no wake-up without a refused send")
    }

    func testDetachEndsSilentlyAndTellsTheLane() {
        let (attachment, lane, log) = makeAttachment()
        attachment.detach()
        attachment.detach()
        XCTAssertEqual(lane.ended, [7])
        XCTAssertEqual(log.events, [])
        XCTAssertEqual(attachment.sendInput(Data("x".utf8)), .closed)
        attachment.receive(Data("late".utf8), binary: true)
        XCTAssertEqual(attachment.pendingOutputBytes, 0)
    }

    func testConcurrentDeviceOutputAndDrainingStayConsistent() async {
        let (attachment, _, _) = makeAttachment()
        let frames = 2_000
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for index in 0..<frames { attachment.receive(Data([UInt8(index % 251)]), binary: true) }
            }
            group.addTask {
                var drained = 0
                while drained < frames {
                    drained += attachment.drainOutput(maxBytes: 64).count
                    await Task.yield()
                }
            }
        }
        XCTAssertEqual(attachment.pendingOutputBytes, 0)
    }

    // MARK: Session lane

    func testSessionOffersNoAttachmentWithoutAnOpenChannel() {
        let session = RctlRealtimeSession { _ in }
        XCTAssertFalse(session.isChannelOpen(ControllerOperationsContract.terminalChannel))
        XCTAssertNil(session.attachControllerTerminal { _ in })
    }

    func testTerminalLabelIsAcceptedAsAnAuxiliaryLane() {
        XCTAssertTrue(RealtimeAuxiliaryChannels.labels.contains(ControllerOperationsContract.terminalChannel))
    }

    /// Two in-process peers carry real `controller-terminal` frames; the
    /// lane follows the registry's generation exactly like the other lanes.
    func testFramesTravelOverARealChannelAndStopAtReset() async throws {
        let loopback = try await TerminalLoopback.connect()
        defer { loopback.close() }
        let auxiliary = RealtimeAuxiliaryChannels()
        XCTAssertEqual(auxiliary.adopt(loopback.controllerChannel, generation: auxiliary.currentGeneration), .adopted)
        loopback.onControllerMessage = { buffer in _ = auxiliary.deliver(buffer, from: loopback.controllerChannel) }

        let log = TerminalEventLog()
        let attachment = try XCTUnwrap(auxiliary.terminal.attach(limits: .init()) { log.append($0) })
        XCTAssertEqual(attachment.sendInput(Data("echo hi\r".utf8)), .sent)
        XCTAssertEqual(attachment.send(Data(hex: "0200500018")), .sent)
        let received = try await loopback.waitForDeviceMessages(2)
        XCTAssertEqual(received.map(\.data), [Data([1]) + Data("echo hi\r".utf8), Data(hex: "0200500018")])
        XCTAssertTrue(received.allSatisfy(\.isBinary))

        loopback.sendFromDevice(Data("hi\r\n".utf8), binary: true)
        try await log.wait(for: .output)
        XCTAssertEqual(attachment.drainOutput(maxBytes: 100), [Data("hi\r\n".utf8)])
        loopback.sendFromDevice(Data(#"{"v":1,"exit":0}"#.utf8), binary: false)
        try await log.wait(for: .exited(status: 0))

        // A second attachment, then a reset: nothing reaches either any more.
        let second = try XCTUnwrap(auxiliary.terminal.attach(limits: .init()) { log.append($0) })
        auxiliary.reset()
        try await log.wait(for: .closed)
        XCTAssertEqual(second.sendInput(Data("x".utf8)), .closed)
        XCTAssertNil(auxiliary.terminal.attach(limits: .init()) { _ in }, "a reset lane has no channel")
        loopback.sendFromDevice(Data("late".utf8), binary: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(second.pendingOutputBytes, 0)
    }

    func testANewAttachmentEndsThePreviousOne() async throws {
        let loopback = try await TerminalLoopback.connect()
        defer { loopback.close() }
        let auxiliary = RealtimeAuxiliaryChannels()
        XCTAssertEqual(auxiliary.adopt(loopback.controllerChannel, generation: auxiliary.currentGeneration), .adopted)
        let firstLog = TerminalEventLog()
        let first = try XCTUnwrap(auxiliary.terminal.attach(limits: .init()) { firstLog.append($0) })
        let second = try XCTUnwrap(auxiliary.terminal.attach(limits: .init()) { _ in })
        XCTAssertEqual(firstLog.events, [.closed])
        XCTAssertEqual(first.sendInput(Data("x".utf8)), .closed, "the old epoch cannot write")
        XCTAssertEqual(second.sendInput(Data("y".utf8)), .sent)
        second.detach()
        XCTAssertEqual(second.sendInput(Data("z".utf8)), .closed)
        let received = try await loopback.waitForDeviceMessages(1)
        XCTAssertEqual(received.map(\.data), [Data([1, UInt8(ascii: "y")])])
    }

    // MARK: Operations

    func testOpenIssuesATokenForTheExactSizeFirst() async throws {
        let (client, peer) = makeOperationsClient { request in
            if request.op == "confirmation.issue" {
                return #"{"id":\#(request.id),"result":{"token":"tok-9","expires_in":30}}"#
            }
            return #"{"id":\#(request.id),"result":{"ok":true}}"#
        }
        try await client.openTerminal(columns: 80, rows: 24)
        let requests = peer.requests
        XCTAssertEqual(requests.map(\.op), ["confirmation.issue", "terminal.open"])
        XCTAssertEqual(requests[0].args["operation"] as? String, "terminal.open")
        XCTAssertEqual(requests[0].args["args"] as? [String: Int], ["cols": 80, "rows": 24])
        XCTAssertEqual(requests[1].args["cols"] as? Int, 80)
        XCTAssertEqual(requests[1].args["rows"] as? Int, 24)
        XCTAssertEqual(requests[1].args["token"] as? String, "tok-9")
    }

    func testOpenRefusesSizesOutsideTheContractWithoutSending() async throws {
        let (client, peer) = makeOperationsClient()
        for (columns, rows) in [(19, 24), (501, 24), (80, 4), (80, 201)] {
            await assertRefused(.invalidArgument) { try await client.openTerminal(columns: columns, rows: rows) }
            await assertRefused(.invalidArgument) { try await client.resizeTerminal(columns: columns, rows: rows) }
        }
        XCTAssertTrue(peer.requests.isEmpty)
    }

    func testTerminalRefusalsKeepTheirCodes() async throws {
        for code in ["terminal_limit", "terminal_already_open", "permission_denied", "invalid_or_expired_confirmation",
                     "operation_unavailable", "access_ended"] {
            let (client, _) = makeOperationsClient { request in
                if request.op == "confirmation.issue" {
                    return #"{"id":\#(request.id),"result":{"token":"tok","expires_in":30}}"#
                }
                return #"{"id":\#(request.id),"error":"\#(code)"}"#
            }
            do {
                try await client.openTerminal(columns: 80, rows: 24)
                XCTFail("Expected \(code)")
            } catch {
                XCTAssertEqual((error as? ControllerOperationError)?.code?.rawValue, code)
            }
        }
        // A scope refusal while issuing never reaches terminal.open.
        let (client, peer) = makeOperationsClient { #"{"id":\#($0.id),"error":"permission_denied"}"# }
        await assertRefused(.permissionDenied) { try await client.openTerminal(columns: 80, rows: 24) }
        XCTAssertEqual(peer.requests.map(\.op), ["confirmation.issue"])
    }

    func testResizeCloseAndStatus() async throws {
        let (client, peer) = makeOperationsClient { request in
            switch request.op {
            case "terminal.status": #"{"id":\#(request.id),"result":{"open":false,"exit":127}}"#
            case "terminal.resize": #"{"id":\#(request.id),"error":"terminal_not_open"}"#
            default: #"{"id":\#(request.id),"result":{"ok":true}}"#
            }
        }
        try await client.closeTerminal()
        let status = try await client.terminalStatus()
        XCTAssertEqual(status, ControllerTerminalStatus(open: false, exit: 127))
        await assertRefused(.terminalNotOpen) { try await client.resizeTerminal(columns: 100, rows: 30) }
        XCTAssertEqual(peer.requests.map(\.op), ["terminal.close", "terminal.status", "terminal.resize"])
        XCTAssertNil(peer.requests[0].args["token"], "closing needs no confirmation")
    }

    private func assertRefused<T>(_ code: ControllerOperationErrorCode, file: StaticString = #filePath, line: UInt = #line,
                                  _ work: () async throws -> T) async {
        do {
            _ = try await work()
            XCTFail("Expected \(code.rawValue)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ControllerOperationError, .refused(code), file: file, line: line)
        }
    }
}

extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}

// MARK: - Loopback peers

/// A device-side and a controller-side peer in one process, connected over
/// loopback ICE with the device creating `controller-terminal`, as rctld does.
final class TerminalLoopback: NSObject, @unchecked Sendable {
    struct Message {
        let data: Data
        let isBinary: Bool
    }

    private let factory = RctlPeerConnectionFactory()
    private var device: LKRTCPeerConnection!
    private var controller: LKRTCPeerConnection!
    private var deviceChannel: LKRTCDataChannel!
    private(set) var controllerChannel: LKRTCDataChannel!
    private let deviceDelegate = LoopbackPeerDelegate()
    private let controllerDelegate = LoopbackPeerDelegate()
    private let lock = NSLock()
    private var deviceMessages: [Message] = []
    private var controllerHandler: (@Sendable (LKRTCDataBuffer) -> Void)?

    var onControllerMessage: (@Sendable (LKRTCDataBuffer) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return controllerHandler }
        set { lock.lock(); controllerHandler = newValue; lock.unlock() }
    }

    static func connect() async throws -> TerminalLoopback {
        let loopback = TerminalLoopback()
        try await loopback.start()
        return loopback
    }

    private func start() async throws {
        device = try factory.makePeerConnection(delegate: deviceDelegate)
        controller = try factory.makePeerConnection(delegate: controllerDelegate)
        let configuration = LKRTCDataChannelConfiguration()
        configuration.isOrdered = true
        deviceChannel = try XCTUnwrap(device.dataChannel(forLabel: RealtimeTerminalLane.label, configuration: configuration))
        let deviceSink = ChannelSink { [weak self] buffer in
            guard let self else { return }
            self.lock.lock()
            self.deviceMessages.append(Message(data: buffer.data, isBinary: buffer.isBinary))
            self.lock.unlock()
        }
        deviceDelegate.channelSinks.append(deviceSink)
        deviceChannel.delegate = deviceSink
        // Candidates wait until the receiving side has its remote description.
        let toController = CandidateRelay()
        let toDevice = CandidateRelay()
        deviceDelegate.onCandidate = { toController.forward($0) }
        controllerDelegate.onCandidate = { toDevice.forward($0) }

        let opened = OpenedChannel()
        let controllerSink = ChannelSink { [weak self] buffer in self?.onControllerMessage?(buffer) }
        controllerDelegate.channelSinks.append(controllerSink)
        controllerDelegate.onChannel = { channel in
            channel.delegate = controllerSink
            opened.set(channel)
        }

        let offer = try await Self.offer(device)
        try await Self.setLocal(offer, on: device)
        try await Self.setRemote(offer, on: controller)
        toController.attach(controller)
        let answer = try await Self.answer(controller)
        try await Self.setLocal(answer, on: controller)
        try await Self.setRemote(answer, on: device)
        toDevice.attach(device)

        let deadline = Date().addingTimeInterval(10)
        while opened.channel?.readyState != .open || deviceChannel.readyState != .open {
            guard Date() < deadline else { throw CocoaError(.featureUnsupported) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        controllerChannel = opened.channel
    }

    func sendFromDevice(_ data: Data, binary: Bool) {
        deviceChannel.sendData(LKRTCDataBuffer(data: data, isBinary: binary))
    }

    func waitForDeviceMessages(_ count: Int, timeout: TimeInterval = 5) async throws -> [Message] {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let messages = receivedByDevice()
            if messages.count >= count { return messages }
            guard Date() < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func close() {
        deviceChannel?.close()
        controllerChannel?.close()
        device?.close()
        controller?.close()
    }

    private func receivedByDevice() -> [Message] {
        lock.lock(); defer { lock.unlock() }
        return deviceMessages
    }

    private static let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    private static func offer(_ peer: LKRTCPeerConnection) async throws -> LKRTCSessionDescription {
        let box = DescriptionBox()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.offer(for: constraints) { description, error in box.finish(description, error, continuation) }
        }
        return try XCTUnwrap(box.value)
    }

    private static func answer(_ peer: LKRTCPeerConnection) async throws -> LKRTCSessionDescription {
        let box = DescriptionBox()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.answer(for: constraints) { description, error in box.finish(description, error, continuation) }
        }
        return try XCTUnwrap(box.value)
    }

    private static func setLocal(_ description: LKRTCSessionDescription, on peer: LKRTCPeerConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.setLocalDescription(description) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    private static func setRemote(_ description: LKRTCSessionDescription, on peer: LKRTCPeerConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(description) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}

private final class CandidateRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [LKRTCIceCandidate] = []
    private var target: LKRTCPeerConnection?

    func forward(_ candidate: LKRTCIceCandidate) {
        lock.lock()
        guard let target else {
            pending.append(candidate)
            lock.unlock()
            return
        }
        lock.unlock()
        target.add(candidate) { _ in }
    }

    func attach(_ peer: LKRTCPeerConnection) {
        lock.lock()
        target = peer
        let queued = pending
        pending.removeAll()
        lock.unlock()
        queued.forEach { peer.add($0) { _ in } }
    }
}

private final class DescriptionBox: @unchecked Sendable {
    var value: LKRTCSessionDescription?

    func finish(_ description: LKRTCSessionDescription?, _ error: Error?, _ continuation: CheckedContinuation<Void, Error>) {
        if let description {
            value = description
            continuation.resume()
        } else {
            continuation.resume(throwing: error ?? CocoaError(.featureUnsupported))
        }
    }
}

private final class OpenedChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: LKRTCDataChannel?
    var channel: LKRTCDataChannel? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
    func set(_ channel: LKRTCDataChannel) {
        lock.lock(); stored = channel; lock.unlock()
    }
}

private final class ChannelSink: NSObject, LKRTCDataChannelDelegate, @unchecked Sendable {
    let onMessage: @Sendable (LKRTCDataBuffer) -> Void
    init(onMessage: @escaping @Sendable (LKRTCDataBuffer) -> Void) { self.onMessage = onMessage }
    func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {}
    func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) { onMessage(buffer) }
}

private final class LoopbackPeerDelegate: NSObject, LKRTCPeerConnectionDelegate, @unchecked Sendable {
    var onCandidate: ((LKRTCIceCandidate) -> Void)?
    var onChannel: ((LKRTCDataChannel) -> Void)?
    var channelSinks: [ChannelSink] = []

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) { onCandidate?(candidate) }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) { onChannel?(dataChannel) }
}
