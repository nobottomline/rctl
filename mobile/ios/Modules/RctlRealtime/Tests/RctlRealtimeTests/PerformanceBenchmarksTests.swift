import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import RctlProtocol
import Testing
import VideoToolbox
@testable import RctlRealtime

@Suite("RctlRealtime performance benchmarks", .serialized)
struct RctlRealtimePerformanceBenchmarksTests {
    private static var isFullBench: Bool {
        ProcessInfo.processInfo.environment["RCTL_BENCH"] == "1"
    }

    @Test("Benchmark realtime control buffer, discovery, address, and geometry hot paths")
    func runBenchmarks() throws {
        let samples = Self.isFullBench ? 25 : 3
        let scale = Self.isFullBench ? 1 : 200

        // 512 scheduled keyboard events (256 chars * 2 events spaced 20ms apart)
        var keyboardBatch: [ScheduledControlMessage] = []
        keyboardBatch.reserveCapacity(512)
        for i in 0..<512 {
            let msg: ControlMessage = (i % 2 == 0)
                ? .key(page: 7, usage: 0xe1, down: true)
                : .keyTap(page: 7, usage: 4 + (i % 26))
            keyboardBatch.append(ScheduledControlMessage(msg, after: Double(i) * 0.02))
        }

        // Typical + max-size Bonjour TXT records
        let typicalTXT = Data(["txtvers=1", "pv=1.6"].flatMap { [UInt8($0.utf8.count)] + $0.utf8 })
        let fullTXT = Data(["txtvers=1", "pv=1.6", "model=iPad13,1", "x=" + String(repeating: "a", count: 200)]
            .flatMap { [UInt8($0.utf8.count)] + $0.utf8 })

        // 64-device discovery catalog
        let ids: [LocalServiceIdentity] = try (0..<64).map {
            try LocalServiceIdentity(name: "iPad-\($0)", type: "_rctl._tcp", domain: "local.")
        }
        let sources = Dictionary(uniqueKeysWithValues: ids.map { ($0, [UInt32(1), UInt32(2)]) })
        var catalog = LocalDiscoveryCatalog()
        catalog.update(sources, changed: Set(ids), now: 100)

        let geom0 = RctlRemoteVideoGeometry(sourceSize: CGSize(width: 1668, height: 2224), rotation: 0, viewportSize: CGSize(width: 393, height: 852))
        let geom90 = RctlRemoteVideoGeometry(sourceSize: CGSize(width: 1668, height: 2224), rotation: 90, viewportSize: CGSize(width: 852, height: 393))
        let geom270 = RctlRemoteVideoGeometry(sourceSize: CGSize(width: 1668, height: 2224), rotation: 270, viewportSize: CGSize(width: 852, height: 393))

        var sink: UInt64 = 0

        let r1 = measure(name: "ControlBuffer touch x256", iterations: max(2, 200 / scale), samples: samples) {
            let buf = RealtimeControlBuffer()
            buf.reset(open: true)
            for i in 0..<256 {
                let x = Double(i) / 256.0
                _ = buf.append(.touch(phase: 1, finger: 0, x: x, y: 0.5), delay: 0, keyboard: false, now: 10)
            }
            let due = buf.takeDue(now: 10)
            sink &+= UInt64(due.count)
        }

        let r2 = measure(name: "ControlBuffer kbd 512 batch+drain", iterations: max(2, 50 / scale), samples: samples) {
            let buf = RealtimeControlBuffer()
            buf.reset(open: true)
            _ = buf.append(keyboardBatch, keyboard: true, now: 100)
            var drained = 0
            for tick in 0..<512 {
                let due = buf.takeDue(now: 100 + Double(tick) * 0.02)
                drained &+= due.count
            }
            sink &+= UInt64(drained)
        }

        let r3 = measure(name: "ControlBuffer interleaved x256", iterations: max(2, 50 / scale), samples: samples) {
            let buf = RealtimeControlBuffer()
            buf.reset(open: true)
            _ = buf.append(keyboardBatch, keyboard: true, now: 100)
            // Interleave 256 immediate touches (deadline=100) ahead of future keyboard events
            for i in 0..<256 {
                _ = buf.append(.touch(phase: 1, finger: 0, x: Double(i) / 256.0, y: 0.5), delay: 0, keyboard: false, now: 100 + Double(i) * 0.01)
                let due = buf.takeDue(now: 100 + Double(i) * 0.01)
                sink &+= UInt64(due.count)
            }
        }

        let r4 = measure(name: "PressedControlState 256 moves", iterations: max(5, 2_000 / scale), samples: samples) {
            var state = PressedControlState()
            state.sent(.touch(phase: 0, finger: 0, x: 0.1, y: 0.2))
            state.sent(.touch(phase: 0, finger: 1, x: 0.8, y: 0.9))
            for i in 0..<256 {
                state.sent(.touch(phase: 1, finger: i & 1, x: Double(i) / 256.0, y: 0.5))
            }
            let releases = state.releases()
            sink &+= UInt64(releases.count)
        }

        let r5 = measure(name: "LocalDiscoveryRecord (typical)", iterations: max(10, 5_000 / scale), samples: samples) {
            let rec = try! LocalDiscoveryRecord(data: typicalTXT)
            sink &+= UInt64(rec.major &+ rec.minor)
        }

        let r6 = measure(name: "LocalDiscoveryRecord (full)", iterations: max(10, 2_000 / scale), samples: samples) {
            let rec = try! LocalDiscoveryRecord(data: fullTXT)
            sink &+= UInt64(rec.major &+ rec.minor)
        }

        let r7 = measure(name: "LocalDeviceAddress (IPv4)", iterations: max(10, 2_000 / scale), samples: samples) {
            let a = try! LocalDeviceAddress("192.168.1.42:8080")
            let b = try! LocalDeviceAddress("http://10.0.0.4:9000/")
            sink &+= UInt64(a.port &+ b.port)
        }

        let r8 = measure(name: "LocalDeviceAddress (IPv6 ULA)", iterations: max(10, 2_000 / scale), samples: samples) {
            let a = try! LocalDeviceAddress("[FD01:0:0::5]:8081")
            sink &+= UInt64(a.port)
        }

        let r9 = measure(name: "DiscoveryCatalog 64-dev tick", iterations: max(5, 500 / scale), samples: samples) {
            var c = catalog
            c.expire(now: 110)
            let devs = c.devices
            let rdy = c.ready(now: 110)
            sink &+= UInt64(devs.count &+ rdy.count)
        }

        let r10 = measure(name: "VideoGeometry touch map (x3)", iterations: max(10, 20_000 / scale), samples: samples) {
            let p1 = geom0.normalizedRemotePoint(for: CGPoint(x: 200, y: 400), clamped: true)!
            let p2 = geom90.normalizedRemotePoint(for: CGPoint(x: 400, y: 200), clamped: true)!
            let p3 = geom270.normalizedRemotePoint(for: CGPoint(x: 400, y: 200), clamped: false)!
            sink &+= UInt64((p1.x + p2.y + p3.x) * 1000)
        }

        blackHole(sink)
        #expect(sink > 0)
        #expect(BenchSink.shared.read() != 0)

        if Self.isFullBench {
            print("\n=== RctlRealtime Benchmarks ===")
            for r in [r1, r2, r3, r4, r5, r6, r7, r8, r9, r10] {
                print(r.formatted)
            }
        }
    }

