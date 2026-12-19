import Foundation
import XCTest
@testable import RctlTerminal

@MainActor
final class TerminalSocketTests: XCTestCase {
    private var transports: [FakeTransport] = []
    private let request = URLRequest(url: URL(string: "ws://192.0.2.10:8080/ws/term?cols=80&rows=24")!)

    private func makeSocket(_ limits: TerminalSocket.Limits = .init()) -> TerminalSocket {
        TerminalSocket(limits: limits) { [unowned self] _, _ in
            let transport = FakeTransport()
            self.transports.append(transport)
            return transport
        }
    }

    private func openSocket(_ limits: TerminalSocket.Limits = .init(), size: TerminalGridSize = .init(columns: 80, rows: 24)) -> (TerminalSocket, FakeTransport) {
        let socket = makeSocket(limits)
        socket.connect(request, size: size)
        let transport = transports.last!
        transport.emit(.opened)
        return (socket, transport)
    }

    func testOpeningSendsTheCurrentSizeFirst() {
        let socket = makeSocket()
        var states: [TerminalSocket.State] = []
        socket.onStateChange = { states.append($0) }
        socket.connect(request, size: TerminalGridSize(columns: 300, rows: 200))
        XCTAssertEqual(socket.state, .connecting)
        XCTAssertFalse(socket.send(input: Array("early".utf8)), "input before open is refused")

        transports[0].emit(.opened)
        XCTAssertEqual(socket.state, .open)
        XCTAssertEqual(states, [.connecting, .open])
        XCTAssertEqual(transports[0].sent, [Data([2, 0x01, 0x2C, 0x00, 0xC8])])
        XCTAssertEqual(transports[0].pendingReceives, 1, "reading starts once open")
    }

    func testInputIsFramedAndSentInOrderOneAtATime() {
        let (socket, transport) = openSocket()
        transport.completeSend() // resize
        XCTAssertTrue(socket.send(input: Array("ls".utf8)))
        XCTAssertTrue(socket.send(input: [0x0D]))
        XCTAssertEqual(transport.sent.count, 2, "the second input waits for the first")
        XCTAssertEqual(transport.sent[1], Data([1]) + Data("ls".utf8))
        transport.completeSend()
        XCTAssertEqual(transport.sent.last, Data([1, 0x0D]))
        transport.completeSend()
        XCTAssertEqual(socket.outboundBytes, 0)
    }

    func testResizesWaitingToBeSentAreCoalesced() {
        let (socket, transport) = openSocket()
        // The initial resize is still in flight.
        socket.resize(TerminalGridSize(columns: 100, rows: 30))
        socket.resize(TerminalGridSize(columns: 110, rows: 31))
        socket.resize(TerminalGridSize(columns: 120, rows: 32))
        transport.completeSend()
        XCTAssertEqual(transport.sent.count, 2)
        XCTAssertEqual(transport.sent[1], TerminalFraming.resizeFrame(TerminalGridSize(columns: 120, rows: 32)))
        transport.completeSend()
        socket.resize(TerminalGridSize(columns: 120, rows: 32))
        XCTAssertEqual(transport.sent.count, 2, "an unchanged size is not sent again")
    }

    func testOutboundQueueIsBounded() {
        var limits = TerminalSocket.Limits()
        limits.outboundBytes = 100
        let (socket, transport) = openSocket(limits)
        XCTAssertTrue(socket.send(input: [UInt8](repeating: 0x61, count: 60)))
        XCTAssertFalse(socket.send(input: [UInt8](repeating: 0x61, count: 60)))
        XCTAssertEqual(socket.outboundBytes, 61)
        transport.completeSend() // resize
        transport.completeSend() // first input
        XCTAssertTrue(socket.send(input: [UInt8](repeating: 0x61, count: 60)))
    }

    func testInboundIsQueuedAndReadingPausesWhenFull() {
        var limits = TerminalSocket.Limits()
        limits.inboundBytes = 10
        let (socket, transport) = openSocket(limits)
        var notified = 0
        socket.onInbound = { notified += 1 }

        transport.deliver(Data(repeating: 0x41, count: 6))
        XCTAssertEqual(notified, 1)
        XCTAssertEqual(transport.pendingReceives, 1)
        transport.deliver(Data(repeating: 0x42, count: 6))
        XCTAssertEqual(notified, 1, "only the empty-to-filled change notifies")
        XCTAssertEqual(transport.pendingReceives, 0, "reading stops past the limit")

        let first = socket.drainInbound(maxBytes: 6)
        XCTAssertEqual(first, [Data(repeating: 0x41, count: 6)])
        XCTAssertEqual(transport.pendingReceives, 1, "draining resumes reading")
        XCTAssertEqual(socket.drainInbound(maxBytes: 1).count, 1, "at least one chunk is returned")
        XCTAssertEqual(socket.inboundBytes, 0)
    }

