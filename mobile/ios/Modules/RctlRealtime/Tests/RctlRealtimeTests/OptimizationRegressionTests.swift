import AVFoundation
import Darwin
import Foundation
import RctlProtocol
import Testing
@testable import RctlRealtime

@Suite("RctlRealtime optimization and lifecycle regressions")
struct RctlRealtimeOptimizationRegressionTests {
    @Test("ControlBuffer ring deque handles wrap-around, out-of-order deadlines, equal-deadline FIFO, and keyboard cancel")
    func controlBufferRingDequeCorrectness() throws {
        let buffer = RealtimeControlBuffer()
        buffer.reset(open: true)

        // Wrap-around stress across multiple cycles
        for cycle in 0..<5 {
            let base = Double(cycle * 100)
            for i in 0..<300 {
                let ok = buffer.append(.keyTap(page: 7, usage: 4 + (i % 26)), delay: Double(i) * 0.01, keyboard: true, now: base)
                #expect(ok)
            }
            let firstHalf = buffer.takeDue(now: base + 1.495) // 0..149 -> 150 items
            #expect(firstHalf.count == 150)
            for (idx, entry) in firstHalf.enumerated() {
                #expect(entry.message == .keyTap(page: 7, usage: 4 + (idx % 26)))
            }
            let secondHalf = buffer.takeDue(now: base + 5.0)
            #expect(secondHalf.count == 150)
            #expect(buffer.nextDeadline == nil)
        }

        // Out-of-order insertion + equal-deadline FIFO ordering + prepend before head + middle binary search
        #expect(buffer.append(.keyTap(page: 7, usage: 10), delay: 2.0, keyboard: true, now: 100)) // 102.0
        #expect(buffer.append(.keyTap(page: 7, usage: 20), delay: 5.0, keyboard: true, now: 100)) // 105.0
        #expect(buffer.append(.keyTap(page: 7, usage: 1), delay: 0.5, keyboard: true, now: 100))  // 100.5 (prepend!)
        #expect(buffer.append(.keyTap(page: 7, usage: 11), delay: 2.0, keyboard: true, now: 100)) // 102.0 (equal deadline FIFO!)
        #expect(buffer.append(.keyTap(page: 7, usage: 15), delay: 3.0, keyboard: true, now: 100)) // 103.0 (middle!)
        #expect(buffer.append(.touch(phase: 0, finger: 1, x: 0.5, y: 0.5), delay: 1.0, keyboard: false, now: 100)) // 101.0 (touch!)
        #expect(buffer.append(.keyTap(page: 7, usage: 16), delay: 3.0, keyboard: true, now: 100)) // 103.0 (equal deadline FIFO!)

        // Cancel keyboard preserves only the touch at 101.0
        buffer.cancelKeyboard()
        #expect(buffer.nextDeadline == 101.0)
        let remaining = buffer.takeDue(now: 200)
        #expect(remaining.count == 1)
        #expect(remaining[0].message == .touch(phase: 0, finger: 1, x: 0.5, y: 0.5))

        // Verify exact FIFO ordering across all 7 out-of-order inserts without cancel
        let order: [(Int, TimeInterval)] = [(10, 2.0), (20, 5.0), (1, 0.5), (11, 2.0), (15, 3.0), (2, 0.5), (16, 3.0), (5, 1.0), (19, 4.0)]
        for (usage, delay) in order {
            #expect(buffer.append(.keyTap(page: 7, usage: usage), delay: delay, keyboard: true, now: 100))
        }
        let drained = buffer.takeDue(now: 200)
        let usages: [Int] = drained.compactMap {
            if case let .keyTap(_, u) = $0.message { return u }
            return nil
        }
        #expect(usages == [1, 2, 5, 10, 11, 15, 16, 19, 20])
    }

