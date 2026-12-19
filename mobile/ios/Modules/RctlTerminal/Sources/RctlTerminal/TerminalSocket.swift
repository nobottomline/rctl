import Foundation

public enum TerminalSocketFailure: Equatable, Sendable {
    /// No answer: wrong network, device asleep, daemon not running.
    case unreachable
    case timedOut
    /// The device answered the upgrade with an error status.
    case refused(status: Int)
    /// The connection dropped after it opened.
    case connectionLost
    /// The device sent something the bridge never sends.
    case protocolViolation
}

/// One connection to the device PTY bridge: the LAN WebSocket (`/ws/term`)
/// or any `TerminalTransport` with the same framing.
///
/// - Sends go out in order, one frame in flight at a time, from a queue
///   bounded in bytes. `send(input:)` refuses input that would exceed it.
/// - Resizes are coalesced: only the newest size waiting to go out is sent.
/// - Received bytes wait in a bounded queue until `drainInbound` takes them.
///   While it is full the socket stops reading, so a fast producer is slowed
///   by TCP instead of growing memory.
/// - Every callback carries the generation of the connection it belongs to;
///   anything from a replaced or closed connection is ignored.
@MainActor
public final class TerminalSocket {
    public enum State: Equatable, Sendable {
        case idle
        case connecting
        case open
        /// The device or this side ended the session.
        case closed
        case failed(TerminalSocketFailure)
    }

    public struct Limits: Sendable {
        public var outboundBytes = 1024 * 1024
        public var inboundBytes = 1024 * 1024
        public var messageBytes = 1024 * 1024
        public init() {}
    }

    public typealias TransportFactory = @MainActor (URLRequest, Int) -> TerminalTransport

    public private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    public var onStateChange: ((State) -> Void)?
    /// Called when received bytes become available after the queue was empty.
    public var onInbound: (() -> Void)?

    public let limits: Limits
    public private(set) var inboundBytes = 0
    public private(set) var outboundBytes = 0

    private let makeTransport: TransportFactory
    private var transport: TerminalTransport?
    private var generation = 0
    private var inbound: [Data] = []
    private var inboundHead = 0
    private var outbound: [Outgoing] = []
    private var outboundHead = 0
    private var sending = false
    private var receiving = false
    private var size: TerminalGridSize?

    private enum Outgoing {
        case input(Data)
        case resize
    }

    public init(limits: Limits = Limits(), transport: @escaping TransportFactory = URLSessionTerminalTransport.make) {
        self.limits = limits
        makeTransport = transport
    }

    /// Opens a new WebSocket connection, replacing any current one.
    public func connect(_ request: URLRequest, size: TerminalGridSize) {
        connect(using: makeTransport(request, limits.messageBytes), size: size)
    }

    /// Runs the same framing, queues and generations over another transport
    /// (the relay's `controller-terminal` channel), replacing any current
    /// connection.
    public func connect(using transport: TerminalTransport, size: TerminalGridSize) {
        teardown()
        generation += 1
        let generation = generation
        self.size = size
        state = .connecting
        self.transport = transport
        transport.start { [weak self] event in
            guard let self, self.generation == generation else { return }
            self.handle(event)
        }
    }

    /// Ends the connection. Closing the socket hangs up the device shell.
    public func close() {
        let wasActive = transport != nil
        teardown()
        generation += 1
        if wasActive || state == .connecting || state == .open { state = .closed }
    }

    /// Queues PTY input. Returns false when the socket is not open or the
    /// input does not fit in the outbound budget.
    @discardableResult
    public func send(input bytes: [UInt8]) -> Bool {
        guard state == .open, !bytes.isEmpty else { return false }
        let frames = TerminalFraming.inputFrames(bytes)
        let total = frames.reduce(0) { $0 + $1.count }
        guard outboundBytes + total <= limits.outboundBytes else { return false }
        outbound.append(contentsOf: frames.map(Outgoing.input))
        outboundBytes += total
        pump()
        return true
    }

    /// Tells the device the new grid size. Sent once open; while a resize
    /// is still waiting, it is replaced rather than queued again.
    public func resize(_ next: TerminalGridSize) {
        let changed = size != next
        size = next
        guard state == .open, changed else { return }
        // A resize that has not gone out yet reads `size` when it is sent.
        let searchStart = sending ? outboundHead + 1 : outboundHead
        if searchStart < outbound.count {
            for index in searchStart..<outbound.count {
                if case .resize = outbound[index] { return }
            }
        }
        outbound.append(.resize)
        pump()
    }