    func testHeadIndexQueuesCompactCleanlyOverLargeInboundAndOutboundBursts() {
        var limits = TerminalSocket.Limits()
        limits.inboundBytes = 256 * 1024
        limits.outboundBytes = 256 * 1024
        let (socket, transport) = openSocket(limits)
        transport.completeSend() // initial resize

        // Deliver 300 inbound chunks and drain in small slices to exercise compaction multiple times.
        for i in 0..<300 {
            transport.deliver(Data([UInt8(i & 0xFF), UInt8((i >> 8) & 0xFF)]))
        }
        var drained: [Data] = []
        while socket.inboundBytes > 0 {
            drained.append(contentsOf: socket.drainInbound(maxBytes: 10))
        }
        XCTAssertEqual(drained.count, 300)
        for i in 0..<300 {
            XCTAssertEqual(drained[i], Data([UInt8(i & 0xFF), UInt8((i >> 8) & 0xFF)]))
        }

        // Queue 150 outbound inputs interleaved with resizes and verify strict order + coalesced resize.
        for i in 0..<150 {
            XCTAssertTrue(socket.send(input: [UInt8(0x41 + (i % 26))]))
            if i == 70 || i == 71 || i == 72 {
                socket.resize(TerminalGridSize(columns: 90 + i, rows: 30))
            }
        }
        while socket.outboundBytes > 0 || transport.sent.count < 152 {
            let before = transport.sent.count
            transport.completeSend()
            if transport.sent.count == before { break }
        }
        XCTAssertEqual(socket.outboundBytes, 0)
        // 1 initial resize + 150 inputs + 1 coalesced resize = 152 frames total
        XCTAssertEqual(transport.sent.count, 152)
    }

    func testCallbacksFromAReplacedConnectionAreIgnored() {
        let socket = makeSocket()
        socket.connect(request, size: TerminalGridSize(columns: 80, rows: 24))
        let old = transports[0]
        socket.connect(request, size: TerminalGridSize(columns: 80, rows: 24))
        let current = transports[1]
        XCTAssertTrue(old.cancelled)

        old.emit(.opened)
        XCTAssertEqual(socket.state, .connecting)
        current.emit(.opened)
        XCTAssertEqual(socket.state, .open)
        old.emit(.failed(.connectionLost))
        XCTAssertEqual(socket.state, .open)
    }

    func testLateCallbacksAfterCloseDoNothing() {
        let (socket, transport) = openSocket()
        transport.deliver(Data("partial".utf8))
        socket.close()
        XCTAssertEqual(socket.state, .closed)
        XCTAssertTrue(transport.cancelled)
        transport.completeSend()
        transport.forceDeliver(Data("late".utf8))
        transport.emit(.failed(.unreachable))
        XCTAssertEqual(socket.state, .closed)
        XCTAssertEqual(socket.drainInbound(maxBytes: 1024), [Data("partial".utf8)], "output already received still shows")
        XCTAssertFalse(socket.send(input: [0x61]))
    }

    func testFailuresEndTheConnection() {
        let (socket, transport) = openSocket()
        transport.deliver(nil)
        XCTAssertEqual(socket.state, .failed(.connectionLost))
        XCTAssertTrue(transport.cancelled)

        let other = makeSocket()
        other.connect(request, size: TerminalGridSize(columns: 80, rows: 24))
        transports.last!.emit(.failed(.refused(status: 403)))
        XCTAssertEqual(other.state, .failed(.refused(status: 403)))
    }

    func testDeviceClosingTheShellIsAClose() {
        let (socket, transport) = openSocket()
        transport.emit(.closed)
        XCTAssertEqual(socket.state, .closed)
    }

    func testOversizedMessagesAreAProtocolViolation() {
        var limits = TerminalSocket.Limits()
        limits.messageBytes = 8
        let (socket, transport) = openSocket(limits)
        transport.deliver(Data(repeating: 0, count: 9))
        XCTAssertEqual(socket.state, .failed(.protocolViolation))
    }

    func testFailedSendEndsTheConnection() {
        let (socket, transport) = openSocket()
        transport.completeSend(ok: false)
        XCTAssertEqual(socket.state, .failed(.connectionLost))
    }

    func testAnInjectedTransportGetsTheSameFramingAndReplacesTheCurrentOne() {
        let socket = makeSocket()
        socket.connect(request, size: TerminalGridSize(columns: 80, rows: 24))
        let lan = transports[0]
        let relay = FakeTransport()
        socket.connect(using: relay, size: TerminalGridSize(columns: 100, rows: 30))
        XCTAssertTrue(lan.cancelled, "the previous connection ends")
        XCTAssertEqual(transports.count, 1, "no WebSocket is made for an injected transport")
        lan.emit(.opened)
        XCTAssertEqual(socket.state, .connecting, "a replaced transport cannot open the socket")
        relay.emit(.opened)
        XCTAssertEqual(socket.state, .open)
        XCTAssertEqual(relay.sent, [Data([2, 0, 100, 0, 30])])
        relay.completeSend()
        XCTAssertTrue(socket.send(input: Array("ls\r".utf8)))
        XCTAssertEqual(relay.sent.last, Data([1]) + Data("ls\r".utf8))
        relay.deliver(Data("out".utf8))
        XCTAssertEqual(socket.drainInbound(maxBytes: 100), [Data("out".utf8)])
        socket.close()
        XCTAssertTrue(relay.cancelled)
    }