    @Test("ControlBuffer is thread-safe under concurrent producers and consumers")
    func controlBufferConcurrentSafety() async {
        let buffer = RealtimeControlBuffer()
        buffer.reset(open: true)
        await withTaskGroup(of: Void.self) { group in
            for producer in 0..<4 {
                group.addTask {
                    for i in 0..<150 {
                        _ = buffer.append(
                            .touch(phase: 1, finger: producer, x: Double(i) / 150.0, y: 0.5),
                            delay: Double(i % 5) * 0.001,
                            keyboard: producer == 3,
                            now: 10
                        )
                        if i == 75 && producer == 3 {
                            buffer.cancelKeyboard()
                        }
                    }
                }
            }
            group.addTask {
                for _ in 0..<100 {
                    let due = buffer.takeDue(now: 11)
                    for entry in due {
                        _ = buffer.isCurrent(entry)
                    }
                }
            }
        }
        buffer.reset(open: false)
        #expect(buffer.nextDeadline == nil)
    }

    @Test("PressedControlState inline fingers 0...10 and overflow fingers release in ascending order")
    func pressedControlStateOrdering() {
        var state = PressedControlState()
        state.sent(.touch(phase: 0, finger: 10, x: 0.9, y: 0.9))
        state.sent(.touch(phase: 0, finger: 0, x: 0.1, y: 0.1))
        state.sent(.touch(phase: 0, finger: 4, x: 0.4, y: 0.4))
        state.sent(.touch(phase: 1, finger: 4, x: 0.45, y: 0.55))
        state.sent(.touch(phase: 2, finger: 0, x: 0.1, y: 0.1)) // already released
        state.sent(.key(page: 12, usage: 0xea, down: true))    // consumer page (not keyboard)
        state.sent(.key(page: HIDKeyboard.page, usage: 0x04, down: true))

        let kbdOnly = state.releases(keyboardOnly: true)
        #expect(kbdOnly == [.key(page: HIDKeyboard.page, usage: 0x04, down: false)])

        let rest = state.releases()
        #expect(rest == [
            .touch(phase: 2, finger: 4, x: 0.45, y: 0.55),
            .touch(phase: 2, finger: 10, x: 0.9, y: 0.9),
            .key(page: 12, usage: 0xea, down: false),
        ])
        #expect(state.releases().isEmpty)
    }

    @Test("LocalDiscoveryRecord handles >16 TXT entries and detects case-insensitive duplicates")
    func discoveryRecordManyEntries() throws {
        func txt(_ entries: [String]) -> Data {
            Data(entries.flatMap { [UInt8($0.utf8.count)] + $0.utf8 })
        }
        var many = ["TXTVERS=1", "PV=1.6"]
        for i in 0..<24 {
            many.append("k\(i)=v")
        }
        let rec = try LocalDiscoveryRecord(data: txt(many))
        #expect(rec.major == 1 && rec.minor == 6)

        // Duplicate across the 16-entry spill boundary must still be rejected
        many.append("K20=dup")
        #expect(throws: LocalDiscoveryError.malformedRecord) {
            try LocalDiscoveryRecord(data: txt(many))
        }
        // Key without '=' for txtvers must fail
        #expect(throws: LocalDiscoveryError.malformedRecord) {
            try LocalDiscoveryRecord(data: txt(["txtvers", "pv=1.1"]))
        }
    }

    @Test("LocalDeviceAddress fast IPv4 and IPv6 ULA boundaries match strict RFC1918/ULA policy")
    func addressBoundaryParity() throws {
        #expect(try LocalDeviceAddress("10.0.0.0").displayAddress == "10.0.0.0:8080")
        #expect(try LocalDeviceAddress("10.255.255.255:1").displayAddress == "10.255.255.255:1")
        #expect(try LocalDeviceAddress("172.16.0.0:65535").displayAddress == "172.16.0.0:65535")
        #expect(try LocalDeviceAddress("172.31.255.255").displayAddress == "172.31.255.255:8080")
        #expect(try LocalDeviceAddress("192.168.0.0").displayAddress == "192.168.0.0:8080")
        #expect(try LocalDeviceAddress("http://192.168.1.5:8081/").displayAddress == "192.168.1.5:8081")
        #expect(try LocalDeviceAddress("http://[fc00::1]:8080/").displayAddress == "[fc00::1]:8080")
        #expect(try LocalDeviceAddress("[fdff::ffff]").displayAddress == "[fdff::ffff]:8080")

        for rejected in [
            "11.0.0.1", "172.15.255.255", "172.32.0.0", "192.167.1.1", "192.169.1.1",
            "HTTP://192.168.1.5:8081/",
            "[fbff::1]", "[fe00::1]", "[fd01::1]:0", "[fd01::1]:65536", "[fd01::1]:",
            "192.168.1.1:00", "192.168.1.1//", "[fd01::1]/foo",
        ] {
            #expect(throws: LocalConnectionError.invalidAddress, "Should reject \(rejected)") {
                try LocalDeviceAddress(rejected)
            }
        }

        // Direct in_addr initializer
        var priv = in_addr()
        #expect(inet_pton(AF_INET, "192.168.10.20", &priv) == 1)
        let direct = try #require(LocalDeviceAddress(ipv4: priv, port: 8080))
        #expect(direct.displayAddress == "192.168.10.20:8080")
        #expect(LocalDeviceAddress(ipv4: priv, port: 0) == nil)

        var pub = in_addr()
        #expect(inet_pton(AF_INET, "8.8.8.8", &pub) == 1)
        #expect(LocalDeviceAddress(ipv4: pub, port: 8080) == nil)
    }

    @MainActor
    @Test("LocalDeviceBrowser cleans up on deinit without explicit stop")
    func browserDeinitDoesNotLeak() async throws {
        weak var weakBrowser: LocalDeviceBrowser?
        do {
            let browser = LocalDeviceBrowser()
            weakBrowser = browser
            browser.start()
            #expect(browser.state == .searching)
        }
        // Allow queued main tasks to observe weak self == nil and finish
        try await Task.sleep(for: .milliseconds(50))
        #expect(weakBrowser == nil)
    }

    @Test("LocalDiscoveryCatalog expire returns change flag accurately and updates in-place cleanly")
    func catalogExpireReturnValue() throws {
        let idA = try LocalServiceIdentity(name: "alpha-ipad", type: "_rctl._tcp", domain: "local.")
        let idB = try LocalServiceIdentity(name: "beta-ipad", type: "_rctl._tcp", domain: "local.")
        let idC = try LocalServiceIdentity(name: "charlie-ipad", type: "_rctl._tcp", domain: "local.")
        var catalog = LocalDiscoveryCatalog()
        catalog.update([idA: [1], idB: [1]], changed: [idA, idB], now: 0)
        let r1 = catalog.expire(now: 100)
        #expect(!r1)
        #expect(catalog.hasReady(now: 100))

        // Mark idA missing at t=10 while keeping idB present.
        catalog.update([idB: [1]], changed: [], now: 10)
        #expect(catalog.devices.map(\.id) == [idA, idB])
        #expect(catalog.devices[0].isPresent == false)
        #expect(catalog.devices[1].isPresent == true)
        let r2 = catalog.expire(now: 39)
        #expect(!r2)

        // Single update at t=40 simultaneously expires idA, marks idB missing, and inserts idC.
        catalog.update([idC: [2]], changed: [idC], now: 40)
        #expect(catalog.devices.map(\.id) == [idB, idC])
        #expect(catalog.devices[0].isPresent == false)
        #expect(catalog.devices[1].isPresent == true)

        let r3 = catalog.expire(now: 70)
        #expect(r3)
        #expect(catalog.devices.map(\.id) == [idC])
        let r4 = catalog.expire(now: 80)
        #expect(!r4)
    }

    @MainActor
    @Test("LocalDeviceResolver rapid cancel and deinit stress is safe")
    func resolverRapidCancelStress() async throws {
        let id = try LocalServiceIdentity(name: "nonexistent-rctl-test", type: "_rctl._tcp", domain: "local.")
        for _ in 0..<10 {
            let resolver = LocalDeviceResolver()
            let task = Task { @MainActor in
                try await resolver.resolve(id, interfaceIndex: 0, timeout: 0.25)
            }
            await Task.yield()
            resolver.cancelAll()
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("Expected cancellation or discovery error")
            } catch {
                // Expected cancellation/timeout/unavailable
            }
        }
        // Drain main queue to confirm no deferred mDNS callback dereferences freed state.
        await withCheckedContinuation { cont in
            DispatchQueue.main.async { cont.resume() }
        }
    }

    @MainActor
    @Test("RealtimeEventDelivery skips stale revisions without main-thread emission")
    func eventDeliveryStaleShortCircuit() async {
        var received: [RctlRealtimeEvent] = []
        let delivery = RealtimeEventDelivery { received.append($0) }
        let rev1 = delivery.advance()
        let rev2 = delivery.advance()
        delivery.emit(.connection(.signaling), revision: rev1)
        delivery.emit(.connection(.connected), revision: rev2)
        await withCheckedContinuation { cont in
            DispatchQueue.main.async { cont.resume() }
        }
        #expect(received == [.connection(.connected)])
    }

    @Test("Audio scratch decode, stereo gain/clamp/peak, and streaming chunker match reference behavior")
    func audioDecodeStereoAndChunkerParity() throws {
        // 1. Streaming UnsafeBufferPointer chunker matches array-returning append across odd sizes and overflow
        var refChunker = RctlAudioFrameChunker(frameLength: 960, capacity: 4)
        var fastChunker = RctlAudioFrameChunker(frameLength: 960, capacity: 4)
        var counter: Float = 0
        for size in [100, 1_000, 960, 5, 2_000, 960 * 8 + 77, 333, 1, 960 * 2] {
            let block = (0..<size).map { _ -> Float in counter += 1; return counter }
            let expected = refChunker.append(block)
            var actual: [[Float]] = []
            block.withUnsafeBufferPointer { ptr in
                fastChunker.append(ptr) { frame in
                    actual.append(Array(frame))
                }
            }
            #expect(actual == expected)
            #expect(fastChunker.pendingSamples == refChunker.pendingSamples)
            #expect(fastChunker.discardedSamples == refChunker.discardedSamples)
        }

        // 2. RctlAudioLevel.peak matches scalar behavior on normal, saturated, NaN, and +/-Inf
        let normal: [Float] = [-0.25, 0.75, -0.5]
        #expect(normal.withUnsafeBufferPointer { RctlAudioLevel.peak($0) } == 0.75)
        let withNaN: [Float] = [0.2, .nan, -0.6, 0.1]
        #expect(withNaN.withUnsafeBufferPointer { RctlAudioLevel.peak($0) } == 0.6)
        let withInf: [Float] = [0.2, .infinity, 0.3]
        #expect(withInf.withUnsafeBufferPointer { RctlAudioLevel.peak($0) } == 0)

        // 3. decodeIntoScratch reuses the same AVAudioPCMBuffer instance and matches public decode
        let encoder = try RctlOpusEncoder()
        let refDecoder = try RctlOpusDecoder(channels: 1)
        let scratchDecoder = try RctlOpusDecoder(channels: 1)
        let stereoFormat = try #require(RctlOpus.pcmFormat(channels: 2))
        let stereoOut = try #require(AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(RctlOpus.framesPerPacket * 2)))
        var firstScratchPtr: ObjectIdentifier?
        for index in 0..<10 {
            let tone = (0..<RctlOpus.framesPerPacket).map { i in
                Float(0.6 * sin(2 * Double.pi * 440 * Double(i + index * RctlOpus.framesPerPacket) / RctlOpus.sampleRate))
            }
            guard let pkt = try tone.withUnsafeBufferPointer({ try encoder.encode($0) }) else { continue }
            let refPCM = try refDecoder.decode(pkt)
            let scratchPCM = try pkt.withUnsafeBytes { try scratchDecoder.decodeIntoScratch($0) }
            #expect((refPCM == nil) == (scratchPCM == nil))
            guard let refPCM, let scratchPCM else { continue }
            let id = ObjectIdentifier(scratchPCM)
            if let existing = firstScratchPtr {
                #expect(id == existing, "decodeIntoScratch must reuse its scratch AVAudioPCMBuffer")
            } else {
                firstScratchPtr = id
            }
            #expect(refPCM.frameLength == scratchPCM.frameLength)
            let peak = try #require(RctlAudioPlayback.fillStereoAndPeak(from: scratchPCM, into: stereoOut, gain: 3.0))
            #expect(peak > 0 && peak <= 1)
            let frames = Int(stereoOut.frameLength)
            let l = stereoOut.floatChannelData![0]
            let r = stereoOut.floatChannelData![1]
            let src = refPCM.floatChannelData![0]
            for i in 0..<frames {
                let expected = min(1, max(-1, src[i] * 3.0))
                #expect(abs(l[i] - expected) < 1e-5)
                #expect(abs(r[i] - expected) < 1e-5)
            }
        }
        #expect(firstScratchPtr != nil)
    }

    @Test("Talk capture pooled ingest is TSan-clean across concurrent tap callbacks and stops")
    func talkCapturePooledIngestStress() async throws {
        let capture = RctlTalkCapture { _ in true }
        let fmt48 = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buf48 = AVAudioPCMBuffer(pcmFormat: fmt48, frameCapacity: 480)!
        buf48.frameLength = 480
        let fmt44 = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buf44 = AVAudioPCMBuffer(pcmFormat: fmt44, frameCapacity: 441)!
        buf44.frameLength = 441

        for cycle in 0..<4 {
            let gen = try capture.armForTesting()
            let buf = cycle % 2 == 0 ? buf48 : buf44
            for _ in 0..<40 {
                capture.ingestForTesting(buf, generation: gen)
            }
            await capture.drain()
            capture.stop()
            await capture.drain()
        }
        #expect(!capture.isRunning)
    }

    @Test("LocalDeviceHTTP buffered file writer preserves exact bytes, 0600 mode, and throttles progress")
    func localDeviceHTTPBufferedWriteAndThrottledProgress() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-http-reg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dest = dir.appendingPathComponent("streamed.bin")
        let addr = try LocalDeviceAddress("10.0.88.1:8080")
        let client = LocalDeviceHTTP(address: addr)
        defer { client.invalidate() }
        let url = try client.url(for: LocalDeviceRequest(.get, "/v1/pull"))

        let chunkCount = 512
        let chunkSize = 8_192
        let totalBytes = Int64(chunkCount * chunkSize)
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(totalBytes)"]
        )!

        final class ProgressLog: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(Int64, Int64?)] = []
            func append(_ pair: (Int64, Int64?)) { lock.lock(); items.append(pair); lock.unlock() }
            var snapshot: [(Int64, Int64?)] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let log = ProgressLog()
        let op = TaskOperation(
            sink: .file(dest, limit: totalBytes + 1024, progress: { r, e in log.append((r, e)) }),
            expectedURL: url,
            isUpload: false,
            uploadProgress: nil
        )
        let result = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<TaskResult, Error>) in
            _ = op.install(cont)
            _ = op.response(response)
            for idx in 0..<chunkCount {
                let byte = UInt8(idx & 0xFF)
                op.receive(Data(repeating: byte, count: chunkSize))
            }
            op.complete(nil)
        }
        #expect(result.bytes == totalBytes)
        let recorded = log.snapshot
        #expect(recorded.first?.0 == 0)
        #expect(recorded.last?.0 == totalBytes)
        #expect(recorded.last?.1 == totalBytes)
        #expect(recorded.count <= 25, "Progress callbacks must be throttled, got \(recorded.count)")

        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)

        let written = try Data(contentsOf: dest)
        #expect(written.count == Int(totalBytes))
        // Spot-check first, middle, and final chunk bytes across buffer flush boundaries.
        for idx in [0, 1, 31, 32, 33, 255, 256, 511] {
            let offset = idx * chunkSize
            let expectedByte = UInt8(idx & 0xFF)
            #expect(written[offset] == expectedByte)
            #expect(written[offset + chunkSize - 1] == expectedByte)
        }
    }

    @Test("MpegTsDemuxer Annex-B 3-byte skip scanner and arbitrary chunk-split boundaries match reference")
    func mpegTsDemuxerEdgeCasesAndChunkBoundaries() throws {
        // 1. Annex-B start-code edge cases: 3-byte, 4-byte, extra leading zero, false 0x00 0x00 0x02, trailing zeros
        let annexB = Data([
            0x00, 0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x00, 0x02, 0xAA, // 4-byte start code after extra 00 + non-start 00 00 02
            0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, // 3-byte start code
            0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x00, 0x00, // trailing 00 00
        ])
        let nals = MpegTsDemuxer.extractAnnexBNALUnits(from: annexB)
        #expect(nals.count == 3)
        #expect(nals[0] == Data([0x67, 0x42, 0x00, 0x00, 0x02, 0xAA]))
        #expect(nals[1] == Data([0x68, 0xCE, 0x3C]))
        #expect(nals[2] == Data([0x65, 0x88, 0x84, 0x00, 0x00]))

        // 2. Arbitrary chunk sizes (including 1, 7, 187, 188, 189, 377) must demux identically
        var ts = Data()
        // PAT (PID 0 -> PMT 0x0100)
        var pat = [UInt8](repeating: 0xFF, count: 188)
        pat[0] = 0x47; pat[1] = 0x40; pat[2] = 0x00; pat[3] = 0x10; pat[4] = 0x00
        let patSec: [UInt8] = [0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xE1, 0x00, 0, 0, 0, 0]
        for (i, b) in patSec.enumerated() { pat[5 + i] = b }
        ts.append(contentsOf: pat)

        // PMT (PID 0x0100 -> H.264 video PID 0x0101)
        var pmt = [UInt8](repeating: 0xFF, count: 188)
        pmt[0] = 0x47; pmt[1] = 0x41; pmt[2] = 0x00; pmt[3] = 0x10; pmt[4] = 0x00
        let pmtSec: [UInt8] = [0x02, 0xB0, 0x12, 0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x01, 0xF0, 0x00, 0x1B, 0xE1, 0x01, 0xF0, 0x00, 0, 0, 0, 0]
        for (i, b) in pmtSec.enumerated() { pmt[5 + i] = b }
        ts.append(contentsOf: pmt)

        // Two video PES packets (keyframe + delta) with AUD + SPS/PPS + VCL
        let payloads: [Data] = [
            Data([0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05, 0x21, 0x00, 0x01, 0x00, 0x01,
                  0x00, 0x00, 0x00, 0x01, 0x09, 0xF0,
                  0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E,
                  0x00, 0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80,
                  0x00, 0x00, 0x00, 0x01, 0x65]) + Data(repeating: 0x55, count: 300),
            Data([0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05, 0x21, 0x00, 0x01, 0x46, 0x51,
                  0x00, 0x00, 0x00, 0x01, 0x09, 0xF0,
                  0x00, 0x00, 0x00, 0x01, 0x41]) + Data(repeating: 0x77, count: 250),
        ]
        var cc: UInt8 = 0
        for pes in payloads {
            var off = 0
            var first = true
            while off < pes.count {
                let rem = pes.count - off
                var pkt = [UInt8](repeating: 0xFF, count: 188)
                pkt[0] = 0x47; pkt[1] = (first ? 0x40 : 0x00) | 0x01; pkt[2] = 0x01
                if rem >= 184 {
                    pkt[3] = 0x10 | (cc & 0x0F); cc &+= 1
                    pes.copyBytes(to: &pkt[4], from: off..<(off + 184))
                    off += 184
                } else {
                    let afTotal = 184 - rem
                    pkt[3] = 0x30 | (cc & 0x0F); cc &+= 1
                    pkt[4] = UInt8(afTotal - 1)
                    if afTotal > 1 { pkt[5] = 0x00 }
                    pes.copyBytes(to: &pkt[4 + afTotal], from: off..<(off + rem))
                    off += rem
                }
                first = false
                ts.append(contentsOf: pkt)
            }
        }

        let refDemuxer = MpegTsDemuxer()
        var refUnits: [H264AccessUnit] = []
        try refDemuxer.push(ts) { refUnits.append($0) }
        try refDemuxer.finish { refUnits.append($0) }
        #expect(refUnits.count == 2)
        #expect(refUnits[0].isKeyframe)
        #expect(!refUnits[1].isKeyframe)

        for splitSize in [1, 7, 13, 187, 188, 189, 377] {
            let demuxer = MpegTsDemuxer()
            var units: [H264AccessUnit] = []
            var pos = 0
            while pos < ts.count {
                let end = min(pos + splitSize, ts.count)
                try demuxer.push(ts.subdata(in: pos..<end)) { units.append($0) }
                pos = end
            }
            try demuxer.finish { units.append($0) }
            #expect(units == refUnits, "Chunk split size \(splitSize) must match whole-buffer demux")
        }
    }
}
