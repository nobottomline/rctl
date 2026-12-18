import AVFoundation
import Foundation
import Testing
@testable import RctlRealtime

@Suite("Opus codec")
struct AudioCodecTests {
    /// A 440 Hz tone at half scale, continuous across frames.
    static func tone(frames: Int, offset: Int, rate: Double = RctlOpus.sampleRate) -> [Float] {
        (0..<frames).map { index in
            Float(0.5 * sin(2 * Double.pi * 440 * Double(index + offset) / rate))
        }
    }

    @Test("Encoding and decoding a tone round-trips; the first packet is short (pre-roll)")
    func roundTrip() throws {
        let encoder = try RctlOpusEncoder()
        let decoder = try RctlOpusDecoder(channels: 1)
        var packets: [Data] = []
        for index in 0..<25 {
            let frame = Self.tone(frames: RctlOpus.framesPerPacket, offset: index * RctlOpus.framesPerPacket)
            if let packet = try frame.withUnsafeBufferPointer({ try encoder.encode($0) }) {
                #expect(packet.count > 0 && packet.count <= RctlOpus.maximumPacketBytes)
                packets.append(packet)
            }
        }
        #expect(packets.count >= 23, "encoder may hold back at most its look-ahead")

        var frameCounts: [Int] = []
        var peak: Float = 0
        for packet in packets {
            guard let pcm = try decoder.decode(packet) else { frameCounts.append(0); continue }
            frameCounts.append(Int(pcm.frameLength))
            #expect(pcm.format.sampleRate == RctlOpus.sampleRate)
            #expect(pcm.format.channelCount == 1)
            let samples = UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength))
            peak = max(peak, RctlAudioLevel.peak(samples))
        }
        #expect(frameCounts[0] < RctlOpus.framesPerPacket, "codec pre-roll shortens the first packet")
        #expect(frameCounts.dropFirst(2).allSatisfy { $0 == RctlOpus.framesPerPacket })
        #expect(peak > 0.3 && peak <= 1, "the tone survives the round trip at roughly its level")
    }

    @Test("Stereo packets decode to two channels")
    func stereoDecoder() throws {
        let decoder = try RctlOpusDecoder(channels: 2)
        #expect(decoder.outputFormat.channelCount == 2)
        #expect(throws: RctlOpusError.unsupportedChannelCount(3)) { try RctlOpusDecoder(channels: 3) }
        #expect(throws: RctlOpusError.unsupportedChannelCount(0)) { try RctlOpusDecoder(channels: 0) }
    }

    @Test("Malformed input is refused without crashing")
    func malformedInput() throws {
        let decoder = try RctlOpusDecoder(channels: 1)
        #expect(throws: RctlOpusError.invalidPacket) { try decoder.decode(Data()) }
        #expect(throws: RctlOpusError.invalidPacket) {
            try decoder.decode(Data(repeating: 0xAB, count: RctlOpus.maximumPacketBytes + 1))
        }
        // Random bytes either decode to something or fail; neither may trap.
        _ = try? decoder.decode(Data([0xFF, 0x00, 0x13, 0x37, 0x42]))

        let encoder = try RctlOpusEncoder()
        let short = [Float](repeating: 0, count: 100)
        #expect(throws: RctlOpusError.invalidFrame) { try short.withUnsafeBufferPointer { try encoder.encode($0) } }
    }
}

@Suite("Audio jitter timeline")
struct AudioJitterTimelineTests {
    let frame = RctlOpus.framesPerPacket
    let policy = RctlAudioJitterTimeline.Policy.realtime

    @Test("The first packet primes the target cushion; steady packets follow back to back")
    func primesAndStreams() {
        var timeline = RctlAudioJitterTimeline()
        #expect(timeline.place(frames: frame, now: 1_000) == .schedule(at: 1_000 + policy.target, primed: true))
        var now: Int64 = 1_000
        for index in 1...100 {
            now += Int64(frame)
            let expected = 1_000 + policy.target + Int64(index * frame)
            #expect(timeline.place(frames: frame, now: now) == .schedule(at: expected, primed: false))
            #expect(timeline.lead(at: now) == policy.target + Int64(frame))
        }
        #expect(timeline.droppedPackets == 0 && timeline.underruns == 0)
    }

    @Test("A burst after a stall is capped instead of becoming latency")
    func burstIsCapped() {
        var timeline = RctlAudioJitterTimeline()
        var scheduled = 0
        var dropped = 0
        // 100 packets (2 s of audio) arrive at the same instant.
        for _ in 0..<100 {
            switch timeline.place(frames: frame, now: 0) {
            case .schedule: scheduled += 1
            case .drop(.overCap): dropped += 1
            case .drop(.trim): break
            }
        }
        #expect(timeline.lead(at: 0) <= policy.hardCap + Int64(frame))
        #expect(scheduled <= Int((policy.hardCap - policy.target) / Int64(frame)) + 1)
        #expect(dropped == 100 - scheduled)
    }

