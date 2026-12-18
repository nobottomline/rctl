import Accelerate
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
    private let gains: StreamSlots<Float>

    // Guarded by `lock` (read on the network thread).
    private let lock = NSLock()
    private var enabled = StreamSlots(playback: false, roomMicrophone: false)
    private var queued = StreamSlots<[(packet: Data, channels: Int)]>(playback: [], roomMicrophone: [])
    private var drainScheduled = false
    private var levels = StreamSlots<(peak: Float, at: TimeInterval)?>(playback: nil, roomMicrophone: nil)
    private var dropped = StreamSlots(playback: 0, roomMicrophone: 0)
    private var failureHandler: (@Sendable (RctlAudioPipelineError) -> Void)?

    // Confined to `queue`.
    private var engine: AVAudioEngine?
    private var players = StreamSlots<StreamPlayer?>(playback: nil, roomMicrophone: nil)
    private var configurationObserver: NSObjectProtocol?
    private let outputFormat: AVAudioFormat

    private struct StreamSlots<Value> {
        var playback: Value
        var roomMicrophone: Value

        @inline(__always)
        subscript(_ stream: RctlAudioStream) -> Value {
            get {
                switch stream {
                case .playback: playback
                case .roomMicrophone: roomMicrophone
                }
            }
            set {
                switch stream {
                case .playback: playback = newValue
                case .roomMicrophone: roomMicrophone = newValue
                }
            }
        }
    }

    /// Bounded pool of reusable stereo output buffers returned by AVAudioPlayerNode's
    /// `.dataConsumed` callback so steady-state 50 Hz playback allocates no PCM buffers.
    private final class StereoBufferPool: @unchecked Sendable {
        private let lock = NSLock()
        private var free: [AVAudioPCMBuffer] = []
        private let maxCount = 16

        func acquire(format: AVAudioFormat, frameCapacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
            let recycled: AVAudioPCMBuffer? = lock.audioLocked {
                while let candidate = free.popLast() {
                    if candidate.frameCapacity >= frameCapacity {
                        return candidate
                    }
                }
                return nil
            }
            if let recycled { return recycled }
            let cap = max(frameCapacity, AVAudioFrameCount(RctlOpus.framesPerPacket * 2))
            return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap)
        }

        func release(_ buffer: AVAudioPCMBuffer) {
            lock.audioLocked {
                guard free.count < maxCount else { return }
                free.append(buffer)
            }
        }

        func clear() {
            lock.audioLocked { free.removeAll(keepingCapacity: false) }
        }
    }

    /// Transfers exclusive ownership of a scheduled buffer back to the pool once
    /// AudioToolbox signals `.dataConsumed` (the producer retains no reference).
    private struct SendablePCMBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private final class StreamPlayer {
        let node = AVAudioPlayerNode()
        let pool = StereoBufferPool()
        var decoder: RctlOpusDecoder?
        var timeline = RctlAudioJitterTimeline()
        let gain: Float
        init(gain: Float) { self.gain = gain }
    }

    public init(gains: [RctlAudioStream: Float] = RctlAudioPlayback.defaultGains) {
        self.gains = StreamSlots(
            playback: gains[.playback] ?? 1,
            roomMicrophone: gains[.roomMicrophone] ?? 1
        )
        // Both streams play through stereo nodes; mono is copied to both sides.
        outputFormat = RctlOpus.pcmFormat(channels: 2)!
        queued.playback.reserveCapacity(Self.maximumPendingPackets)
        queued.roomMicrophone.reserveCapacity(Self.maximumPendingPackets)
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
                        enabled[stream] = true
                        queued[stream].removeAll(keepingCapacity: true)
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
            enabled[stream] = false
            queued[stream].removeAll(keepingCapacity: true)
            levels[stream] = nil
        }
        queue.async { [self] in stopOnQueue(stream) }
    }

    public func stopAll() {
        lock.audioLocked {
            enabled.playback = false
            enabled.roomMicrophone = false
            queued.playback.removeAll(keepingCapacity: true)
            queued.roomMicrophone.removeAll(keepingCapacity: true)
            levels.playback = nil
            levels.roomMicrophone = nil
        }
        queue.async { [self] in
            stopOnQueue(.playback)
            stopOnQueue(.roomMicrophone)
        }
    }

    /// Waits until queued work (stops, decodes) has run. Tests and teardown.
    public func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    public func isEnabled(_ stream: RctlAudioStream) -> Bool {
        lock.audioLocked { enabled[stream] }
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
        lock.audioLocked { dropped[stream] }
    }

    // MARK: RctlAudioPacketReceiver

    public func receive(_ packet: Data, from stream: RctlAudioStream) {
        // `[channels:1][Opus]`; the channel count is 1 or 2.
        guard packet.count >= 2, packet.count <= RctlOpus.maximumPacketBytes + 1 else { return }
        let channels = Int(packet[packet.startIndex])
        guard channels == 1 || channels == 2 else { return }
        let shouldSchedule: Bool = lock.audioLocked {
            guard enabled[stream] else { return false }
            guard queued[stream].count < Self.maximumPendingPackets else {
                dropped[stream] += 1
                return false
            }
            queued[stream].append((packet, channels))
            if drainScheduled { return false }
            drainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        queue.async { [self] in
            drainQueuedOnQueue()
        }
    }

    // MARK: Queue

    private func startOnQueue(_ stream: RctlAudioStream) throws {
        if players[stream] != nil, engine?.isRunning == true { return }
        let engine = engine ?? makeEngine()
        let player = players[stream] ?? StreamPlayer(gain: gains[stream])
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
        // A `start` queued before a `stop` sets the flag after `stop` cleared
        // it; the stop that follows it on the queue clears it again, so a
        // stopped player never accepts packets.
        lock.audioLocked {
            enabled[stream] = false
            queued[stream].removeAll(keepingCapacity: true)
            levels[stream] = nil
        }
        if let player = players[stream] {
            players[stream] = nil
            player.node.stop()
            player.pool.clear()
            engine?.detach(player.node)
        }
        guard players.playback == nil, players.roomMicrophone == nil, let engine else { return }
        engine.stop()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        self.engine = nil
    }

    /// The route or hardware format changed and the engine stopped. Restart
    /// once with fresh timelines; if that fails, stop and report.
    private func restartAfterConfigurationChange() {
        guard let engine, (players.playback != nil || players.roomMicrophone != nil), !engine.isRunning else { return }
        engine.prepare()
        do {
            try engine.start()
            if let p = players.playback {
                p.timeline.reset()
                p.node.play()
            }
            if let p = players.roomMicrophone {
                p.timeline.reset()
                p.node.play()
            }
        } catch {
            let hadPlayback = players.playback != nil
            let hadRoom = players.roomMicrophone != nil
            lock.audioLocked {
                if hadPlayback { enabled.playback = false; levels.playback = nil }
                if hadRoom { enabled.roomMicrophone = false; levels.roomMicrophone = nil }
            }
            if hadPlayback { stopOnQueue(.playback) }
            if hadRoom { stopOnQueue(.roomMicrophone) }
            onFailure?(.routeChanged)
        }
    }

    private func drainQueuedOnQueue() {
        var playbackBatch: [(packet: Data, channels: Int)] = []
        var roomBatch: [(packet: Data, channels: Int)] = []
        playbackBatch.reserveCapacity(Self.maximumPendingPackets)
        roomBatch.reserveCapacity(Self.maximumPendingPackets)

        while true {
            var playbackEnabled = false
            var roomEnabled = false
            let hasWork: Bool = lock.audioLocked {
                if queued.playback.isEmpty && queued.roomMicrophone.isEmpty {
                    drainScheduled = false
                    return false
                }
                playbackEnabled = enabled.playback
                roomEnabled = enabled.roomMicrophone
                swap(&playbackBatch, &queued.playback)
                swap(&roomBatch, &queued.roomMicrophone)
                return true
            }
            if !hasWork { return }

            if playbackEnabled && !playbackBatch.isEmpty {
                for item in playbackBatch {
                    decodeOnQueue(packet: item.packet, channels: item.channels, stream: .playback)
                }
            }
            playbackBatch.removeAll(keepingCapacity: true)

            if roomEnabled && !roomBatch.isEmpty {
                for item in roomBatch {
                    decodeOnQueue(packet: item.packet, channels: item.channels, stream: .roomMicrophone)
                }
            }
            roomBatch.removeAll(keepingCapacity: true)
        }
    }

    private func decodeOnQueue(packet: Data, channels: Int, stream: RctlAudioStream) {
        guard let player = players[stream], let engine, engine.isRunning else { return }
        if player.decoder?.channels != channels {
            // A mono/stereo switch rebuilds the decoder; the schedule continues.
            player.decoder = try? RctlOpusDecoder(channels: channels)
        }
        guard let decoder = player.decoder else { return }
        let decoded: AVAudioPCMBuffer? = packet.withUnsafeBytes { raw in
            guard raw.count >= 2 else { return nil }
            let opus = UnsafeRawBufferPointer(rebasing: raw[1...])
            return (try? decoder.decodeIntoScratch(opus)) ?? nil
        }
        guard let decoded else { return }
        let frames = Int(decoded.frameLength)
        guard frames > 0 else { return }
        let now = playheadSampleTime(of: player.node)
        switch player.timeline.place(frames: frames, now: now) {
        case let .schedule(at: start, primed: _):
            guard let output = player.pool.acquire(format: outputFormat, frameCapacity: AVAudioFrameCount(frames)),
                  let peak = Self.fillStereoAndPeak(from: decoded, into: output, gain: player.gain) else { return }
            let when = AVAudioTime(sampleTime: start, atRate: RctlOpus.sampleRate)
            let pool = player.pool
            let boxed = SendablePCMBuffer(buffer: output)
            player.node.scheduleBuffer(output, at: when, options: [], completionCallbackType: .dataConsumed) { [weak pool] _ in
                pool?.release(boxed.buffer)
            }
            let uptime = ProcessInfo.processInfo.systemUptime
            lock.audioLocked { if enabled[stream] { levels[stream] = (peak, uptime) } }
        case .drop:
            lock.audioLocked { dropped[stream] += 1 }
        }
    }

    private func playheadSampleTime(of node: AVAudioPlayerNode) -> Int64 {
        guard let render = node.lastRenderTime, render.isSampleTimeValid,
              let time = node.playerTime(forNodeTime: render), time.isSampleTimeValid else { return 0 }
        return time.sampleTime
    }

    /// Copies decoded audio into a reusable stereo buffer with stream gain and
    /// computes the clamped peak level in one pass.
    static func fillStereoAndPeak(from decoded: AVAudioPCMBuffer, into output: AVAudioPCMBuffer, gain: Float) -> Float? {
        let frames = Int(decoded.frameLength)
        guard frames > 0,
              AVAudioFrameCount(frames) <= output.frameCapacity,
              let source = decoded.floatChannelData,
              let target = output.floatChannelData else { return nil }
        output.frameLength = AVAudioFrameCount(frames)
        let sourceChannels = Int(decoded.format.channelCount)
        if sourceChannels == 1 {
            let input = source[0]
            let left = target[0]
            let right = target[1]
            let peak: Float
            if gain == 1 {
                left.update(from: input, count: frames)
                right.update(from: input, count: frames)
                peak = RctlAudioLevel.peak(UnsafeBufferPointer(start: left, count: frames))
            } else {
                peak = scaleClampAndPeak(input: input, output: left, count: frames, gain: gain)
                right.update(from: left, count: frames)
            }
            return peak
        }
        let in0 = source[0]
        let in1 = source[1]
        let out0 = target[0]
        let out1 = target[1]
        if gain == 1 {
            out0.update(from: in0, count: frames)
            out1.update(from: in1, count: frames)
            let p0 = RctlAudioLevel.peak(UnsafeBufferPointer(start: out0, count: frames))
            let p1 = RctlAudioLevel.peak(UnsafeBufferPointer(start: out1, count: frames))
            return max(p0, p1)
        }
        let p0 = scaleClampAndPeak(input: in0, output: out0, count: frames, gain: gain)
        let p1 = scaleClampAndPeak(input: in1, output: out1, count: frames, gain: gain)
        return max(p0, p1)
    }

    private static func scaleClampAndPeak(
        input: UnsafePointer<Float>,
        output: UnsafeMutablePointer<Float>,
        count: Int,
        gain: Float
    ) -> Float {
        var g = gain
        vDSP_vsmul(input, 1, &g, output, 1, vDSP_Length(count))
        var low: Float = -1
        var high: Float = 1
        vDSP_vclip(output, 1, &low, &high, output, 1, vDSP_Length(count))
        return RctlAudioLevel.peak(UnsafeBufferPointer(start: output, count: count))
    }
}

#if DEBUG
extension RctlAudioPlayback {
    /// Accepts packets for `stream` without an engine (no audio hardware in
    /// tests); they are validated, counted and discarded on the queue.
    func enableForTesting(_ stream: RctlAudioStream) {
        lock.audioLocked {
            enabled[stream] = true
            queued[stream].removeAll(keepingCapacity: true)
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