    @Test("Benchmark audio receive, jitter, decode, and talk capture hot paths")
    func runAudioBenchmarks() async throws {
        let samples = Self.isFullBench ? 15 : 3
        let scale = Self.isFullBench ? 1 : 20

        // Pre-encode 50 real 20 ms mono Opus packets (1 s of 440 Hz tone at 48 kHz)
        let prepEncoder = try RctlOpusEncoder()
        var opusPackets: [Data] = []
        var framedPackets: [Data] = []
        opusPackets.reserveCapacity(50)
        framedPackets.reserveCapacity(50)
        for index in 0..<50 {
            let offset = index * RctlOpus.framesPerPacket
            let frame = (0..<RctlOpus.framesPerPacket).map { i in
                Float(0.5 * sin(2 * Double.pi * 440 * Double(i + offset) / RctlOpus.sampleRate))
            }
            if let encoded = try frame.withUnsafeBufferPointer({ try prepEncoder.encode($0) }) {
                opusPackets.append(encoded)
                var framed = Data(capacity: encoded.count + 1)
                framed.append(1) // mono channel prefix
                framed.append(encoded)
                framedPackets.append(framed)
            }
        }
        #expect(opusPackets.count >= 45)

        let stereoFormat = try #require(RctlOpus.pcmFormat(channels: 2))
        let decoder = try RctlOpusDecoder(channels: 1)
        var sink: UInt64 = 0

        let rDecode = measure(name: "Audio Opus decode (1ch 20ms)", iterations: max(1, 200 / scale), samples: samples) {
            let packet = opusPackets[Int(sink % UInt64(opusPackets.count))]
            if let pcm = try? decoder.decode(packet) {
                sink &+= UInt64(pcm.frameLength)
            }
        }

        let reusableStereo = try #require(AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(RctlOpus.framesPerPacket * 2)))
        let rDecodePeak = measure(name: "Audio decode+stereo+gain+peak", iterations: max(1, 200 / scale), samples: samples) {
            let packet = opusPackets[Int(sink % UInt64(opusPackets.count))]
            let decoded: AVAudioPCMBuffer? = packet.withUnsafeBytes { raw in
                try? decoder.decodeIntoScratch(raw)
            }
            guard let decoded,
                  let peak = RctlAudioPlayback.fillStereoAndPeak(from: decoded, into: reusableStereo, gain: 0.85) else { return }
            sink &+= UInt64((peak * 1000).bitPattern)
        }

        let rJitter = measure(name: "Audio jitter timeline (500f)", iterations: max(2, 200 / scale), samples: samples) {
            var timeline = RctlAudioJitterTimeline()
            var now: Int64 = 0
            for _ in 0..<500 {
                switch timeline.place(frames: RctlOpus.framesPerPacket, now: now) {
                case let .schedule(at: start, primed: _): sink &+= UInt64(bitPattern: start)
                case .drop: sink &+= 1
                }
                now += Int64(RctlOpus.framesPerPacket)
            }
        }

        let playback = RctlAudioPlayback()
        playback.enableForTesting(.playback)
        let rReceiveSync = measure(name: "Audio playback receive+sync x50", iterations: max(1, 50 / scale), samples: samples) {
            for pkt in framedPackets {
                playback.receive(pkt, from: .playback)
            }
            playback.queue.sync {}
            sink &+= UInt64(playback.droppedPackets(of: .playback) &+ 1)
        }
        let rReceive = await measureAsync(name: "Audio playback receive x50", iterations: max(1, 10 / scale), samples: samples) {
            for pkt in framedPackets {
                playback.receive(pkt, from: .playback)
            }
            await playback.drain()
            sink &+= UInt64(playback.droppedPackets(of: .playback) &+ 1)
        }
        playback.stopAll()

        // Talk chunker: 100 blocks of 480 samples (50 frames)
        let talkBlock480 = (0..<480).map { i in
            Float(0.4 * sin(2 * Double.pi * 440 * Double(i) / RctlOpus.sampleRate))
        }
        let rChunker = measure(name: "Talk chunker (100x480->50f)", iterations: max(2, 200 / scale), samples: samples) {
            var chunker = RctlAudioFrameChunker()
            for _ in 0..<100 {
                let emitted = chunker.append(talkBlock480)
                sink &+= UInt64(emitted.count)
            }
        }

        // Talk capture full ingest -> queue -> chunk -> Opus encode at 48 kHz and 44.1 kHz
        let fmt48Stereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buf48 = AVAudioPCMBuffer(pcmFormat: fmt48Stereo, frameCapacity: 480)!
        buf48.frameLength = 480
        if let ch = buf48.floatChannelData {
            for i in 0..<480 {
                let s = Float(0.4 * sin(2 * Double.pi * 440 * Double(i) / 48_000))
                ch[0][i] = s
                ch[1][i] = s
            }
        }

        let fmt44Stereo = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let buf44 = AVAudioPCMBuffer(pcmFormat: fmt44Stereo, frameCapacity: 441)!
        buf44.frameLength = 441
        if let ch = buf44.floatChannelData {
            for i in 0..<441 {
                let s = Float(0.4 * sin(2 * Double.pi * 440 * Double(i) / 44_100))
                ch[0][i] = s
                ch[1][i] = s
            }
        }

        let sentCounter = BenchCounter()
        let capture48 = RctlTalkCapture { data in
            sentCounter.add(data.count)
            return true
        }
        let gen48 = try capture48.armForTesting()
        let rTalk48 = await measureAsync(name: "Talk ingest->encode 48k (50f)", iterations: max(1, 5 / scale), samples: samples) {
            for _ in 0..<100 {
                capture48.ingestForTesting(buf48, generation: gen48)
                await capture48.drain()
            }
            sink &+= UInt64(sentCounter.value)
        }
        capture48.stop()
        await capture48.drain()

        let capture44 = RctlTalkCapture { data in
            sentCounter.add(data.count)
            return true
        }
        let gen44 = try capture44.armForTesting()
        let rTalk44 = await measureAsync(name: "Talk ingest->encode 44.1k (50f)", iterations: max(1, 5 / scale), samples: samples) {
            for _ in 0..<100 {
                capture44.ingestForTesting(buf44, generation: gen44)
                await capture44.drain()
            }
            sink &+= UInt64(sentCounter.value)
        }
        capture44.stop()
        await capture44.drain()

        blackHole(sink)
        #expect(sink > 0)

        if Self.isFullBench {
            print("\n=== RctlRealtime Audio Benchmarks ===")
            for r in [rDecode, rDecodePeak, rJitter, rReceiveSync, rReceive, rChunker, rTalk48, rTalk44] {
                print(r.formatted)
            }
        }
    }

