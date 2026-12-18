import AVFoundation
import Foundation

/// Talk: the controller's microphone, encoded as Opus and sent to the
/// device's `mic-in` channel (mono, 48 kHz, one 20 ms packet per message).
///
/// Input is raw. No voice processing, AGC or noise suppression is enabled
/// here: the calling app on the iPad applies its own after injection, and
/// processing twice erases non-speech sound (docs/MOBILE.md).
///
/// The input tap only copies samples (downmixed to mono) and hands them to
/// one serial queue, bounded to `maximumPendingBlocks`. On the queue they are
/// resampled to 48 kHz, cut into exact 960-frame frames (`RctlAudioFrameChunker`),
/// encoded and passed to `send`, which is expected to drop rather than queue
/// when the channel is congested (`RctlRealtimeSession.sendMicrophonePacket`).
public final class RctlTalkCapture: @unchecked Sendable {
    public static let maximumPendingBlocks = 8

    /// Called on an arbitrary queue when capture stops on its own (the route
    /// or input format changed). Capture is already stopped when it fires.
    public var onFailure: (@Sendable (RctlAudioPipelineError) -> Void)? {
        get { lock.audioLocked { failureHandler } }
        set { lock.audioLocked { failureHandler = newValue } }
    }

    private let send: @Sendable (Data) -> Bool
    let queue = DispatchQueue(label: "com.greatlove.rctl.audio.talk", qos: .userInteractive)

    // Guarded by `lock` (read on the tap thread).
    private let lock = NSLock()
    private var running = false
    private var generation = 0
    private var pendingBlocks = 0
    private var levelPeak: Float = 0
    private var levelAt: TimeInterval = 0
    private var sentCount = 0
    private var unsentCount = 0
    private var failureHandler: (@Sendable (RctlAudioPipelineError) -> Void)?

    // Confined to `queue`.
    private var engine: AVAudioEngine?
    private var encoder: RctlOpusEncoder?
    private var resampler: AVAudioConverter?
    private var resamplerInput: AVAudioFormat?
    private var chunker = RctlAudioFrameChunker()
    private var configurationObserver: NSObjectProtocol?

    public init(send: @escaping @Sendable (Data) -> Bool) {
        self.send = send
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    public var isRunning: Bool { lock.audioLocked { running } }

    /// Packets handed to the channel, and packets it refused (congested or closed).
    public var packetCounts: (sent: Int, unsent: Int) { lock.audioLocked { (sentCount, unsentCount) } }

    /// Recent input peak in 0...1; 0 when no input arrived for a quarter second.
    public var level: Float {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.audioLocked { now - levelAt < 0.25 ? levelPeak : 0 }
    }

    /// Opens the input and starts sending. The audio session must already be
    /// active with a category that records, and permission granted.
    public func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    try startOnQueue()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Stops sending immediately; the engine stops on the queue.
    public func stop() {
        lock.audioLocked {
            running = false
            generation &+= 1
            levelPeak = 0
        }
        queue.async { [self] in stopOnQueue() }
    }

    /// Waits until queued work has run (tests and teardown).
    public func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    // MARK: Queue

    private func startOnQueue() throws {
        if engine != nil { stopOnQueue() }
        let encoder: RctlOpusEncoder
        do { encoder = try RctlOpusEncoder() } catch { throw RctlAudioPipelineError.codecUnavailable }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32 else {
            throw RctlAudioPipelineError.microphoneUnavailable
        }
        self.encoder = encoder
        chunker.reset()
        resampler = nil
        resamplerInput = nil
        let current: Int = lock.audioLocked {
            running = true
            generation &+= 1
            pendingBlocks = 0
            sentCount = 0
            unsentCount = 0
            return generation
        }
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(RctlOpus.framesPerPacket), format: format) { [weak self] buffer, _ in
            self?.ingest(buffer, generation: current)
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.fail(.routeChanged, generation: current)
        }
        self.engine = engine
        engine.prepare()
        do {
            try engine.start()
        } catch {
            lock.audioLocked { running = false }
            stopOnQueue()
            throw RctlAudioPipelineError.microphoneUnavailable
        }
    }

