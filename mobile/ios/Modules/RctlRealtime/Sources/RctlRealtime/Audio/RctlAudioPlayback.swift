import AVFoundation
import Foundation

public enum RctlAudioPipelineError: Error, Equatable, Sendable {
    /// The audio engine could not start (no output route, session inactive).
    case engineUnavailable
    /// The engine stopped because the route or hardware format changed and
    /// could not be restarted.
    case routeChanged
    /// No usable microphone input (no device, no permission, zero rate).
    case microphoneUnavailable
    /// The Opus codec is not available on this system.
    case codecUnavailable
    case stopped
}

/// Plays the device's `audio` and `room-mic` DataChannel streams.
///
/// Packets arrive on a WebRTC network thread and are only validated and
/// handed to one serial queue there; decoding and scheduling never run on the
/// network or main thread. At most `maximumPendingPackets` per stream may wait
/// for the queue (160 ms); later packets are dropped rather than queued.
///
/// Each stream has its own decoder (rebuilt when the channel count changes),
/// jitter timeline and player node with its own gain, all on one engine that
/// runs only while a stream is enabled. Every engine and node access happens
/// on `queue`; the lock guards only the small state the network thread reads.
public final class RctlAudioPlayback: RctlAudioPacketReceiver, @unchecked Sendable {
    public static let maximumPendingPackets = 8
    /// Room microphone input is raw (no AGC on the device), so it plays louder.
    public static let defaultGains: [RctlAudioStream: Float] = [.playback: 1, .roomMicrophone: 3]

    /// Called on an arbitrary queue when a running engine stops and cannot
    /// be restarted. Enabled streams are already stopped when it fires.
    public var onFailure: (@Sendable (RctlAudioPipelineError) -> Void)? {
        get { lock.audioLocked { failureHandler } }
        set { lock.audioLocked { failureHandler = newValue } }
    }

    let queue = DispatchQueue(label: "com.greatlove.rctl.audio.playback", qos: .userInteractive)
    private let gains: [RctlAudioStream: Float]

    // Guarded by `lock` (read on the network thread).
    private let lock = NSLock()
    private var enabled: Set<RctlAudioStream> = []
    private var pending: [RctlAudioStream: Int] = [:]
    private var levels: [RctlAudioStream: (peak: Float, at: TimeInterval)] = [:]
    private var dropped: [RctlAudioStream: Int] = [:]
    private var failureHandler: (@Sendable (RctlAudioPipelineError) -> Void)?

    // Confined to `queue`.
    private var engine: AVAudioEngine?
    private var players: [RctlAudioStream: StreamPlayer] = [:]
    private var configurationObserver: NSObjectProtocol?
    private let outputFormat: AVAudioFormat

    private final class StreamPlayer {
        let node = AVAudioPlayerNode()
        var decoder: RctlOpusDecoder?
        var timeline = RctlAudioJitterTimeline()
        let gain: Float
        init(gain: Float) { self.gain = gain }
    }

    public init(gains: [RctlAudioStream: Float] = RctlAudioPlayback.defaultGains) {
        self.gains = gains
        // Both streams play through stereo nodes; mono is copied to both sides.
        outputFormat = RctlOpus.pcmFormat(channels: 2)!
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        engine?.stop()
    }

    // MARK: Control

    /// Builds the engine if needed and starts `stream`'s player. Packets for
    /// the stream are accepted only after this returns.
    public func start(_ stream: RctlAudioStream) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try startOnQueue(stream)
                    lock.audioLocked {
                        enabled.insert(stream)
                        pending[stream] = 0
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Stops accepting `stream` immediately; the player and, when nothing is
    /// left, the engine stop on the queue.
    public func stop(_ stream: RctlAudioStream) {
        lock.audioLocked {
            enabled.remove(stream)
            levels[stream] = nil
        }
        queue.async { [self] in stopOnQueue(stream) }
    }

    public func stopAll() {
        lock.audioLocked {
            enabled.removeAll()
            levels.removeAll()
        }
        queue.async { [self] in
            for stream in RctlAudioStream.allCases { stopOnQueue(stream) }
        }
    }

    /// Waits until queued work (stops, decodes) has run. Tests and teardown.
    public func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    public func isEnabled(_ stream: RctlAudioStream) -> Bool {
        lock.audioLocked { enabled.contains(stream) }
    }

    /// Recent peak in 0...1; 0 when nothing played for a quarter second.
    public func level(of stream: RctlAudioStream) -> Float {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.audioLocked {
            guard let level = levels[stream], now - level.at < 0.25 else { return 0 }
            return level.peak
        }
    }

    public func droppedPackets(of stream: RctlAudioStream) -> Int {
        lock.audioLocked { dropped[stream] ?? 0 }
    }

    // MARK: RctlAudioPacketReceiver

    public func receive(_ packet: Data, from stream: RctlAudioStream) {
        // `[channels:1][Opus]`; the channel count is 1 or 2.
        guard packet.count >= 2, packet.count <= RctlOpus.maximumPacketBytes + 1 else { return }
        let channels = Int(packet[packet.startIndex])
        guard channels == 1 || channels == 2 else { return }
        let accepted: Bool = lock.audioLocked {
            guard enabled.contains(stream) else { return false }
            let waiting = pending[stream] ?? 0
            guard waiting < Self.maximumPendingPackets else {
                dropped[stream, default: 0] += 1
                return false
            }
            pending[stream] = waiting + 1
            return true
        }
        guard accepted else { return }
        let opus = packet.dropFirst()
        queue.async { [self] in
            lock.audioLocked { pending[stream] = max(0, (pending[stream] ?? 1) - 1) }
            decodeOnQueue(Data(opus), channels: channels, stream: stream)
        }
    }

    // MARK: Queue

    private func startOnQueue(_ stream: RctlAudioStream) throws {
        if players[stream] != nil, engine?.isRunning == true { return }
        let engine = engine ?? makeEngine()
        let player = players[stream] ?? StreamPlayer(gain: gains[stream] ?? 1)
        if players[stream] == nil {
            engine.attach(player.node)
            engine.connect(player.node, to: engine.mainMixerNode, format: outputFormat)
            players[stream] = player
        }
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch {
                stopOnQueue(stream)
                throw RctlAudioPipelineError.engineUnavailable
            }
        }
        player.timeline.reset()
        player.node.play()
    }

