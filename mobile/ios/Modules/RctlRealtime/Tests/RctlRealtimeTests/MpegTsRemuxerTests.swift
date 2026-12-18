import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import RctlRealtime

final class MpegTsRemuxerTests: XCTestCase {
    // MARK: - Synthetic MPEG-TS + H.264 generator

    /// Encodes `frameCount` synthetic solid-color 64x64 H.264 Annex-B frames
    /// using VideoToolbox so tests exercise real SPS/PPS/IDR/delta bitstreams
    /// without checking in any real recordings.
    private static func makeSyntheticH264Frames(
        width: Int = 64,
        height: Int = 64,
        frameCount: Int = 6,
        fps: Int = 10
    ) throws -> [(annexB: Data, isKeyframe: Bool, ptsUs: UInt64)] {
        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var frames: [(annexB: Data, isKeyframe: Bool, ptsUs: UInt64)] = []
            var error: OSStatus = noErr
        }
        let collector = Collector()

        let callback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
            guard let refcon else { return }
            let collector = Unmanaged<Collector>.fromOpaque(refcon).takeUnretainedValue()
            guard status == noErr, let sampleBuffer else {
                collector.lock.lock()
                collector.error = status
                collector.lock.unlock()
                return
            }

            let isKeyframe: Bool = {
                guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
                      CFArrayGetCount(attachments) > 0 else { return true }
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
                let notSync = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
                return notSync == nil || unsafeBitCast(notSync, to: CFBoolean.self) == kCFBooleanFalse
            }()

            var annexB = Data()
            let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