    @Test("Benchmark LocalDeviceHTTP download, upload, and query encoding")
    func runLocalDeviceHTTPBenchmarks() async throws {
        let samples = Self.isFullBench ? 11 : 3
        let chunkSize = 8_192
        let chunkCount = Self.isFullBench ? 2_048 : 128 // 16 MiB full, 1 MiB smoke
        let totalDownloadBytes = chunkSize * chunkCount
        let chunkPayload = Data(repeating: 0x5A, count: chunkSize)
        let producerQueue = DispatchQueue(label: "bench.http.producer")

        let address = try LocalDeviceAddress("10.0.99.10:8080")
        StubURLProtocol.register(host: address.host) { proto, request in
            if request.url?.path == "/v1/pull" {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": "\(totalDownloadBytes)"]
                )!
                proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                producerQueue.async {
                    for i in 0..<chunkCount {
                        if proto.isStopped { return }
                        proto.client?.urlProtocol(proto, didLoad: chunkPayload)
                        if (i & 3) == 3 { sched_yield() }
                    }
                    if !proto.isStopped {
                        proto.client?.urlProtocolDidFinishLoading(proto)
                    }
                }
            } else {
                // Drain upload body stream
                var received = 0
                if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buf = [UInt8](repeating: 0, count: 32_768)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: buf.count)
                        if n > 0 { received += n } else { break }
                    }
                } else if let body = request.httpBody {
                    received = body.count
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                proto.client?.urlProtocol(proto, didLoad: Data("{\"ok\":true,\"bytes\":\(received)}".utf8))
                proto.client?.urlProtocolDidFinishLoading(proto)
            }
        }
        defer { StubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let client = LocalDeviceHTTP(address: address, configuration: config)
        defer { client.invalidate() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-http-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dlURL = tempDir.appendingPathComponent("download.bin")
        let upURL = tempDir.appendingPathComponent("upload.bin")
        let uploadBytes = Self.isFullBench ? 4 * 1024 * 1024 : 256 * 1024
        try Data(repeating: 0x3C, count: uploadBytes).write(to: upURL)

        let progressCounter = BenchCounter()
        var lastProgressCallbacks = 0
        var sink: UInt64 = 0

        let rDownload = await measureAsync(name: "HTTP download (8KiB chunks)", iterations: 1, samples: samples) {
            try? FileManager.default.removeItem(at: dlURL)
            let before = progressCounter.value
            let n = try! await client.download(
                LocalDeviceRequest(.get, "/v1/pull", query: [("path", "/var/mobile/test.bin")], responseLimit: totalDownloadBytes + 4096),
                to: dlURL
            ) { _, _ in
                progressCounter.add(1)
            }
            lastProgressCallbacks = progressCounter.value - before
            sink &+= UInt64(n)
        }

        let rUpload = await measureAsync(name: "HTTP upload stream", iterations: 1, samples: samples) {
            let reply = try! await client.upload(
                LocalDeviceRequest(.post, "/v1/push", query: [("path", "/var/mobile/upload.bin")]),
                fromFile: upURL
            )
            sink &+= UInt64(reply.count)
        }

        let queryReq = LocalDeviceRequest(.get, "/v1/media/list", query: [
            ("filter", "all"),
            ("query", "vacation 2026 & friends/café"),
            ("cursor", "120"),
            ("limit", "60"),
        ])
        let rQuery = measure(name: "HTTP url + query encode", iterations: Self.isFullBench ? 2_000 : 100, samples: samples) {
            let u = try! client.url(for: queryReq)
            sink &+= UInt64(u.absoluteString.utf8.count)
        }

        // Direct per-chunk TaskOperation streaming benchmark (2048 x 8 KiB chunks = 16 MiB)
        // Isolates LocalDeviceHTTP's per-chunk write, lock, and progress-callback cost
        // without URLProtocol's internal chunk coalescing.
        let directURL = tempDir.appendingPathComponent("direct-chunked.bin")
        let directReqURL = try client.url(for: LocalDeviceRequest(.get, "/v1/pull"))
        let directResp = HTTPURLResponse(
            url: directReqURL, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(totalDownloadBytes)"]
        )!
        let directProgressCount = BenchCounter()
        var lastDirectProgress = 0
        let rDirectChunks = await measureAsync(name: "HTTP TaskOp 2048x8KiB chunks", iterations: 1, samples: samples) {
            try? FileManager.default.removeItem(at: directURL)
            let before = directProgressCount.value
            let op = TaskOperation(
                sink: .file(directURL, limit: Int64(totalDownloadBytes + 4096), progress: { _, _ in
                    directProgressCount.add(1)
                }),
                expectedURL: directReqURL,
                isUpload: false,
                uploadProgress: nil
            )
            let result = try! await withCheckedThrowingContinuation { (cont: CheckedContinuation<TaskResult, Error>) in
                _ = op.install(cont)
                _ = op.response(directResp)
                for _ in 0..<chunkCount {
                    op.receive(chunkPayload)
                }
                op.complete(nil)
            }
            lastDirectProgress = directProgressCount.value - before
            sink &+= UInt64(result.bytes)
        }

        blackHole(sink)
        #expect(sink > 0)

        if Self.isFullBench {
            let dlMiBs = (Double(totalDownloadBytes) / (1024 * 1024)) / (rDownload.medianNs / 1e9)
            let directMiBs = (Double(totalDownloadBytes) / (1024 * 1024)) / (rDirectChunks.medianNs / 1e9)
            let upMiBs = (Double(uploadBytes) / (1024 * 1024)) / (rUpload.medianNs / 1e9)
            print("\n=== RctlRealtime LocalDeviceHTTP Benchmarks ===")
            print(rDownload.formatted + String(format: "   [%.1f MiB/s, %.1f ns/chunk, %d progress callbacks]", dlMiBs, rDownload.medianNs / Double(chunkCount), lastProgressCallbacks))
            print(rDirectChunks.formatted + String(format: "   [%.1f MiB/s, %.1f ns/chunk, %d progress callbacks]", directMiBs, rDirectChunks.medianNs / Double(chunkCount), lastDirectProgress))
            print(rUpload.formatted + String(format: "   [%.1f MiB/s]", upMiBs))
            print(rQuery.formatted)
        }
    }

    @Test("Benchmark MPEG-TS demux and remux throughput")
    func runMpegTsBenchmarks() async throws {
        let samples = Self.isFullBench ? 11 : 3
        let gopRepeats = Self.isFullBench ? 120 : 4 // 120 * 10 = 1200 frames (~3-4 MiB) full, 40 frames smoke
        let gopFrames = try Self.makeBenchH264GOP(width: 256, height: 256, frameCount: 10, fps: 30)
        var allFrames: [(annexB: Data, isKeyframe: Bool, ptsUs: UInt64)] = []
        allFrames.reserveCapacity(gopFrames.count * gopRepeats)
        for rep in 0..<gopRepeats {
            let baseUs = UInt64(rep) * UInt64(gopFrames.count) * 33_333
            for (idx, frame) in gopFrames.enumerated() {
                allFrames.append((frame.annexB, frame.isKeyframe, baseUs + UInt64(idx) * 33_333))
            }
        }
        let tsData = Self.muxBenchTS(allFrames)
        let tsBytes = tsData.count

        // Slice into non-188-aligned 65,536-byte chunks to exercise remainder stitching too
        let chunkSize = 65_536
        var chunks: [Data] = []
        var offset = 0
        while offset < tsBytes {
            let end = min(offset + chunkSize, tsBytes)
            chunks.append(tsData.subdata(in: offset..<end))
            offset = end
        }

        var sink: UInt64 = 0
        let rDemux = measure(name: "MpegTsDemuxer (64KiB chunks)", iterations: 1, samples: samples) {
            let demuxer = MpegTsDemuxer()
            var count: UInt64 = 0
            for chunk in chunks {
                try! demuxer.push(chunk) { au in
                    count &+= UInt64(au.nalUnits.count)
                }
            }
            try! demuxer.finish { au in
                count &+= UInt64(au.nalUnits.count)
            }
            sink &+= count
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-ts-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let inputURL = tempDir.appendingPathComponent("bench.ts")
        let outputURL = tempDir.appendingPathComponent("bench.mp4")
        try tsData.write(to: inputURL)

        let rRemux = await measureAsync(name: "MpegTsToMp4Remuxer end-to-end", iterations: 1, samples: samples) {
            try? FileManager.default.removeItem(at: outputURL)
            let result = try! await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL)
            sink &+= UInt64(result.frameCount)
        }

        blackHole(sink)
        #expect(sink > 0)

        if Self.isFullBench {
            let demuxMiBs = (Double(tsBytes) / (1024 * 1024)) / (rDemux.medianNs / 1e9)
            let remuxMiBs = (Double(tsBytes) / (1024 * 1024)) / (rRemux.medianNs / 1e9)
            print("\n=== RctlRealtime MPEG-TS Benchmarks (\(tsBytes) bytes, \(allFrames.count) frames) ===")
            print(rDemux.formatted + String(format: "   [%.1f MiB/s]", demuxMiBs))
            print(rRemux.formatted + String(format: "   [%.1f MiB/s]", remuxMiBs))
        }
    }

    // MARK: - Synthetic H.264 / MPEG-TS fixture helpers

    private static func makeBenchH264GOP(
        width: Int,
        height: Int,
        frameCount: Int,
        fps: Int
    ) throws -> [(annexB: Data, isKeyframe: Bool, ptsUs: UInt64)] {
        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var frames: [(annexB: Data, isKeyframe: Bool, ptsUs: UInt64)] = []
        }
        let collector = Collector()
        let callback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
            guard let refcon, status == noErr, let sampleBuffer else { return }
            let collector = Unmanaged<Collector>.fromOpaque(refcon).takeUnretainedValue()
            let isKeyframe: Bool = {
                guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
                      CFArrayGetCount(attachments) > 0 else { return true }
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
                let notSync = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
                return notSync == nil || unsafeBitCast(notSync, to: CFBoolean.self) == kCFBooleanFalse
            }()
            var annexB = Data()
            let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
            if isKeyframe, let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var paramCount = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        desc, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr, size > 0 {
                        annexB.append(contentsOf: startCode)
                        annexB.append(ptr, count: size)
                    }
                }
            }
            if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var totalLength = 0
                var dataPointer: UnsafeMutablePointer<CChar>?
                if CMBlockBufferGetDataPointer(
                    dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                    totalLengthOut: &totalLength, dataPointerOut: &dataPointer
                ) == noErr, let dataPointer {
                    var off = 0
                    while off + 4 <= totalLength {
                        var beLen: UInt32 = 0
                        memcpy(&beLen, dataPointer + off, 4)
                        let nalLen = Int(UInt32(bigEndian: beLen))
                        off += 4
                        guard nalLen > 0, off + nalLen <= totalLength else { break }
                        annexB.append(contentsOf: startCode)
                        dataPointer.withMemoryRebound(to: UInt8.self, capacity: totalLength) { u8 in
                            annexB.append(u8 + off, count: nalLen)
                        }
                        off += nalLen
                    }
                }
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let ptsUs = UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000.0))
            collector.lock.lock()
            collector.frames.append((annexB, isKeyframe, ptsUs))
            collector.lock.unlock()
        }

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: callback,
            refcon: Unmanaged.passUnretained(collector).toOpaque(), compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw NSError(domain: "BenchH264", code: Int(status))
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(session)

        for idx in 0..<frameCount {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            guard let pb else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                let rowBytes = CVPixelBufferGetBytesPerRow(pb)
                // Draw varied pattern so encoded H.264 frames have realistic multi-KB size
                for y in 0..<height {
                    for x in 0..<width {
                        let p = base + y * rowBytes + x * 4
                        p[0] = UInt8((x &* 7 &+ idx &* 19) & 0xFF)
                        p[1] = UInt8((y &* 11 &+ idx &* 13) & 0xFF)
                        p[2] = UInt8(((x ^ y) &* 5 &+ idx &* 29) & 0xFF)
                        p[3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let pts = CMTime(value: CMTimeValue(idx), timescale: CMTimeScale(fps))
            let dur = CMTime(value: 1, timescale: CMTimeScale(fps))
            let props: CFDictionary? = idx == 0 ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary) : nil
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: pb, presentationTimeStamp: pts,
                duration: dur, frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil
            )
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        collector.lock.lock()
        defer { collector.lock.unlock() }
        return collector.frames
    }

    private static func muxBenchTS(_ frames: [(annexB: Data, isKeyframe: Bool, ptsUs: UInt64)]) -> Data {
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in bytes {
                crc ^= UInt32(b) << 24
                for _ in 0..<8 { crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : (crc << 1) }
            }
            return crc
        }
        func makePAT(cc: UInt8) -> Data {
            var sec: [UInt8] = [0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xE1, 0x00]
            let c = crc32(sec)
            sec += [UInt8((c >> 24) & 0xFF), UInt8((c >> 16) & 0xFF), UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]
            var pkt = [UInt8](repeating: 0xFF, count: 188)
            pkt[0] = 0x47; pkt[1] = 0x40; pkt[2] = 0x00; pkt[3] = 0x10 | (cc & 0x0F); pkt[4] = 0x00
            for (i, b) in sec.enumerated() { pkt[5 + i] = b }
            return Data(pkt)
        }
        func makePMT(cc: UInt8) -> Data {
            var sec: [UInt8] = [0x02, 0xB0, 0x12, 0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x01, 0xF0, 0x00, 0x1B, 0xE1, 0x01, 0xF0, 0x00]
            let c = crc32(sec)
            sec += [UInt8((c >> 24) & 0xFF), UInt8((c >> 16) & 0xFF), UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF)]
            var pkt = [UInt8](repeating: 0xFF, count: 188)
            pkt[0] = 0x47; pkt[1] = 0x41; pkt[2] = 0x00; pkt[3] = 0x10 | (cc & 0x0F); pkt[4] = 0x00
            for (i, b) in sec.enumerated() { pkt[5 + i] = b }
            return Data(pkt)
        }
        func encodePTS(_ p: UInt64) -> [UInt8] {
            let v = p & ((1 << 33) - 1)
            return [
                UInt8(0x20 | (((v >> 30) & 7) << 1) | 1),
                UInt8((v >> 22) & 0xFF),
                UInt8((((v >> 15) & 0x7F) << 1) | 1),
                UInt8((v >> 7) & 0xFF),
                UInt8(((v & 0x7F) << 1) | 1),
            ]
        }

        var out = Data()
        var patCC: UInt8 = 0, pmtCC: UInt8 = 0, vidCC: UInt8 = 0
        out.append(makePAT(cc: patCC)); patCC &+= 1
        out.append(makePMT(cc: pmtCC)); pmtCC &+= 1
        for frame in frames {
            if frame.isKeyframe {
                out.append(makePAT(cc: patCC)); patCC &+= 1
                out.append(makePMT(cc: pmtCC)); pmtCC &+= 1
            }
            let pts90k = (frame.ptsUs * 90) / 1000
            var pes = Data([0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05])
            pes.append(contentsOf: encodePTS(pts90k))
            pes.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x09, 0xF0])
            pes.append(frame.annexB)
            var off = 0
            var first = true
            while off < pes.count {
                let rem = pes.count - off
                var pkt = [UInt8](repeating: 0xFF, count: 188)
                pkt[0] = 0x47
                pkt[1] = (first ? 0x40 : 0x00) | 0x01
                pkt[2] = 0x01
                if rem >= 184 {
                    pkt[3] = 0x10 | (vidCC & 0x0F); vidCC &+= 1
                    pes.copyBytes(to: &pkt[4], from: off..<(off + 184))
                    off += 184
                } else {
                    let afTotal = 184 - rem
                    pkt[3] = 0x30 | (vidCC & 0x0F); vidCC &+= 1
                    pkt[4] = UInt8(afTotal - 1)
                    if afTotal > 1 { pkt[5] = 0x00 }
                    pes.copyBytes(to: &pkt[4 + afTotal], from: off..<(off + rem))
                    off += rem
                }
                first = false
                out.append(contentsOf: pkt)
            }
        }
        return out
    }
}

