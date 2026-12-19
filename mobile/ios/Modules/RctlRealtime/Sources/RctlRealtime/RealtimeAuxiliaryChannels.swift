@preconcurrency import Foundation
@preconcurrency import LiveKitWebRTC
import RctlProtocol

/// Playback streams the device sends as `[channels:1][Opus packet]` messages.
public enum RctlAudioStream: String, CaseIterable, Sendable {
    /// iPad playback audio captured in `mediaserverd` (`audio` channel).
    case playback = "audio"
    /// The iPad's own microphone (`room-mic` channel).
    case roomMicrophone = "room-mic"
}

/// Receives audio packets on a WebRTC network thread. Implementations must
/// return quickly and hand the packet to their own bounded queue.
public protocol RctlAudioPacketReceiver: AnyObject, Sendable {
    func receive(_ packet: Data, from stream: RctlAudioStream)
}

/// Receives `pointer` channel replies on a WebRTC network thread.
public protocol RctlPointerReplyReceiver: AnyObject, Sendable {
    func receivePointerReply(_ reply: Data)
}

/// The DataChannels whose payloads bypass the session queue. Audio packets
/// arrive at 50 Hz per stream and Talk sends at the same rate, so routing them
/// through the serial transport queue would make media latency depend on
/// signaling and statistics work. Controller operations replies and transfer
/// frames go straight to their clients for the same reason. The registry
/// holds only channels the current peer adopted; `reset()` detaches all of
/// them synchronously, so a replaced peer can neither deliver nor accept a
/// packet, pending operations fail with it and transfers stop receiving. The
/// `controller-terminal` lane follows the same generation (see
/// `RealtimeTerminalLane`).
final class RealtimeAuxiliaryChannels: @unchecked Sendable {
    static let operationsLabel = ControllerOperationsContract.operationsChannel
    static let transferLabel = ControllerOperationsContract.transferChannel
    static let terminalLabel = RealtimeTerminalLane.label
    static let labels: Set<String> = ["audio", "room-mic", "mic-in", "pointer", "pointer-motion",
                                      operationsLabel, transferLabel, terminalLabel]

    /// Talk is realtime: a backlog beyond ~160 ms of Opus is stale, so new
    /// frames are dropped instead of queued behind it.
    static let maximumMicrophoneBufferedBytes: UInt64 = 8 * 1_024
    static let maximumPointerBufferedBytes: UInt64 = 4 * 1_024
    static let maximumMicrophonePacketBytes = 1_275
    static let maximumPointerMessageBytes = 1_024
    static let maximumAudioPacketBytes = 4_000
    /// Requests are at most 48 KiB; a few of them may wait in the buffer, a
    /// backlog beyond that means the peer stopped reading.
    static let maximumOperationsBufferedBytes: UInt64 = 256 * 1_024
    /// Upload frames are paced by the transfer client well below this; it
    /// only stops a runaway sender. The device drops transfer messages
    /// above 1 MiB, so larger ones are never delivered either.
    static let maximumTransferBufferedBytes: UInt64 = 1_024 * 1_024
    static let maximumTransferMessageBytes = 1_024 * 1_024

    private let lock = NSLock()
    private var channels: [String: LKRTCDataChannel] = [:]
    /// Bumped by every `reset()`. A channel opened for an earlier peer
    /// carries the old generation and is refused.
    private var generation: UInt64 = 0
    private weak var audioReceiver: (any RctlAudioPacketReceiver)?
    private weak var pointerReceiver: (any RctlPointerReplyReceiver)?
    private weak var operations: ControllerOperationsClient?
    private weak var transfers: ControllerTransferClient?
    let terminal = RealtimeTerminalLane()

    enum Adoption: Equatable {
        case adopted
        /// A `reset()` ran after `generation` was read: the channel belongs
        /// to a stopped or replaced peer.
        case stale
        /// The channel closed before it could be adopted.
        case closed
    }

    /// Read before hopping to the session queue, and passed to `adopt`.
    var currentGeneration: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    func adopt(_ channel: LKRTCDataChannel, generation expected: UInt64) -> Adoption {
        lock.lock()
        guard expected == generation else {
            lock.unlock()
            return .stale
        }
        guard channel.readyState != .closed else {
            lock.unlock()
            return .closed
        }
        channels[channel.label] = channel
        let displaced = channel.label == Self.terminalLabel ? terminal.adopt(channel) : nil
        lock.unlock()
        displaced?.laneDidClose()
        return .adopted
    }

