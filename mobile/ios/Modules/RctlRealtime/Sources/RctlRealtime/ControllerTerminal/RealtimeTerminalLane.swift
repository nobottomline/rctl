@preconcurrency import Foundation
@preconcurrency import LiveKitWebRTC
import RctlProtocol

/// The current peer's `controller-terminal` channel and the one attachment
/// that may use it.
///
/// `RealtimeAuxiliaryChannels` calls `adopt`, `remove` and `reset` while it
/// holds its own lock, so the lane follows the registry's generation exactly:
/// a channel of a stopped or replaced peer is never adopted here, and
/// `reset()` runs synchronously in `RctlRealtimeSession.stop()`. Every change
/// of channel or attachment bumps `epoch`; a send must carry the current
/// one, so an ended attachment cannot write to a later channel or peer.
final class RealtimeTerminalLane: ControllerTerminalLane, @unchecked Sendable {
    static let label = ControllerOperationsContract.terminalChannel

    private let lock = NSLock()
    private var channel: LKRTCDataChannel?
    private var attachment: ControllerTerminalAttachment?
    private var epoch: UInt64 = 0

    var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return channel?.readyState == .open
    }

    // MARK: Registry (called with the registry lock held)

    /// Returns the attachment that lost its channel; the caller ends it after
    /// releasing the registry lock.
    func adopt(_ next: LKRTCDataChannel) -> ControllerTerminalAttachment? {
        lock.lock(); defer { lock.unlock() }
        channel = next
        return takeAttachmentLocked()
    }

    func remove(_ closed: LKRTCDataChannel) -> ControllerTerminalAttachment? {
        lock.lock(); defer { lock.unlock() }
        guard channel === closed else { return nil }
        channel = nil
        return takeAttachmentLocked()
    }

    func reset() -> ControllerTerminalAttachment? {
        lock.lock(); defer { lock.unlock() }
        channel = nil
        return takeAttachmentLocked()
    }

    private func takeAttachmentLocked() -> ControllerTerminalAttachment? {
        epoch &+= 1
        let previous = attachment
        attachment = nil
        return previous
    }

    // MARK: Attachments

    /// A new attachment while the channel is open, ending the previous one.
    func attach(limits: ControllerTerminalAttachment.Limits,
                events: @escaping ControllerTerminalAttachment.EventHandler) -> ControllerTerminalAttachment? {
        lock.lock()
        guard channel?.readyState == .open else {
            lock.unlock()
            return nil
        }
        let previous = takeAttachmentLocked()
        let next = ControllerTerminalAttachment(lane: self, epoch: epoch, limits: limits, events: events)
        attachment = next
        lock.unlock()
        previous?.laneDidClose()
        return next
    }

    func deliver(_ data: Data, binary: Bool, from source: LKRTCDataChannel) {
        lock.lock()
        let target = channel === source ? attachment : nil
        lock.unlock()
        target?.receive(data, binary: binary)
    }

    func bufferedAmountDidChange(on source: LKRTCDataChannel) {
        lock.lock()
        let target = channel === source ? attachment : nil
        lock.unlock()
        target?.bufferedAmountDidChange(source.bufferedAmount)
    }

    // MARK: ControllerTerminalLane

    func sendTerminalFrame(_ frame: Data, epoch expected: UInt64) -> ControllerTerminalSendResult {
        lock.lock()
        guard expected == epoch, let attachment, attachment.epoch == expected,
              let channel, channel.readyState == .open else {
            lock.unlock()
            return .closed
        }
        let limit = attachment.limits.sendBufferBytes
        lock.unlock()
        guard channel.bufferedAmount + UInt64(frame.count) <= limit else { return .congested }
        return channel.sendData(LKRTCDataBuffer(data: frame, isBinary: true)) ? .sent : .closed
    }

    func terminalAttachmentDidEnd(epoch ended: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard attachment?.epoch == ended else { return }
        attachment = nil
        epoch &+= 1
    }
}