    func testReleasingTheSocketDropsItsTransport() {
        weak var released: TerminalSocket?
        do {
            let socket = makeSocket()
            socket.connect(request, size: TerminalGridSize(columns: 80, rows: 24))
            released = socket
        }
        XCTAssertNil(released)
        transports[0].emit(.opened)
    }
}

final class TerminalFramingTests: XCTestCase {
    func testInputFramesCarryTheTagAndStayWithinTheLimit() {
        let bytes = [UInt8](repeating: 0x61, count: TerminalFraming.maxInputPayload * 2 + 3)
        let frames = TerminalFraming.inputFrames(bytes)
        XCTAssertEqual(frames.count, 3)
        XCTAssertTrue(frames.allSatisfy { $0.first == 1 && $0.count <= TerminalFraming.maxInputPayload + 1 })
        XCTAssertEqual(frames.reduce(0) { $0 + $1.count - 1 }, bytes.count)
        XCTAssertTrue(TerminalFraming.inputFrames([]).isEmpty)
    }

    func testInputFramesNeverSplitACharacter() {
        let prefix = [UInt8](repeating: 0x61, count: TerminalFraming.maxInputPayload - 1)
        let bytes = prefix + Array("日".utf8) + [0x62]
        let frames = TerminalFraming.inputFrames(bytes)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].count - 1, prefix.count)
        XCTAssertEqual(Array(frames[1].dropFirst()), Array("日b".utf8))
        let joined = frames.flatMap { $0.dropFirst() }
        XCTAssertEqual(joined, bytes)
    }

    func testResizeFrameIsBigEndian() {
        XCTAssertEqual(TerminalFraming.resizeFrame(TerminalGridSize(columns: 80, rows: 24)), Data([2, 0, 80, 0, 24]))
        XCTAssertEqual(TerminalFraming.resizeFrame(TerminalGridSize(columns: 500, rows: 200)), Data([2, 0x01, 0xF4, 0x00, 0xC8]))
    }

    func testGridSizeIsClamped() {
        XCTAssertEqual(TerminalGridSize(columns: 3, rows: 1), TerminalGridSize(columns: 20, rows: 5))
        XCTAssertEqual(TerminalGridSize(columns: 9_999, rows: 9_999), TerminalGridSize(columns: 500, rows: 200))
        let fitted = TerminalGridSize.fitting(CGSize(width: 375, height: 500), cell: CGSize(width: 7.5, height: 16))
        XCTAssertEqual(fitted, TerminalGridSize(columns: 50, rows: 31))
        XCTAssertEqual(TerminalGridSize.fitting(CGSize(width: 10, height: 10), cell: .zero), TerminalGridSize(columns: 80, rows: 24))
        XCTAssertEqual(TerminalGridSize.fitting(CGSize(width: -5, height: CGFloat.infinity), cell: CGSize(width: 8, height: 16)),
                       TerminalGridSize(columns: 80, rows: 24))
    }
}

@MainActor
final class FakeTransport: TerminalTransport {
    private var events: (@MainActor (TerminalTransportEvent) -> Void)?
    private(set) var sent: [Data] = []
    private var sendCompletions: [@MainActor (Bool) -> Void] = []
    private var receiveCompletions: [@MainActor (Data?) -> Void] = []
    private(set) var cancelled = false

    var pendingReceives: Int { receiveCompletions.count }

    func start(_ events: @escaping @MainActor (TerminalTransportEvent) -> Void) {
        self.events = events
    }

    func send(_ data: Data, completion: @escaping @MainActor (Bool) -> Void) {
        sent.append(data)
        sendCompletions.append(completion)
    }

    func receive(_ completion: @escaping @MainActor (Data?) -> Void) {
        receiveCompletions.append(completion)
    }

    func cancel() { cancelled = true }

    /// Events a real transport could still deliver after cancellation; the
    /// socket must ignore them.
    func emit(_ event: TerminalTransportEvent) { events?(event) }

    func completeSend(ok: Bool = true) {
        guard !sendCompletions.isEmpty else { return }
        sendCompletions.removeFirst()(ok)
    }

    func deliver(_ data: Data?) {
        receiveCompletions.removeFirst()(data)
    }

    func forceDeliver(_ data: Data?) {
        guard !receiveCompletions.isEmpty else { return }
        receiveCompletions.removeFirst()(data)
    }
}