            if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var paramCount = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        formatDesc, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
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
                    var offset = 0
                    while offset + 4 <= totalLength {
                        var beLen: UInt32 = 0
                        memcpy(&beLen, dataPointer + offset, 4)
                        let nalLen = Int(UInt32(bigEndian: beLen))
                        offset += 4
                        guard nalLen > 0, offset + nalLen <= totalLength else { break }
                        annexB.append(contentsOf: startCode)
                        dataPointer.withMemoryRebound(to: UInt8.self, capacity: totalLength) { u8 in
                            annexB.append(u8 + offset, count: nalLen)
                        }
                        offset += nalLen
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
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: callback,
            refcon: Unmanaged.passUnretained(collector).toOpaque(),
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else {
            throw NSError(domain: "MpegTsRemuxerTests", code: Int(createStatus))
        }
        defer { VTCompressionSessionInvalidate(session) }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(session)

        for index in 0..<frameCount {
            var pixelBuffer: CVPixelBuffer?
            let pbStatus = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer
            )
            guard pbStatus == kCVReturnSuccess, let pixelBuffer else {
                throw NSError(domain: "MpegTsRemuxerTests", code: Int(pbStatus))
            }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let shade = UInt8((index * 40 + 30) % 255)
                memset(base, Int32(shade), bytesPerRow * height)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let pts = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))
            let dur = CMTime(value: 1, timescale: CMTimeScale(fps))
            var props: CFDictionary?
            if index == 0 {
                props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            }
            let encodeStatus = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                duration: dur, frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil
            )
            XCTAssertEqual(encodeStatus, noErr)
        }

        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        collector.lock.lock()
        let finalError = collector.error
        let finalFrames = collector.frames
        collector.lock.unlock()
        XCTAssertEqual(finalError, noErr)
        return finalFrames
    }

    private static func mpegCRC32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 {
                crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : (crc << 1)
            }
        }
        return crc
    }

    private static func makePATPacket(pmtPID: UInt16, cc: UInt8) -> Data {
        var section: [UInt8] = [
            0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00,
            0x00, 0x01, UInt8(0xE0 | (pmtPID >> 8)), UInt8(pmtPID & 0xFF),
        ]
        let crc = mpegCRC32(section)
        section.append(contentsOf: [
            UInt8((crc >> 24) & 0xFF), UInt8((crc >> 16) & 0xFF),
            UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF),
        ])
        var packet = [UInt8](repeating: 0xFF, count: 188)
        packet[0] = 0x47
        packet[1] = 0x40
        packet[2] = 0x00
        packet[3] = 0x10 | (cc & 0x0F)
        packet[4] = 0x00
        for (i, byte) in section.enumerated() { packet[5 + i] = byte }
        return Data(packet)
    }

    private static func makePMTPacket(pmtPID: UInt16, videoPID: UInt16, streamType: UInt8 = 0x1B, cc: UInt8) -> Data {
        var section: [UInt8] = [
            0x02, 0xB0, 0x12, 0x00, 0x01, 0xC1, 0x00, 0x00,
            UInt8(0xE0 | (videoPID >> 8)), UInt8(videoPID & 0xFF),
            0xF0, 0x00,
            streamType, UInt8(0xE0 | (videoPID >> 8)), UInt8(videoPID & 0xFF), 0xF0, 0x00,
        ]
        let crc = mpegCRC32(section)
        section.append(contentsOf: [
            UInt8((crc >> 24) & 0xFF), UInt8((crc >> 16) & 0xFF),
            UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF),
        ])
        var packet = [UInt8](repeating: 0xFF, count: 188)
        packet[0] = 0x47
        packet[1] = 0x40 | UInt8((pmtPID >> 8) & 0x1F)
        packet[2] = UInt8(pmtPID & 0xFF)
        packet[3] = 0x10 | (cc & 0x0F)
        packet[4] = 0x00
        for (i, byte) in section.enumerated() { packet[5 + i] = byte }
        return Data(packet)
    }

    private static func encodePTS(_ pts90k: UInt64) -> [UInt8] {
        let p = pts90k & ((1 << 33) - 1)
        return [
            UInt8(0x20 | (((p >> 30) & 7) << 1) | 1),
            UInt8((p >> 22) & 0xFF),
            UInt8((((p >> 15) & 0x7F) << 1) | 1),
            UInt8((p >> 7) & 0xFF),
            UInt8(((p & 0x7F) << 1) | 1),
        ]
    }

    private static func muxFramesToTS(
        _ frames: [(annexB: Data, isKeyframe: Bool, ptsUs: UInt64)],
        pmtPID: UInt16 = 0x0100,
        videoPID: UInt16 = 0x0101,
        basePTS90k: UInt64 = 0
    ) -> Data {
        var out = Data()
        var patCC: UInt8 = 0
        var pmtCC: UInt8 = 0
        var vidCC: UInt8 = 0

        out.append(makePATPacket(pmtPID: pmtPID, cc: patCC)); patCC &+= 1
        out.append(makePMTPacket(pmtPID: pmtPID, videoPID: videoPID, cc: pmtCC)); pmtCC &+= 1

        for frame in frames {
            if frame.isKeyframe {
                out.append(makePATPacket(pmtPID: pmtPID, cc: patCC)); patCC &+= 1
                out.append(makePMTPacket(pmtPID: pmtPID, videoPID: videoPID, cc: pmtCC)); pmtCC &+= 1
            }

            let pts90k = (basePTS90k + (frame.ptsUs * 90) / 1000) & ((1 << 33) - 1)
            var pes = Data([0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05])
            pes.append(contentsOf: encodePTS(pts90k))
            // Mirror MpegTsRecorder.cpp AUD prefix
            pes.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x09, 0xF0])
            pes.append(frame.annexB)

            var offset = 0
            var first = true
            while offset < pes.count {
                let remaining = pes.count - offset
                var packet = [UInt8](repeating: 0xFF, count: 188)
                packet[0] = 0x47
                packet[1] = (first ? 0x40 : 0x00) | UInt8((videoPID >> 8) & 0x1F)
                packet[2] = UInt8(videoPID & 0xFF)
                if remaining >= 184 {
                    packet[3] = 0x10 | (vidCC & 0x0F); vidCC &+= 1
                    pes.copyBytes(to: &packet[4], from: offset..<(offset + 184))
                    offset += 184
                } else {
                    let afTotal = 184 - remaining
                    packet[3] = 0x30 | (vidCC & 0x0F); vidCC &+= 1
                    packet[4] = UInt8(afTotal - 1)
                    if afTotal > 1 { packet[5] = 0x00 }
                    pes.copyBytes(to: &packet[4 + afTotal], from: offset..<(offset + remaining))
                    offset += remaining
                }
                first = false
                out.append(contentsOf: packet)
            }
        }
        return out
    }

    private func makeTempURL(_ filename: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-ts-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent(filename)
    }

    // MARK: - End-to-end remux tests

    func testRemuxSyntheticH264RecordingProducesValidPlayableMP4() async throws {
        let frames = try Self.makeSyntheticH264Frames(width: 64, height: 64, frameCount: 6, fps: 10)
        XCTAssertEqual(frames.count, 6)
        XCTAssertTrue(frames[0].isKeyframe)

        let tsData = Self.muxFramesToTS(frames)
        let inputURL = makeTempURL("recording.ts")
        let outputURL = makeTempURL("recording.mp4")
        try tsData.write(to: inputURL)

        let result = try await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL)
        XCTAssertEqual(result.frameCount, 6)
        XCTAssertEqual(result.width, 64)
        XCTAssertEqual(result.height, 64)
        XCTAssertGreaterThan(result.outputBytes, 0)
        XCTAssertEqual(result.durationSeconds, 0.6, accuracy: 0.15)

        let asset = AVURLAsset(url: outputURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let track = try XCTUnwrap(tracks.first)
        let naturalSize = try await track.load(.naturalSize)
        XCTAssertEqual(Int(naturalSize.width), 64)
        XCTAssertEqual(Int(naturalSize.height), 64)

        // Verify AVAssetReader decodes every remuxed frame into valid 64x64 pixels.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var decodedFrames = 0
        while let sample = output.copyNextSampleBuffer() {
            if let imageBuffer = CMSampleBufferGetImageBuffer(sample) {
                XCTAssertEqual(CVPixelBufferGetWidth(imageBuffer), 64)
                XCTAssertEqual(CVPixelBufferGetHeight(imageBuffer), 64)
                decodedFrames += 1
            }
        }
        XCTAssertEqual(decodedFrames, 6)
        XCTAssertEqual(reader.status, .completed)
    }

    func testRemuxDiscoversNonDefaultPIDsAndRecoversFromLeadingGarbage() async throws {
        let frames = try Self.makeSyntheticH264Frames(width: 64, height: 64, frameCount: 3, fps: 10)
        var tsData = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x47, 0x00, 0x11, 0x22]) // garbage incl. false sync byte
        tsData.append(Self.muxFramesToTS(frames, pmtPID: 0x0234, videoPID: 0x0567))

        let inputURL = makeTempURL("custom-pid.ts")
        let outputURL = makeTempURL("custom-pid.mp4")
        try tsData.write(to: inputURL)

        let result = try await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL)
        XCTAssertEqual(result.frameCount, 3)
        XCTAssertEqual(result.width, 64)
        XCTAssertEqual(result.height, 64)
    }

    func testRemuxSkipsLeadingDeltaFramesBeforeFirstKeyframe() async throws {
        let frames = try Self.makeSyntheticH264Frames(width: 64, height: 64, frameCount: 4, fps: 10)
        // Put a non-keyframe first, followed by the full GOP starting with IDR.
        let reordered = [frames[1]] + frames
        let tsData = Self.muxFramesToTS(reordered)

        let inputURL = makeTempURL("leading-delta.ts")
        let outputURL = makeTempURL("leading-delta.mp4")
        try tsData.write(to: inputURL)

        let result = try await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL)
        XCTAssertEqual(result.frameCount, 4)
    }

    func testDemuxerUnwraps33BitPTSWrapAround() throws {
        let frames = try Self.makeSyntheticH264Frames(width: 64, height: 64, frameCount: 4, fps: 10)
        // Start just 150 ms before 2^33 wrap boundary.
        let nearWrap: UInt64 = (1 << 33) - 13_500
        let tsData = Self.muxFramesToTS(frames, basePTS90k: nearWrap)

        let demuxer = MpegTsDemuxer()
        var units: [H264AccessUnit] = []
        try demuxer.push(tsData) { units.append($0) }
        try demuxer.finish { units.append($0) }

        XCTAssertEqual(units.count, 4)
        for i in 1..<units.count {
            XCTAssertGreaterThan(units[i].pts90k, units[i - 1].pts90k)
        }
    }

    // MARK: - Malformed & bounded input tests

    func testRemuxEmptyFileThrowsEmptyInput() async {
        let inputURL = makeTempURL("empty.ts")
        let outputURL = makeTempURL("empty.mp4")
        FileManager.default.createFile(atPath: inputURL.path, contents: Data())

        do {
            _ = try await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL)
            XCTFail("Expected emptyInput error")
        } catch let error as MpegTsRemuxError {
            XCTAssertEqual(error, .emptyInput)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path))
    }

    func testRemuxTruncatedPacketsAndGarbageDoesNotCrash() async throws {
        let inputURL = makeTempURL("truncated.ts")
        let outputURL = makeTempURL("truncated.mp4")
        var data = Data([0x47, 0x40, 0x00, 0x10]) // truncated PAT
        data.append(Data(repeating: 0xAA, count: 50))
        try data.write(to: inputURL)

        do {
            _ = try await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL)
            XCTFail("Expected noVideoStream error")
        } catch let error as MpegTsRemuxError {
            XCTAssertEqual(error, .noVideoStream)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path))
    }

    func testRemuxBadPIDAndNonH264StreamThrowsNoVideoStream() async throws {
        var data = Data()
        data.append(Self.makePATPacket(pmtPID: 0x0100, cc: 0))
        // Stream type 0x0F (AAC) instead of 0x1B (H.264)
        data.append(Self.makePMTPacket(pmtPID: 0x0100, videoPID: 0x0101, streamType: 0x0F, cc: 0))

        let inputURL = makeTempURL("no-h264.ts")
        let outputURL = makeTempURL("no-h264.mp4")
        try data.write(to: inputURL)

        do {
            _ = try await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL)
            XCTFail("Expected noVideoStream error")
        } catch let error as MpegTsRemuxError {
            XCTAssertEqual(error, .noVideoStream)
        }
    }

    func testDemuxerRejectsOversizedPESWithoutUnboundedGrowth() throws {
        var data = Data()
        data.append(Self.makePATPacket(pmtPID: 0x0100, cc: 0))
        data.append(Self.makePMTPacket(pmtPID: 0x0100, videoPID: 0x0101, cc: 0))

        // Emit 20 consecutive video TS packets (3,680 payload bytes) with only the first having PUSI.
        for i in 0..<20 {
            var packet = [UInt8](repeating: 0x11, count: 188)
            packet[0] = 0x47
            packet[1] = (i == 0 ? 0x40 : 0x00) | 0x01
            packet[2] = 0x01
            packet[3] = 0x10 | UInt8(i & 0x0F)
            data.append(contentsOf: packet)
        }

        let demuxer = MpegTsDemuxer(maxPESBytes: 1024)
        XCTAssertThrowsError(try demuxer.push(data) { _ in }) { error in
            XCTAssertEqual(error as? MpegTsRemuxError, .oversizedPES(limitBytes: 1024))
        }
    }

    func testDemuxerIgnoresOutOfBoundsAdaptationFieldAndBadSectionLengths() throws {
        var data = Data()
        // PAT with bogus section length 0x0FFF
        var badPAT = [UInt8](repeating: 0xFF, count: 188)
        badPAT[0] = 0x47; badPAT[1] = 0x40; badPAT[2] = 0x00; badPAT[3] = 0x10
        badPAT[4] = 0x00; badPAT[5] = 0x00; badPAT[6] = 0xBF; badPAT[7] = 0xFF
        data.append(contentsOf: badPAT)

        // Packet with adaptation_field_length = 250 (> 183)
        var badAF = [UInt8](repeating: 0x00, count: 188)
        badAF[0] = 0x47; badAF[1] = 0x41; badAF[2] = 0x01; badAF[3] = 0x30
        badAF[4] = 250
        data.append(contentsOf: badAF)

        let demuxer = MpegTsDemuxer()
        var units: [H264AccessUnit] = []
        try demuxer.push(data) { units.append($0) }
        try demuxer.finish { units.append($0) }
        XCTAssertTrue(units.isEmpty)
        XCTAssertNil(demuxer.discoveredPMTPID)
    }

    func testRemuxInputTooLargeThrowsBoundedError() async throws {
        let frames = try Self.makeSyntheticH264Frames(width: 64, height: 64, frameCount: 2, fps: 10)
        let tsData = Self.muxFramesToTS(frames)
        let inputURL = makeTempURL("bounded.ts")
        let outputURL = makeTempURL("bounded.mp4")
        try tsData.write(to: inputURL)

        do {
            _ = try await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL, maxInputBytes: 100)
            XCTFail("Expected inputTooLarge error")
        } catch let error as MpegTsRemuxError {
            XCTAssertEqual(error, .inputTooLarge(limitBytes: 100))
        }
    }

    func testRemuxPreCancelledTaskThrowsCancellationError() async throws {
        let frames = try Self.makeSyntheticH264Frames(width: 64, height: 64, frameCount: 2, fps: 10)
        let tsData = Self.muxFramesToTS(frames)
        let inputURL = makeTempURL("cancel.ts")
        let outputURL = makeTempURL("cancel.mp4")
        try tsData.write(to: inputURL)

        let task = Task {
            try await MpegTsToMp4Remuxer.remux(inputURL: inputURL, outputURL: outputURL)
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path))
    }

    // MARK: - Cancellation before run

    /// `cancel()` before `run()` queues an abort while `run()` refuses to
    /// start; both close the input. The input is touched only on the pump's
    /// queue, so this is clean under the thread sanitizer and closes once.
    func testCancelBeforeRunClosesTheInputOnTheQueueOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-remux-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("in.ts")
        try Data(repeating: 0x47, count: 188 * 4).write(to: input)

        for index in 0..<50 {
            let pump = try MpegTsToMp4Remuxer.RemuxPump(
                inputURL: input,
                outputURL: directory.appendingPathComponent("out-\(index).mp4"),
                maxInputBytes: 1 << 20,
                maxPESBytes: 1 << 16
            )
            pump.cancel()
            do {
                _ = try await pump.run()
                XCTFail("Expected CancellationError")
            } catch is CancellationError {
                // Expected
            }
            XCTAssertTrue(pump.inputIsClosedForTesting())
        }
    }
}