    func isAdopted(_ channel: LKRTCDataChannel) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return channels[channel.label] === channel
    }

    func remove(_ channel: LKRTCDataChannel) {
        lock.lock()
        let removed = channels[channel.label] === channel
        if removed { channels.removeValue(forKey: channel.label) }
        let operations = removed && channel.label == Self.operationsLabel ? operations : nil
        let transfers = removed && channel.label == Self.transferLabel ? transfers : nil
        let terminalAttachment = removed && channel.label == Self.terminalLabel ? terminal.remove(channel) : nil
        lock.unlock()
        operations?.transportDidClose()
        transfers?.transportDidClose()
        terminalAttachment?.laneDidClose()
    }

    func reset() {
        lock.lock()
        generation &+= 1
        channels.removeAll(keepingCapacity: false)
        let operations = operations
        let transfers = transfers
        let terminalAttachment = terminal.reset()
        lock.unlock()
        operations?.transportDidClose()
        transfers?.transportDidClose()
        terminalAttachment?.laneDidClose()
    }

    /// An adopted channel reached `open`.
    func didOpen(_ channel: LKRTCDataChannel) {
        lock.lock()
        let transfers = channel.label == Self.transferLabel && channels[channel.label] === channel ? transfers : nil
        lock.unlock()
        transfers?.transportDidOpen()
    }

    func setOperationsClient(_ client: ControllerOperationsClient?) {
        lock.lock(); defer { lock.unlock() }
        operations = client
    }

    func setTransferClient(_ client: ControllerTransferClient?) {
        lock.lock(); defer { lock.unlock() }
        transfers = client
    }

    func setAudioReceiver(_ receiver: (any RctlAudioPacketReceiver)?) {
        lock.lock(); defer { lock.unlock() }
        audioReceiver = receiver
    }

    func setPointerReceiver(_ receiver: (any RctlPointerReplyReceiver)?) {
        lock.lock(); defer { lock.unlock() }
        pointerReceiver = receiver
    }

    /// Returns true when the message belonged to an auxiliary channel, even if
    /// it was discarded.
    func deliver(_ buffer: LKRTCDataBuffer, from channel: LKRTCDataChannel) -> Bool {
        let label = channel.label
        guard Self.labels.contains(label) else { return false }
        lock.lock()
        let current = channels[label] === channel
        let audio = audioReceiver
        let pointer = pointerReceiver
        let operations = operations
        let transfers = transfers
        lock.unlock()
        guard current else { return true }
        switch label {
        case "audio", "room-mic":
            guard buffer.isBinary, buffer.data.count >= 2,
                  buffer.data.count <= Self.maximumAudioPacketBytes,
                  let stream = RctlAudioStream(rawValue: label) else { return true }
            audio?.receive(buffer.data, from: stream)
        case "pointer":
            guard !buffer.isBinary, !buffer.data.isEmpty,
                  buffer.data.count <= Self.maximumPointerMessageBytes else { return true }
            pointer?.receivePointerReply(buffer.data)
        case Self.operationsLabel:
            // Binary replies are not part of the contract. Oversized text
            // still reaches the client, which fails its request at once
            // without decoding it.
            guard !buffer.isBinary, !buffer.data.isEmpty else { return true }
            operations?.receive(buffer.data)
        case Self.transferLabel:
            // Frames are binary. Malformed ones still reach the client, which
            // applies the contract's rules to them.
            guard buffer.isBinary, !buffer.data.isEmpty,
                  buffer.data.count <= Self.maximumTransferMessageBytes else { return true }
            transfers?.receive(buffer.data)
        case Self.terminalLabel:
            terminal.deliver(buffer.data, binary: buffer.isBinary, from: channel)
        default:
            break
        }
        return true
    }

    /// A channel's send buffer changed. The transfer and terminal lanes pace
    /// on it; other channels ignore it.
    func bufferedAmountDidChange(on channel: LKRTCDataChannel) {
        switch channel.label {
        case Self.terminalLabel:
            terminal.bufferedAmountDidChange(on: channel)
        case Self.transferLabel:
            lock.lock()
            let transfers = channels[channel.label] === channel ? transfers : nil
            lock.unlock()
            transfers?.transportBufferedAmountDidChange()
        default:
            break
        }
    }

    func isOpen(_ label: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return channels[label]?.readyState == .open
    }

    func sendMicrophone(_ packet: Data) -> Bool {
        guard !packet.isEmpty, packet.count <= Self.maximumMicrophonePacketBytes else { return false }
        return send(packet, on: "mic-in", binary: true, limit: Self.maximumMicrophoneBufferedBytes)
    }

    func sendPointer(_ message: Data, motion: Bool) -> Bool {
        guard !message.isEmpty, message.count <= Self.maximumPointerMessageBytes else { return false }
        return send(message, on: motion ? "pointer-motion" : "pointer", binary: false,
                    limit: Self.maximumPointerBufferedBytes)
    }

    private func send(_ data: Data, on label: String, binary: Bool, limit: UInt64) -> Bool {
        sendResult(data, on: label, binary: binary, limit: limit) == .sent
    }

    private func sendResult(_ data: Data, on label: String, binary: Bool, limit: UInt64) -> ControllerOperationsSendResult {
        lock.lock()
        let channel = channels[label]
        lock.unlock()
        guard let channel, channel.readyState == .open else { return .closed }
        guard channel.bufferedAmount + UInt64(data.count) <= limit else { return .congested }
        return channel.sendData(LKRTCDataBuffer(data: data, isBinary: binary)) ? .sent : .closed
    }
}

extension RealtimeAuxiliaryChannels: ControllerOperationsTransport {
    func sendControllerOperation(_ request: Data) -> ControllerOperationsSendResult {
        guard !request.isEmpty, request.count <= WireLimits.controllerRequestBytes else { return .closed }
        return sendResult(request, on: Self.operationsLabel, binary: false, limit: Self.maximumOperationsBufferedBytes)
    }
}

extension RealtimeAuxiliaryChannels: ControllerTransferTransport {
    func sendControllerTransferFrame(_ frame: Data) -> ControllerOperationsSendResult {
        guard frame.count >= ControllerTransferFrame.headerBytes,
              frame.count <= ControllerTransferFrame.headerBytes + ControllerTransferFrame.maximumPayloadBytes else {
            return .closed
        }
        return sendResult(frame, on: Self.transferLabel, binary: true, limit: Self.maximumTransferBufferedBytes)
    }

    func controllerTransferBufferedAmount() -> UInt64? {
        lock.lock()
        let channel = channels[Self.transferLabel]
        lock.unlock()
        guard let channel, channel.readyState == .open else { return nil }
        return channel.bufferedAmount
    }
}
