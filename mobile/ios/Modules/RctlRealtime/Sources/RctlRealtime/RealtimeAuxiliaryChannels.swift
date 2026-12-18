@preconcurrency import Foundation
@preconcurrency import LiveKitWebRTC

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
/// signaling and statistics work. The registry holds only channels the
/// current peer adopted; `reset()` detaches all of them synchronously, so a
/// replaced peer can neither deliver nor accept a packet.
final class RealtimeAuxiliaryChannels: @unchecked Sendable {
    static let labels: Set<String> = ["audio", "room-mic", "mic-in", "pointer", "pointer-motion"]

    /// Talk is realtime: a backlog beyond ~160 ms of Opus is stale, so new
    /// frames are dropped instead of queued behind it.
    static let maximumMicrophoneBufferedBytes: UInt64 = 8 * 1_024
    static let maximumPointerBufferedBytes: UInt64 = 4 * 1_024
    static let maximumMicrophonePacketBytes = 1_275
    static let maximumPointerMessageBytes = 1_024
    static let maximumAudioPacketBytes = 4_000

    private let lock = NSLock()
    private var channels: [String: LKRTCDataChannel] = [:]
    private weak var audioReceiver: (any RctlAudioPacketReceiver)?
    private weak var pointerReceiver: (any RctlPointerReplyReceiver)?

    func adopt(_ channel: LKRTCDataChannel) {
        lock.lock(); defer { lock.unlock() }
        channels[channel.label] = channel
    }

    func remove(_ channel: LKRTCDataChannel) {
        lock.lock(); defer { lock.unlock() }
        if channels[channel.label] === channel { channels.removeValue(forKey: channel.label) }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        channels.removeAll(keepingCapacity: false)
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
        default:
            break
        }
        return true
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
        lock.lock()
        let channel = channels[label]
        lock.unlock()
        guard let channel, channel.readyState == .open,
              channel.bufferedAmount + UInt64(data.count) <= limit else { return false }
        return channel.sendData(LKRTCDataBuffer(data: data, isBinary: binary))
    }
}