private final class BenchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    func add(_ delta: Int) { lock.lock(); storage += delta; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return storage }
}

@inline(never)
private func measureAsync(name: String, iterations: Int, samples: Int, body: () async -> Void) async -> BenchResult {
    await body()
    var nsPerOp: [Double] = []
    nsPerOp.reserveCapacity(samples)
    let clock = ContinuousClock()
    for _ in 0..<samples {
        let elapsed = await clock.measure {
            for _ in 0..<iterations {
                await body()
            }
        }
        let comps = elapsed.components
        let totalNs = Double(comps.seconds) * 1e9 + Double(comps.attoseconds) * 1e-9
        nsPerOp.append(totalNs / Double(iterations))
        blackHole(totalNs)
    }
    nsPerOp.sort()
    let median = nsPerOp[nsPerOp.count / 2]
    let p99 = nsPerOp[min(nsPerOp.count - 1, Int(Double(nsPerOp.count) * 0.99))]
    return BenchResult(name: name, medianNs: median, p99Ns: p99, opsPerSec: median > 0 ? 1e9 / median : 0)
}

private struct BenchResult {
    let name: String
    let medianNs: Double
    let p99Ns: Double
    let opsPerSec: Double

    var formatted: String {
        String(
            format: "%-34s  median: %10.1f ns/op   p99: %10.1f ns/op   throughput: %11.0f ops/s",
            (name as NSString).utf8String!,
            medianNs,
            p99Ns,
            opsPerSec
        )
    }
}

