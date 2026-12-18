import Accelerate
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

    private final class SampleBlock: @unchecked Sendable {
        var pointer: UnsafeMutablePointer<Float>
        var capacity: Int
        var count: Int

        init(capacity: Int) {
            self.capacity = capacity
            self.count = 0
            self.pointer = .allocate(capacity: capacity)
        }

        func ensureCapacity(_ required: Int) {
            guard required > capacity else { return }
            pointer.deallocate()
            pointer = .allocate(capacity: required)
            capacity = required
        }

        deinit {
            pointer.deallocate()
        }
    }

    // Guarded by `lock` (read on the tap thread).
    private let lock = NSLock()
    private var running = false
    private var generation = 0
    private var pendingBlocks = 0
    private var levelPeak: Float = 0
    private var levelAt: TimeInterval = 0
    private var sentCount = 0
    private var unsentCount = 0
    private var freeBlocks: [SampleBlock] = []
    private var failureHandler: (@Sendable (RctlAudioPipelineError) -> Void)?

    // Confined to `queue`.
    private var engine: AVAudioEngine?
    private var encoder: RctlOpusEncoder?
    private var resampler: AVAudioConverter?
    private var resamplerInput: AVAudioFormat?
    private let resamplerOutputFormat = RctlOpus.pcmFormat(channels: 1)
    private var resamplerSourceBuffer: AVAudioPCMBuffer?
    private var resamplerTargetBuffer: AVAudioPCMBuffer?
    private var chunker = RctlAudioFrameChunker()
    private var configurationObserver: NSObjectProtocol?

    private static let maxPooledBlockSamples = 16_384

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
        resamplerSourceBuffer = nil
        resamplerTargetBuffer = nil
        let current: Int = lock.audioLocked {
            running = true
            generation &+= 1
            pendingBlocks = 0
            sentCount = 0
            unsentCount = 0
            freeBlocks.removeAll(keepingCapacity: true)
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
        resamplerSourceBuffer = nil
        resamplerTargetBuffer = nil
        chunker.reset()
        // A `start` queued before a `stop` marks the pipeline running after
        // `stop` cleared it; the stop that follows on the queue clears it.
        lock.audioLocked {
            running = false
            levelPeak = 0
            freeBlocks.removeAll(keepingCapacity: false)
        }
    }

    private func fail(_ error: RctlAudioPipelineError, generation failed: Int) {
        let outcome: (stop: Bool, handler: (@Sendable (RctlAudioPipelineError) -> Void)?) = lock.audioLocked {
            guard running, generation == failed else { return (false, nil) }
            running = false
            generation &+= 1
            levelPeak = 0
            return (true, failureHandler)
        }
        guard outcome.stop else { return }
        // The engine and tap stop whether or not anyone listens for failures.
        queue.async { [self] in stopOnQueue() }
        outcome.handler?(error)
    }

    /// Runs on the tap's thread: copy, downmix and hand off into a recycled
    /// sample buffer so steady-state audio callbacks avoid heap allocation.
    private func ingest(_ buffer: AVAudioPCMBuffer, generation tapGeneration: Int) {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, let data = buffer.floatChannelData else { return }
        var recycled: SampleBlock?
        let admitted: Bool = lock.audioLocked {
            guard running, generation == tapGeneration, pendingBlocks < Self.maximumPendingBlocks else { return false }
            pendingBlocks += 1
            recycled = freeBlocks.popLast()
            return true
        }
        guard admitted else { return }
        let block = recycled ?? SampleBlock(capacity: max(frames, RctlOpus.framesPerPacket))
        block.ensureCapacity(frames)
        block.count = frames
        let dst = block.pointer
        if channels == 1 {
            dst.update(from: data[0], count: frames)
        } else if channels == 2 {
            vDSP_vadd(data[0], 1, data[1], 1, dst, 1, vDSP_Length(frames))
            var half: Float = 0.5
            vDSP_vsmul(dst, 1, &half, dst, 1, vDSP_Length(frames))
        } else {
            var scale = 1 / Float(channels)
            vDSP_vsmul(data[0], 1, &scale, dst, 1, vDSP_Length(frames))
            for channel in 1..<channels {
                vDSP_vsma(data[channel], 1, &scale, dst, 1, dst, 1, vDSP_Length(frames))
            }
        }
        let rate = buffer.format.sampleRate
        queue.async { [self] in
            let active: Bool = lock.audioLocked {
                if pendingBlocks > 0 { pendingBlocks -= 1 }
                return running && generation == tapGeneration
            }
            if active {
                processBuffer(UnsafeBufferPointer(start: block.pointer, count: block.count), sampleRate: rate)
            }
            if block.capacity <= Self.maxPooledBlockSamples {
                lock.audioLocked {
                    if running, freeBlocks.count < Self.maximumPendingBlocks + 2 {
                        freeBlocks.append(block)
                    }
                }
            }
        }
    }

    func process(_ samples: [Float], sampleRate: Double, generation tapGeneration: Int) {
        guard lock.audioLocked({ running && generation == tapGeneration }) else { return }
        samples.withUnsafeBufferPointer { pointer in
            processBuffer(pointer, sampleRate: sampleRate)
        }
    }

    private func processBuffer(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double) {
        guard let encoder, !samples.isEmpty else { return }
        var lastPeak: Float?
        var sentDelta = 0
        var unsentDelta = 0

        let sendPacket = send
        let encodeFrame: (UnsafeBufferPointer<Float>) -> Void = { pointer in
            lastPeak = RctlAudioLevel.peak(pointer)
            guard let packet = (try? encoder.encode(pointer)) ?? nil else { return }
            if sendPacket(packet) { sentDelta += 1 } else { unsentDelta += 1 }
        }

        if sampleRate == RctlOpus.sampleRate {
            chunker.append(samples, emit: encodeFrame)
        } else if let resampled = resampleToPointer(samples, from: sampleRate) {
            chunker.append(resampled, emit: encodeFrame)
        }

        if lastPeak != nil || sentDelta > 0 || unsentDelta > 0 {
            let now = ProcessInfo.processInfo.systemUptime
            lock.audioLocked {
                if let peak = lastPeak {
                    levelPeak = peak
                    levelAt = now
                }
                sentCount += sentDelta
                unsentCount += unsentDelta
            }
        }
    }

    /// Streams `samples` through one converter and reusable PCM buffers so
    /// filter state carries over between blocks with zero per-block allocations.
    private func resampleToPointer(_ samples: UnsafeBufferPointer<Float>, from sampleRate: Double) -> UnsafeBufferPointer<Float>? {
        guard sampleRate > 0, !samples.isEmpty, let base = samples.baseAddress,
              let output = resamplerOutputFormat else { return nil }
        if resamplerInput?.sampleRate != sampleRate {
            guard let input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return nil }
            resamplerInput = input
            resampler = AVAudioConverter(from: input, to: output)
            resamplerSourceBuffer = nil
        }
        guard let resampler, let inputFormat = resamplerInput else { return nil }
        let inputFrames = AVAudioFrameCount(samples.count)
        if resamplerSourceBuffer == nil || resamplerSourceBuffer!.frameCapacity < inputFrames {
            resamplerSourceBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: max(inputFrames, 1_024))
        }
        guard let source = resamplerSourceBuffer, let channel = source.floatChannelData?[0] else { return nil }
        channel.update(from: base, count: samples.count)
        source.frameLength = inputFrames

        let targetCapacity = AVAudioFrameCount(ceil(Double(samples.count) * RctlOpus.sampleRate / sampleRate) + 64)
        if resamplerTargetBuffer == nil || resamplerTargetBuffer!.frameCapacity < targetCapacity {
            resamplerTargetBuffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: max(targetCapacity, 2_048))
        }
        guard let target = resamplerTargetBuffer else { return nil }
        target.frameLength = 0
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
        guard status != .error, let result = target.floatChannelData?[0], target.frameLength > 0 else { return nil }
        return UnsafeBufferPointer(start: result, count: Int(target.frameLength))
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

    /// What `startOnQueue` does to the flags, without opening an input. Call
    /// on `queue`.
    func markStartedOnQueueForTesting() -> Int {
        lock.audioLocked {
            running = true
            generation &+= 1
            return generation
        }
    }

    func failForTesting(_ error: RctlAudioPipelineError, generation: Int) {
        fail(error, generation: generation)
    }

    /// True while the pipeline holds its encoder (armed or running).
    var isArmedForTesting: Bool {
        queue.sync { encoder != nil }
    }
#endif
}
