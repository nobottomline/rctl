import Foundation
import RctlProtocol

/// What happened to one frame handed to the `controller-terminal` lane.
public enum ControllerTerminalSendResult: Equatable, Sendable {
    case sent
    /// The channel closed, the peer was replaced or the attachment ended.
    case closed
    /// The channel's send buffer is full; nothing was sent. Wait for
    /// `ControllerTerminalEvent.writable`.
    case congested
}

/// What the device did on `controller-terminal`
/// (protocol/datachannel/controller-terminal-v1.md). Delivered on the thread
/// that received it (a WebRTC network thread for the live channel); handlers
/// must return quickly.
public enum ControllerTerminalEvent: Equatable, Sendable {
    /// Output became available after none was waiting. Coalesced: the next
    /// one follows only once `drainOutput` emptied the queue.
    case output
    /// A send that was `congested` may be retried.
    case writable
    /// The shell exited and was reaped; nil means it ended by a signal.
    /// Output received before it stays drainable. Ends the attachment.
    case exited(status: Int?)
    /// The device sent a frame the contract forbids (an oversized output
    /// frame). Ends the attachment; queued output is dropped.
    case protocolViolation
    /// More output arrived than the bounded queue holds. The device paces
    /// output to the network, not to this app (the channel has no flow
    /// control toward it), so this happens when output keeps arriving while
    /// the app does not drain. Ends the attachment; queued output is dropped.
    case overflow
    /// The channel closed, the peer stopped or was replaced, or another
    /// attachment took the channel. Queued output stays drainable.
    case closed
}

/// The channel underneath an attachment: the current peer's
/// `controller-terminal` DataChannel, or an in-memory device in tests and the
/// debug demo. Called from any thread; must not block.
public protocol ControllerTerminalLane: AnyObject, Sendable {
    /// Sends one binary frame if `epoch` still names the attachment that owns
    /// the lane. A stale epoch is `.closed`, so an ended attachment can never
    /// write to a later channel or peer.
    func sendTerminalFrame(_ frame: Data, epoch: UInt64) -> ControllerTerminalSendResult
    /// The attachment with `epoch` ended on its own (`detach`).
    func terminalAttachmentDidEnd(epoch: UInt64)
}

/// One use of the `controller-terminal` channel: from the moment the app is
/// about to ask for a shell until it closes the screen, the channel closes or
/// the peer is replaced. It speaks exactly the LAN `/ws/term` framing; the
/// shell itself is opened and closed with controller operations.
///
/// - Output waits in a queue bounded in bytes until `drainOutput` takes it.
///   A DataChannel cannot be paused from this side, so exceeding the bound
///   ends the attachment (`overflow`) instead of growing memory.
/// - Device frames are validated: binary output of at most
///   `controller_terminal_frame_bytes`, and the one text message
///   `{"v":1,"exit":<status or null>}`. Other text is dropped.
/// - Sends are not queued here: a frame either enters the channel's send
///   buffer (bounded by `Limits.sendBufferBytes`) or is refused as
///   `congested`, so the caller keeps order by sending one frame at a time.
///
/// Thread-safe.
public final class ControllerTerminalAttachment: @unchecked Sendable {
    public struct Limits: Sendable {
        /// Largest output frame the contract allows, and largest input payload.
        public var frameBytes = WireLimits.controllerTerminalFrameBytes
        /// Output received but not yet drained.
        public var pendingOutputBytes = 4 * 1_024 * 1_024
        /// Bytes the channel may hold in its send buffer before `congested`.
        public var sendBufferBytes: UInt64 = 256 * 1_024

        public init() {}
    }

    public typealias EventHandler = @Sendable (ControllerTerminalEvent) -> Void

    public let epoch: UInt64
    public let limits: Limits
    private weak var lane: (any ControllerTerminalLane)?
    private let onEvent: EventHandler

    private let lock = NSLock()
    private var output: [Data] = []
    private var outputHead = 0
    private var outputBytes = 0
    private var notified = false
    private var waitingForWritable = false
    private var ended = false
    private var reason: ControllerTerminalEvent?

    /// Public so demos and tests can bind an attachment to an in-memory lane.
    /// Live code gets one from `RctlRealtimeSession.attachControllerTerminal`.
    public init(lane: any ControllerTerminalLane, epoch: UInt64, limits: Limits = Limits(),
                events: @escaping EventHandler) {
        self.lane = lane
        self.epoch = epoch
        self.limits = limits
        onEvent = events
    }

    /// True once the attachment ended for any reason.
    public var isEnded: Bool {
        lock.lock(); defer { lock.unlock() }
        return ended
    }

    /// Why the attachment ended, once it has: the ending event, or nil
    /// after `detach()`.
    public var endReason: ControllerTerminalEvent? {
        lock.lock(); defer { lock.unlock() }
        return reason
    }

