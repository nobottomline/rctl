import Foundation
import RctlRealtime
import RctlTerminal

/// Something a relay terminal can attach to: the screen peer's
/// `controller-terminal` channel, or the relay demo's in-memory device.
protocol RemoteTerminalChannel: AnyObject {
    func attachControllerTerminal(
        limits: ControllerTerminalAttachment.Limits,
        events: @escaping ControllerTerminalAttachment.EventHandler
    ) -> ControllerTerminalAttachment?
}

extension RctlRealtimeSession: RemoteTerminalChannel {}

/// `TerminalTransport` over a `controller-terminal` attachment, so
/// `TerminalSocket` keeps its framing, bounded queues and ordered,
/// one-at-a-time sends on the relay exactly as on the LAN WebSocket.
///
/// - Device output waits in the attachment's bounded queue; `receive` takes
///   up to `messageBytes` at a time, so `TerminalSocket`'s own inbound bound
///   decides how fast it is pulled.
/// - A send refused as congested waits for the channel's buffer to drain
///   (`writable`) and is retried; order is kept because the socket has only
///   one frame in flight.
/// - When the attachment ends, output already received is still delivered
///   before the end is reported: an exited shell becomes `.closed`, anything
///   else `.failed`.
@MainActor
final class RelayTerminalTransport: TerminalTransport {
    static let messageBytes = 64 * 1_024

    /// Lets the attachment's handler, which runs on a WebRTC thread, reach
    /// the transport on the main actor without retaining it.
    private final class Link: @unchecked Sendable {
        // Read and written on the main actor only.
        weak var transport: RelayTerminalTransport?
    }

    private let attachment: ControllerTerminalAttachment
    private var events: (@MainActor (TerminalTransportEvent) -> Void)?
    private var pendingReceive: (@MainActor (Data?) -> Void)?
    private var pendingSend: (frame: Data, completion: @MainActor (Bool) -> Void)?
    private var started = false
    private var cancelled = false
    private var reported = false
    /// Why the attachment ended, once its end reached this transport.
    private(set) var ending: ControllerTerminalEvent?

    /// Output the attachment holds while the main actor cannot drain it.
    /// The channel has no flow control toward the app (the device paces to
    /// the network only), so this bound is what absorbs a stalled UI before
    /// the terminal ends with `overflow`. TerminalSocket and the emulator are
    /// main-actor state, so there is no off-main consumer to drain into.
    static let pendingOutputBytes = 8 * 1_024 * 1_024

    static var defaultLimits: ControllerTerminalAttachment.Limits {
        var limits = ControllerTerminalAttachment.Limits()
        limits.pendingOutputBytes = pendingOutputBytes
        return limits
    }

    /// Attaches to `channel`; nil when it is not open.
    static func attach(to channel: RemoteTerminalChannel,
                       limits: ControllerTerminalAttachment.Limits = defaultLimits) -> RelayTerminalTransport? {
        let link = Link()
        let attachment = channel.attachControllerTerminal(limits: limits) { event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { link.transport?.handle(event) }
            }
        }
        guard let attachment else { return nil }
        let transport = RelayTerminalTransport(attachment: attachment)
        link.transport = transport
        return transport
    }

    private init(attachment: ControllerTerminalAttachment) {
        self.attachment = attachment
    }

    deinit {
        attachment.detach()
    }

    // MARK: TerminalTransport

    func start(_ events: @escaping @MainActor (TerminalTransportEvent) -> Void) {
        guard !cancelled, !started else { return }
        started = true
        self.events = events
        // Delivered on the next turn, like a socket opening, so the caller
        // finishes `connect` before the first event.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                if let ending = self.ending ?? self.attachment.endReason, Self.isFailure(ending) {
                    self.ending = ending
                    self.report()
                    return
                }
                self.events?(.opened)
            }
        }
    }

    func send(_ data: Data, completion: @escaping @MainActor (Bool) -> Void) {
        guard !cancelled, ending == nil else { return }
        switch attachment.send(data) {
        case .sent:
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.cancelled else { return }
                    completion(true)
                }
            }
        case .congested:
            pendingSend = (data, completion)
        case .closed:
            if let reason = attachment.endReason {
                // The end is on its way to the main actor; report it, not a
                // failed send (an exited shell is a close, not a loss).
                adoptEnding(reason)
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.cancelled else { return }
                        completion(false)
                    }
                }
            }
        }
    }

    func receive(_ completion: @escaping @MainActor (Data?) -> Void) {
        guard !cancelled else { return }
        pendingReceive = completion
        fulfillReceive()
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        events = nil
        pendingReceive = nil
        pendingSend = nil
        attachment.detach()
    }

    // MARK: Attachment events

    private func handle(_ event: ControllerTerminalEvent) {
        guard !cancelled else { return }
        switch event {
        case .output:
            fulfillReceive()
        case .writable:
            guard let pending = pendingSend else { return }
            pendingSend = nil
            send(pending.frame, completion: pending.completion)
        case .exited, .closed, .protocolViolation, .overflow:
            adoptEnding(event)
        }
    }

    private func adoptEnding(_ event: ControllerTerminalEvent) {
        guard ending == nil else { return }
        ending = event
        // A send waiting for room will never go out; the end is reported instead.
        pendingSend = nil
        guard started else { return }
        if Self.isFailure(event) && attachment.pendingOutputBytes == 0 {
            report()
        } else {
            fulfillReceive()
        }
    }

    private func fulfillReceive() {
        guard started, !cancelled, let completion = pendingReceive else { return }
        let chunks = attachment.drainOutput(maxBytes: Self.messageBytes)
        if !chunks.isEmpty {
            pendingReceive = nil
            var message = Data(capacity: chunks.reduce(0) { $0 + $1.count })
            chunks.forEach { message.append($0) }
            completion(message)
            return
        }
        if ending != nil { report() }
    }

    private func report() {
        guard !reported, let ending, let events else { return }
        reported = true
        pendingReceive = nil
        switch ending {
        case .exited: events(.closed)
        case .protocolViolation: events(.failed(.protocolViolation))
        default: events(.failed(.connectionLost))
        }
    }

    private static func isFailure(_ event: ControllerTerminalEvent) -> Bool {
        if case .exited = event { return false }
        return true
    }
}