    private func stopOnQueue() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        encoder = nil
        resampler = nil
        resamplerInput = nil
        chunker.reset()
    }

    private func fail(_ error: RctlAudioPipelineError, generation failed: Int) {
        let handler: (@Sendable (RctlAudioPipelineError) -> Void)? = lock.audioLocked {
            guard running, generation == failed else { return nil }
            running = false
            generation &+= 1
            levelPeak = 0
            return failureHandler
        }
        guard let handler else { return }
        queue.async { [self] in stopOnQueue() }
        handler(error)
    }

    /// Runs on the tap's thread: copy, downmix and hand off. Nothing here
    /// blocks beyond the short lock.
    private func ingest(_ buffer: AVAudioPCMBuffer, generation tapGeneration: Int) {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, let data = buffer.floatChannelData else { return }
        let admitted: Bool = lock.audioLocked {
            guard running, generation == tapGeneration, pendingBlocks < Self.maximumPendingBlocks else { return false }
            pendingBlocks += 1
            return true
        }
        guard admitted else { return }
        var mono = [Float](repeating: 0, count: frames)
        let scale = 1 / Float(channels)
        for channel in 0..<channels {
            let source = data[channel]
            for index in 0..<frames { mono[index] += source[index] * scale }
        }
        let rate = buffer.format.sampleRate
        let block = mono
        queue.async { [self] in
            lock.audioLocked { pendingBlocks = max(0, pendingBlocks - 1) }
            process(block, sampleRate: rate, generation: tapGeneration)
        }
    }

    func process(_ samples: [Float], sampleRate: Double, generation tapGeneration: Int) {
        guard lock.audioLocked({ running && generation == tapGeneration }), let encoder else { return }
        let resampled = sampleRate == RctlOpus.sampleRate ? samples : resample(samples, from: sampleRate)
        for frame in chunker.append(resampled) {
            let packet: Data? = frame.withUnsafeBufferPointer { pointer in
                let peak = RctlAudioLevel.peak(pointer)
                let now = ProcessInfo.processInfo.systemUptime
                lock.audioLocked {
                    levelPeak = peak
                    levelAt = now
                }
                return (try? encoder.encode(pointer)) ?? nil
            }
            guard let packet else { continue }
            let delivered = send(packet)
            lock.audioLocked {
                if delivered { sentCount += 1 } else { unsentCount += 1 }
            }
        }
    }

    /// Streams `samples` through one converter so filter state carries over
    /// between blocks (no clicks at block boundaries).
    private func resample(_ samples: [Float], from sampleRate: Double) -> [Float] {
        guard sampleRate > 0, !samples.isEmpty, let output = RctlOpus.pcmFormat(channels: 1) else { return [] }
        if resamplerInput?.sampleRate != sampleRate {
            guard let input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return [] }
            resamplerInput = input
            resampler = AVAudioConverter(from: input, to: output)
        }
        guard let resampler, let inputFormat = resamplerInput,
              let source = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = source.floatChannelData?[0] else { return [] }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        source.frameLength = AVAudioFrameCount(samples.count)
        let capacity = AVAudioFrameCount(ceil(Double(samples.count) * RctlOpus.sampleRate / sampleRate) + 64)
        guard let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        let status = resampler.convert(to: target, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return source
        }
        guard status != .error, let result = target.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: result, count: Int(target.frameLength)))
    }

#if DEBUG
    /// Arms the pipeline without opening an input, so tests can feed blocks
    /// through `process` on the queue. Returns the generation to pass.
    func armForTesting() throws -> Int {
        let encoder = try RctlOpusEncoder()
        return queue.sync {
            self.encoder = encoder
            chunker.reset()
            return lock.audioLocked {
                running = true
                generation &+= 1
                return generation
            }
        }
    }

    func ingestForTesting(_ buffer: AVAudioPCMBuffer, generation: Int) {
        ingest(buffer, generation: generation)
    }
#endif
}