    public var pendingOutputBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return outputBytes
    }

    // MARK: Controller side

    /// Sends one `[1][input]` frame. `input` must be at most `frameBytes`;
    /// split larger input first (`RctlTerminal.TerminalFraming` does).
    public func sendInput(_ input: Data) -> ControllerTerminalSendResult {
        guard !input.isEmpty, input.count <= limits.frameBytes else { return .closed }
        var frame = Data(capacity: input.count + 1)
        frame.append(1)
        frame.append(input)
        return send(frame)
    }

    /// Sends a frame already encoded in the `/ws/term` framing: `[1][input]`
    /// or `[2][cols BE16][rows BE16]`. Malformed frames are refused locally
    /// with `.closed` rather than sent for the device to drop.
    public func send(_ frame: Data) -> ControllerTerminalSendResult {
        guard Self.isValidControllerFrame(frame, frameBytes: limits.frameBytes) else { return .closed }
        lock.lock()
        guard !ended, let lane else {
            lock.unlock()
            return .closed
        }
        // Armed before the send: the buffer may drain between the lane's
        // check and this return, and a wake-up lost there would never come
        // again. A spurious `writable` is harmless.
        waitingForWritable = true
        lock.unlock()
        let result = lane.sendTerminalFrame(frame, epoch: epoch)
        if result != .congested {
            lock.lock()
            waitingForWritable = false
            lock.unlock()
        }
        return result
    }

    /// Takes received output, oldest first, up to about `maxBytes` (always at
    /// least one frame when any is waiting).
    public func drainOutput(maxBytes: Int) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        var taken: [Data] = []
        var count = 0
        while outputHead < output.count {
            let next = output[outputHead]
            if !taken.isEmpty, count + next.count > maxBytes { break }
            taken.append(next)
            count += next.count
            outputHead += 1
        }
        if outputHead == output.count {
            output.removeAll(keepingCapacity: true)
            outputHead = 0
            notified = false
        } else if outputHead >= 64, outputHead * 2 >= output.count {
            output.removeFirst(outputHead)
            outputHead = 0
        }
        outputBytes -= count
        return taken
    }

    /// Ends the attachment from this side. Sends stop at once; the shell is
    /// closed separately with `terminal.close`. No event is delivered.
    public func detach() {
        lock.lock()
        let wasEnded = ended
        ended = true
        waitingForWritable = false
        lock.unlock()
        guard !wasEnded else { return }
        lane?.terminalAttachmentDidEnd(epoch: epoch)
    }

    // MARK: Device side

    /// One message from the device. Public so in-memory devices can answer.
    public func receive(_ data: Data, binary: Bool) {
        if binary {
            receiveOutput(data)
        } else if let status = Self.exitStatus(in: data) {
            end(with: .exited(status: status))
        }
        // Other text is not part of the contract and is dropped.
    }

    /// The channel's send buffer shrank to `bufferedAmount`.
    func bufferedAmountDidChange(_ bufferedAmount: UInt64) {
        lock.lock()
        let wake = waitingForWritable && !ended && bufferedAmount <= limits.sendBufferBytes / 2
        if wake { waitingForWritable = false }
        lock.unlock()
        if wake { onEvent(.writable) }
    }

    /// The lane went away (channel closed, peer stopped or replaced, or a new
    /// attachment took over). Public for in-memory lanes.
    public func laneDidClose() {
        end(with: .closed)
    }

    private func receiveOutput(_ data: Data) {
        guard !data.isEmpty else { return }
        guard data.count <= limits.frameBytes else {
            end(with: .protocolViolation)
            return
        }
        lock.lock()
        guard !ended else {
            lock.unlock()
            return
        }
        guard outputBytes + data.count <= limits.pendingOutputBytes else {
            lock.unlock()
            end(with: .overflow)
            return
        }
        output.append(data)
        outputBytes += data.count
        let announce = !notified
        notified = true
        lock.unlock()
        if announce { onEvent(.output) }
    }

    private func end(with event: ControllerTerminalEvent) {
        lock.lock()
        guard !ended else {
            lock.unlock()
            return
        }
        ended = true
        reason = event
        waitingForWritable = false
        switch event {
        case .protocolViolation, .overflow:
            output.removeAll()
            outputHead = 0
            outputBytes = 0
        default:
            break
        }
        lock.unlock()
        lane?.terminalAttachmentDidEnd(epoch: epoch)
        onEvent(event)
    }

    // MARK: Framing

    static func isValidControllerFrame(_ frame: Data, frameBytes: Int) -> Bool {
        guard let type = frame.first else { return false }
        switch type {
        case 1: return frame.count - 1 <= frameBytes
        case 2:
            guard frame.count == 5 else { return false }
            let bytes = [UInt8](frame)
            let columns = Int(bytes[1]) << 8 | Int(bytes[2])
            let rows = Int(bytes[3]) << 8 | Int(bytes[4])
            return (20...500).contains(columns) && (5...200).contains(rows)
        default: return false
        }
    }

    /// The status of a valid exit message, wrapped so a signal (`null`) is
    /// distinct from "not an exit message" (nil).
    static func exitStatus(in data: Data) -> Int?? {
        guard data.count <= 256,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["v"] as? NSNumber, !Self.isBoolean(version), version.intValue == 1,
              version.doubleValue == 1, let exit = object["exit"] else { return nil }
        if exit is NSNull { return .some(nil) }
        guard let number = exit as? NSNumber, !Self.isBoolean(number),
              number.doubleValue == number.doubleValue.rounded(), abs(number.doubleValue) < 1_000_000 else { return nil }
        return .some(number.intValue)
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}