private final class BenchSink: @unchecked Sendable {
    static let shared = BenchSink()
    private let lock = NSLock()
    private var state: UInt64 = 0x9E37_79B9_7F4A_7C15

    @inline(never)
    func mix(_ value: UInt64) {
        lock.lock()
        state = (state ^ value) &* 0x517C_C1B7_2722_0A95
        lock.unlock()
    }

    @inline(never)
    func read() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return state
    }
}

@inline(never)
private func blackHole<T>(_ value: T) {
    withUnsafeBytes(of: value) { bytes in
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        BenchSink.shared.mix(hash)
    }
}

@inline(never)
private func measure(name: String, iterations: Int, samples: Int, body: () -> Void) -> BenchResult {
    for _ in 0..<max(1, iterations / 10) { body() }
    var nsPerOp: [Double] = []
    nsPerOp.reserveCapacity(samples)
    let clock = ContinuousClock()
    for _ in 0..<samples {
        let elapsed = clock.measure {
            for _ in 0..<iterations {
                body()
            }
        }
        let comps = elapsed.components
        let totalNs = Double(comps.seconds) * 1e9 + Double(comps.attoseconds) * 1e-9
        nsPerOp.append(totalNs / Double(iterations))
        blackHole(totalNs)
    }
    nsPerOp.sort()
    let median = nsPerOp[nsPerOp.count / 2]
    let p99 = nsPerOp[min(nsPerOp.count - 1, Int(Double(nsPerOp.count) * 0.99))]
    return BenchResult(name: name, medianNs: median, p99Ns: p99, opsPerSec: median > 0 ? 1e9 / median : 0)
}