    @Test("After a gap the cushion is rebuilt once, not accumulated")
    func recoversAfterGap() {
        var timeline = RctlAudioJitterTimeline()
        var now: Int64 = 0
        for _ in 0..<10 {
            _ = timeline.place(frames: frame, now: now)
            now += Int64(frame)
        }
        // Network silence for one second: playback runs dry.
        now += 48_000
        #expect(timeline.place(frames: frame, now: now) == .schedule(at: now + policy.target, primed: true))
        #expect(timeline.underruns == 1)
        for _ in 0..<20 {
            now += Int64(frame)
            _ = timeline.place(frames: frame, now: now)
            #expect(timeline.lead(at: now) == policy.target + Int64(frame))
        }
    }

    @Test("A lead that stays high drains back to the target")
    func trimsPersistentLead() {
        var timeline = RctlAudioJitterTimeline()
        var now: Int64 = 0
        _ = timeline.place(frames: frame, now: now)
        // A burst of 12 packets inflates the lead to ~370 ms.
        for _ in 0..<12 { _ = timeline.place(frames: frame, now: now) }
        let inflated = timeline.lead(at: now)
        #expect(inflated > policy.target + policy.trimMargin)
        var trims = 0
        for _ in 0..<200 {
            now += Int64(frame)
            if case .drop(.trim) = timeline.place(frames: frame, now: now) { trims += 1 }
        }
        #expect(trims > 0)
        #expect(timeline.lead(at: now) <= policy.target + Int64(frame))
    }

    @Test("Reset forgets the schedule")
    func reset() {
        var timeline = RctlAudioJitterTimeline()
        _ = timeline.place(frames: frame, now: 500)
        timeline.reset()
        #expect(timeline.nextStart == nil)
        #expect(timeline.place(frames: frame, now: 9_000) == .schedule(at: 9_000 + policy.target, primed: true))
        #expect(timeline.underruns == 0, "a reset is not an underrun")
    }
}

@Suite("Talk framing")
struct AudioTalkFramingTests {
    @Test("Arbitrary blocks become exact 960-sample frames in order")
    func exactFrames() {
        var chunker = RctlAudioFrameChunker()
        var frames: [[Float]] = []
        var counter: Float = 0
        for size in [100, 1_000, 5, 2_000, 333, 1] {
            let block = (0..<size).map { _ -> Float in
                counter += 1
                return counter
            }
            frames += chunker.append(block)
        }
        let total = 100 + 1_000 + 5 + 2_000 + 333 + 1
        #expect(frames.count == total / 960)
        #expect(frames.allSatisfy { $0.count == 960 })
        #expect(chunker.pendingSamples == total % 960)
        let flat = frames.flatMap { $0 }
        #expect(flat == (1...flat.count).map(Float.init), "no sample lost or reordered")
    }

    @Test("A stalled consumer keeps only the newest frames")
    func boundedBacklog() {
        var chunker = RctlAudioFrameChunker(frameLength: 960, capacity: 4)
        // One block of 10 frames plus change: only the newest 4 complete frames survive.
        let block = (0..<(960 * 10 + 50)).map { Float($0) }
        let frames = chunker.append(block)
        #expect(frames.count == 4)
        #expect(chunker.discardedSamples == 960 * 6)
        #expect(frames.first?.first == Float(960 * 6), "oldest audio is the audio dropped")
        #expect(chunker.pendingSamples == 50)
    }

    @Test("Talk capture encodes processed blocks and counts refused sends")
    func captureEncodesAndSends() async throws {
        let sent = PacketBox()
        let capture = RctlTalkCapture { packet in
            sent.append(packet)
            return sent.count % 2 == 0
        }
        let generation = try capture.armForTesting()
        let samples = AudioCodecTests.tone(frames: 960 * 6, offset: 0)
        capture.queue.async { capture.process(samples, sampleRate: 48_000, generation: generation) }
        await capture.drain()
        #expect(sent.count >= 4 && sent.count <= 6)
        #expect(sent.packets.allSatisfy { $0.count > 0 && $0.count <= RctlOpus.maximumPacketBytes })
        let counts = capture.packetCounts
        #expect(counts.sent + counts.unsent == sent.count)
        #expect(capture.level > 0.3)

        // 44.1 kHz input is resampled: 4410 samples ≈ 4800 at 48 kHz = 5 frames.
        let before = sent.count
        let input = AudioCodecTests.tone(frames: 4_410, offset: 0, rate: 44_100)
        capture.queue.async { capture.process(input, sampleRate: 44_100, generation: generation) }
        await capture.drain()
        #expect(sent.count - before >= 3 && sent.count - before <= 6)

        // After stop, late blocks of the old generation are ignored.
        capture.stop()
        await capture.drain()
        let stopped = sent.count
        capture.queue.async { capture.process(samples, sampleRate: 48_000, generation: generation) }
        await capture.drain()
        #expect(sent.count == stopped)
        #expect(capture.level == 0)
    }