    private func makeEngine() -> AVAudioEngine {
        let engine = AVAudioEngine()
        self.engine = engine
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            queue.async { self.restartAfterConfigurationChange() }
        }
        return engine
    }

    private func stopOnQueue(_ stream: RctlAudioStream) {
        if let player = players.removeValue(forKey: stream) {
            player.node.stop()
            engine?.detach(player.node)
        }
        guard players.isEmpty, let engine else { return }
        engine.stop()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        self.engine = nil
    }

    /// The route or hardware format changed and the engine stopped. Restart
    /// once with fresh timelines; if that fails, stop and report.
    private func restartAfterConfigurationChange() {
        guard let engine, !players.isEmpty, !engine.isRunning else { return }
        engine.prepare()
        do {
            try engine.start()
            for player in players.values {
                player.timeline.reset()
                player.node.play()
            }
        } catch {
            let streams = Array(players.keys)
            lock.audioLocked {
                for stream in streams { enabled.remove(stream) }
                levels.removeAll()
            }
            for stream in streams { stopOnQueue(stream) }
            onFailure?(.routeChanged)
        }
    }

    private func decodeOnQueue(_ opus: Data, channels: Int, stream: RctlAudioStream) {
        guard lock.audioLocked({ enabled.contains(stream) }),
              let player = players[stream], let engine, engine.isRunning else { return }
        if player.decoder?.channels != channels {
            // A mono/stereo switch rebuilds the decoder; the schedule continues.
            player.decoder = try? RctlOpusDecoder(channels: channels)
        }
        guard let decoder = player.decoder,
              let decoded = (try? decoder.decode(opus)) ?? nil,
              let buffer = stereo(from: decoded, gain: player.gain) else { return }
        let now = playheadSampleTime(of: player.node)
        switch player.timeline.place(frames: Int(buffer.frameLength), now: now) {
        case let .schedule(at: start, primed: _):
            let when = AVAudioTime(sampleTime: start, atRate: RctlOpus.sampleRate)
            player.node.scheduleBuffer(buffer, at: when, options: [], completionHandler: nil)
            let peak = buffer.floatChannelData.map {
                max(RctlAudioLevel.peak(UnsafeBufferPointer(start: $0[0], count: Int(buffer.frameLength))),
                    RctlAudioLevel.peak(UnsafeBufferPointer(start: $0[1], count: Int(buffer.frameLength))))
            } ?? 0
            let uptime = ProcessInfo.processInfo.systemUptime
            lock.audioLocked { if enabled.contains(stream) { levels[stream] = (peak, uptime) } }
        case .drop:
            lock.audioLocked { dropped[stream, default: 0] += 1 }
        }
    }

    private func playheadSampleTime(of node: AVAudioPlayerNode) -> Int64 {
        guard let render = node.lastRenderTime, render.isSampleTimeValid,
              let time = node.playerTime(forNodeTime: render), time.isSampleTimeValid else { return 0 }
        return time.sampleTime
    }

    /// Copies decoded audio into the stereo node format with the stream gain.
    private func stereo(from decoded: AVAudioPCMBuffer, gain: Float) -> AVAudioPCMBuffer? {
        let frames = Int(decoded.frameLength)
        guard frames > 0, let source = decoded.floatChannelData,
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frames)),
              let target = output.floatChannelData else { return nil }
        output.frameLength = AVAudioFrameCount(frames)
        let sourceChannels = Int(decoded.format.channelCount)
        for channel in 0..<2 {
            let input = source[min(channel, sourceChannels - 1)]
            let out = target[channel]
            if gain == 1 {
                out.update(from: input, count: frames)
            } else {
                for index in 0..<frames { out[index] = min(1, max(-1, input[index] * gain)) }
            }
        }
        return output
    }
}

#if DEBUG
extension RctlAudioPlayback {
    /// Accepts packets for `stream` without an engine (no audio hardware in
    /// tests); they are validated, counted and discarded on the queue.
    func enableForTesting(_ stream: RctlAudioStream) {
        lock.audioLocked {
            enabled.insert(stream)
            pending[stream] = 0
        }
    }
}
#endif

extension NSLock {
    /// Named apart from Foundation's iOS 16 `withLock`, which the iOS 13
    /// baseline cannot use.
    @inline(__always)
    func audioLocked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