    /// Takes received chunks, oldest first, up to about `maxBytes` (always at
    /// least one chunk when any is waiting).
    public func drainInbound(maxBytes: Int) -> [Data] {
        guard inboundHead < inbound.count else { return [] }
        var taken: [Data] = []
        var count = 0
        while inboundHead < inbound.count {
            let first = inbound[inboundHead]
            if !taken.isEmpty && count + first.count > maxBytes { break }
            taken.append(first)
            count += first.count
            inboundHead += 1
        }
        if inboundHead == inbound.count {
            inbound.removeAll(keepingCapacity: true)
            inboundHead = 0
        } else if inboundHead >= 64 && inboundHead * 2 >= inbound.count {
            inbound.removeFirst(inboundHead)
            inboundHead = 0
        }
        inboundBytes -= count
        receiveNext()
        return taken
    }

    // MARK: Internals

    private func handle(_ event: TerminalTransportEvent) {
        switch event {
        case .opened:
            guard state == .connecting else { return }
            state = .open
            outbound.append(.resize)
            pump()
            receiveNext()
        case .closed:
            teardown()
            state = .closed
        case let .failed(failure):
            teardown()
            state = .failed(state == .open && failure == .unreachable ? .connectionLost : failure)
        }
    }

    private func popOutbound() -> Outgoing? {
        guard outboundHead < outbound.count else { return nil }
        let item = outbound[outboundHead]
        outboundHead += 1
        if outboundHead == outbound.count {
            outbound.removeAll(keepingCapacity: true)
            outboundHead = 0
        } else if outboundHead >= 64 && outboundHead * 2 >= outbound.count {
            outbound.removeFirst(outboundHead)
            outboundHead = 0
        }
        return item
    }

    private func pump() {
        guard state == .open, !sending, let transport, outboundHead < outbound.count else { return }
        let next = outbound[outboundHead]
        let data: Data
        switch next {
        case let .input(frame): data = frame
        case .resize:
            guard let size else {
                _ = popOutbound()
                pump()
                return
            }
            data = TerminalFraming.resizeFrame(size)
        }
        sending = true
        let generation = generation
        transport.send(data) { [weak self] ok in
            guard let self, self.generation == generation else { return }
            self.sending = false
            if case let .input(frame) = self.popOutbound() { self.outboundBytes -= frame.count }
            guard ok else {
                self.fail(.connectionLost)
                return
            }
            self.pump()
        }
    }

    private func receiveNext() {
        guard state == .open, !receiving, inboundBytes < limits.inboundBytes, let transport else { return }
        receiving = true
        let generation = generation
        transport.receive { [weak self] message in
            guard let self, self.generation == generation else { return }
            self.receiving = false
            guard let message else {
                self.fail(.connectionLost)
                return
            }
            guard message.count <= self.limits.messageBytes else {
                self.fail(.protocolViolation)
                return
            }
            if !message.isEmpty {
                let wasEmpty = self.inboundHead == self.inbound.count
                self.inbound.append(message)
                self.inboundBytes += message.count
                if wasEmpty { self.onInbound?() }
            }
            self.receiveNext()
        }
    }

    private func fail(_ failure: TerminalSocketFailure) {
        teardown()
        generation += 1
        state = .failed(failure)
    }

    /// Drops the transport and every queue. Received bytes not yet drained
    /// are kept, so the last output of an ended shell still shows.
    private func teardown() {
        transport?.cancel()
        transport = nil
        outbound.removeAll()
        outboundHead = 0
        outboundBytes = 0
        sending = false
        receiving = false
    }
}

// MARK: - Transport

public enum TerminalTransportEvent: Equatable, Sendable {
    case opened
    case closed
    case failed(TerminalSocketFailure)
}

/// The message channel underneath `TerminalSocket` (a WebSocket, or the
/// relay's terminal DataChannel). Every callback is delivered on the main
/// actor; a cancelled transport delivers nothing further.
@MainActor
public protocol TerminalTransport: AnyObject {
    func start(_ events: @escaping @MainActor (TerminalTransportEvent) -> Void)
    func send(_ data: Data, completion: @escaping @MainActor (Bool) -> Void)
    /// Delivers the next message's bytes, or nil when the connection failed.
    func receive(_ completion: @escaping @MainActor (Data?) -> Void)
    func cancel()
}