    @Test("Tap blocks beyond the pending bound are dropped")
    func boundedTapHandoff() async throws {
        let capture = RctlTalkCapture { _ in true }
        let generation = try capture.armForTesting()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        buffer.frameLength = 480
        let gate = DispatchSemaphore(value: 0)
        capture.queue.async { gate.wait() }
        for _ in 0..<(RctlTalkCapture.maximumPendingBlocks + 10) {
            capture.ingestForTesting(buffer, generation: generation)
        }
        gate.signal()
        await capture.drain()
        // 8 blocks of 480 frames = 3840 samples = 4 frames encoded at most.
        let counts = capture.packetCounts
        #expect(counts.sent <= 4)
        capture.stop()
    }
}

@Suite("Audio playback intake")
struct AudioPlaybackIntakeTests {
    @Test("Packets are refused while a stream is off or malformed")
    func refusesWhenOffOrMalformed() async {
        let playback = RctlAudioPlayback()
        playback.receive(Data([1, 0xFC, 0xFF]), from: .playback)
        #expect(playback.droppedPackets(of: .playback) == 0, "a disabled stream ignores packets silently")
        playback.enableForTesting(.playback)
        playback.receive(Data([1]), from: .playback)
        playback.receive(Data([3, 0xFC]), from: .playback)
        playback.receive(Data([0, 0xFC]), from: .playback)
        playback.receive(Data(repeating: 1, count: RctlOpus.maximumPacketBytes + 2), from: .playback)
        await playback.drain()
        #expect(playback.level(of: .playback) == 0)
        #expect(!playback.isEnabled(.roomMicrophone))
    }

    @Test("A stalled decoder queue bounds pending packets per stream")
    func boundedPending() async {
        let playback = RctlAudioPlayback()
        playback.enableForTesting(.roomMicrophone)
        let gate = DispatchSemaphore(value: 0)
        playback.queue.async { gate.wait() }
        for _ in 0..<30 { playback.receive(Data([1, 0xFC, 0xFF, 0xFE]), from: .roomMicrophone) }
        #expect(playback.droppedPackets(of: .roomMicrophone) == 30 - RctlAudioPlayback.maximumPendingPackets)
        gate.signal()
        await playback.drain()
        // The queue drained: new packets are admitted again.
        playback.receive(Data([1, 0xFC, 0xFF, 0xFE]), from: .roomMicrophone)
        #expect(playback.droppedPackets(of: .roomMicrophone) == 30 - RctlAudioPlayback.maximumPendingPackets)
        playback.stop(.roomMicrophone)
        playback.receive(Data([1, 0xFC, 0xFF, 0xFE]), from: .roomMicrophone)
        await playback.drain()
        #expect(!playback.isEnabled(.roomMicrophone))
    }
}

@Suite("Audio stop races")
struct AudioStopRaceTests {
    @Test("A start that runs after stop leaves playback stopped")
    func playbackStopAfterQueuedStart() async {
        let playback = RctlAudioPlayback()
        let gate = DispatchSemaphore(value: 0)
        playback.queue.async { gate.wait() }
        // The start's queue block (flag set after starting) is queued before stop.
        playback.queue.async { playback.enableForTesting(.playback) }
        playback.stop(.playback)
        gate.signal()
        await playback.drain()
        #expect(!playback.isEnabled(.playback))
        playback.receive(Data([1, 0xFC, 0xFF]), from: .playback)
        await playback.drain()
        #expect(playback.droppedPackets(of: .playback) == 0, "a stopped stream ignores packets")
    }

    @Test("A Talk start that runs after stop leaves Talk stopped")
    func talkStopAfterQueuedStart() async {
        let capture = RctlTalkCapture { _ in true }
        let gate = DispatchSemaphore(value: 0)
        capture.queue.async { gate.wait() }
        capture.queue.async { _ = capture.markStartedOnQueueForTesting() }
        capture.stop()
        gate.signal()
        await capture.drain()
        #expect(!capture.isRunning)
    }

    @Test("A Talk failure stops the pipeline even without a failure handler")
    func talkFailureWithoutHandlerStops() async throws {
        let capture = RctlTalkCapture { _ in true }
        let generation = try capture.armForTesting()
        #expect(capture.isArmedForTesting)
        capture.failForTesting(.routeChanged, generation: generation)
        await capture.drain()
        #expect(!capture.isRunning)
        #expect(!capture.isArmedForTesting, "the engine, tap and encoder are released")
    }
}

final class PacketBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Data] = []
    func append(_ packet: Data) { lock.lock(); storage.append(packet); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return storage.count }
    var packets: [Data] { lock.lock(); defer { lock.unlock() }; return storage }
}
