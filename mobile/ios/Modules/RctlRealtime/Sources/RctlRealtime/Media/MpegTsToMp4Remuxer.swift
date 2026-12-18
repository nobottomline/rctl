@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// Summary of a completed MPEG-TS H.264 to MP4 passthrough remux.
public struct MpegTsRemuxResult: Equatable, Sendable {
    public let frameCount: Int
    public let durationSeconds: Double
    public let width: Int
    public let height: Int
    public let outputBytes: Int64

    public init(frameCount: Int, durationSeconds: Double, width: Int, height: Int, outputBytes: Int64) {
        self.frameCount = frameCount
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.outputBytes = outputBytes
    }
}

/// Losslessly remuxes an H.264 MPEG-TS recording to an `.mp4` container using
/// `AVAssetWriter` passthrough (zero transcoding, zero quality loss).
///
/// Streams the input file in fixed 64 KiB chunks through `MpegTsDemuxer`,
/// converts Annex-B NAL units to AVCC length-prefixed samples, builds
/// `CMVideoFormatDescription` from SPS/PPS (updating on mid-stream parameter
/// changes such as front/rear camera switches), and writes an MP4 with
/// `shouldOptimizeForNetworkUse = true`.
public enum MpegTsToMp4Remuxer {
    private static let readChunkSize = MpegTsDemuxer.packetSize * 348 // 65,424 bytes (exact multiple of 188)
    private static let defaultFrameDuration90k: Int64 = 9_000 // 100 ms (10 fps default camera rate)

    /// Remuxes `inputURL` (MPEG-TS H.264) into `outputURL` (MP4).
    /// Removes any partial file at `outputURL` on error or cancellation.
    public static func remux(
        inputURL: URL,
        outputURL: URL,
        maxInputBytes: Int64 = MpegTsDemuxer.defaultMaxInputBytes,
        maxPESBytes: Int = MpegTsDemuxer.defaultMaxPESBytes
    ) async throws -> MpegTsRemuxResult {
        try Task.checkCancellation()

        let fileSize = try validatedInputSize(at: inputURL, maxInputBytes: maxInputBytes)
        guard fileSize > 0 else { throw MpegTsRemuxError.emptyInput }

        let pump = try RemuxPump(
            inputURL: inputURL,
            outputURL: outputURL,
            maxInputBytes: maxInputBytes,
            maxPESBytes: maxPESBytes
        )

        return try await withTaskCancellationHandler {
            try await pump.run()
        } onCancel: {
            pump.cancel()
        }
    }

    private static func validatedInputSize(at url: URL, maxInputBytes: Int64) throws -> Int64 {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw MpegTsRemuxError.ioFailed(error.localizedDescription)
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        if size > maxInputBytes {
            throw MpegTsRemuxError.inputTooLarge(limitBytes: maxInputBytes)
        }
        return size
    }

    static func makeFormatDescription(sps: Data, pps: Data) throws -> CMVideoFormatDescription {
        var formatDescription: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDescription
                )
            }
        }
        guard status == noErr, let formatDescription else {
            throw MpegTsRemuxError.invalidFormatDescription(status)
        }
        return formatDescription
    }

    static func makeSampleBuffer(
        nalUnits: [Data],
        formatDescription: CMVideoFormatDescription,
        pts: CMTime,
        dts: CMTime,
        duration: CMTime,
        isKeyframe: Bool
    ) throws -> CMSampleBuffer {
        let totalSize = nalUnits.reduce(0) { $0 + 4 + $1.count }
        guard totalSize > 0 else {
            throw MpegTsRemuxError.writerFailed("Empty video access unit.")
        }

        var avcc = Data()
        avcc.reserveCapacity(totalSize)
        for nal in nalUnits {
            var lengthBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lengthBE) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            throw MpegTsRemuxError.writerFailed("Could not allocate sample buffer (\(status)).")
        }

        status = avcc.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw MpegTsRemuxError.writerFailed("Could not fill sample buffer (\(status)).")
        }

        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: pts,
            decodeTimeStamp: dts
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw MpegTsRemuxError.writerFailed("Could not construct sample buffer (\(status)).")
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isKeyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }

        return sampleBuffer
    }

    // MARK: - Streaming pump

    /// Owns `FileHandle`, `MpegTsDemuxer`, `AVAssetWriter` and `AVAssetWriterInput`.
    /// All mutable media state is confined to `queue`; `stateLock` coordinates
    /// cancellation and one-shot continuation resumption across threads.
    private final class RemuxPump: @unchecked Sendable {
        private let inputURL: URL
        private let outputURL: URL
        private let maxInputBytes: Int64
        private let demuxer: MpegTsDemuxer
        private let queue = DispatchQueue(label: "com.greatlove.rctl.ts-remux", qos: .userInitiated)

        private let stateLock = NSLock()
        private var cancelled = false
        private var completed = false
        private var continuation: CheckedContinuation<MpegTsRemuxResult, Error>?

        // Confined to `queue`.
        private var fileHandle: FileHandle?
        private var totalBytesRead: Int64 = 0
        private var reachedEOF = false
        private var bufferedUnits: [H264AccessUnit] = []
        private var bufferReadIndex = 0
        private var pendingUnit: H264AccessUnit?
        private var writer: AVAssetWriter?
        private var writerInput: AVAssetWriterInput?
        private var activeSPS: Data?
        private var activePPS: Data?
        private var activeFormatDescription: CMVideoFormatDescription?
        private var initialWidth = 0
        private var initialHeight = 0
        private var basePTS90k: Int64 = 0
        private var baseDTS90k: Int64 = 0
        private var lastEmittedDTS90k: Int64?
        private var lastDuration90k: Int64 = MpegTsToMp4Remuxer.defaultFrameDuration90k
        private var emittedFrames = 0
        private var lastEndPTS90k: Int64 = 0
        private var finishing = false

        init(inputURL: URL, outputURL: URL, maxInputBytes: Int64, maxPESBytes: Int) throws {
            self.inputURL = inputURL
            self.outputURL = outputURL
            self.maxInputBytes = maxInputBytes
            self.demuxer = MpegTsDemuxer(maxPESBytes: maxPESBytes)
            do {
                self.fileHandle = try FileHandle(forReadingFrom: inputURL)
            } catch {
                throw MpegTsRemuxError.ioFailed(error.localizedDescription)
            }
        }

        deinit {
            closeInput()
        }

        func run() async throws -> MpegTsRemuxResult {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart: Bool = stateLock.withLock {
                    if cancelled {
                        completed = true
                        return false
                    }
                    self.continuation = continuation
                    return true
                }
                if !shouldStart {
                    closeInput()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                queue.async { [self] in
                    self.startOnQueue()
                }
            }
        }

        func cancel() {
            let shouldAbort: Bool = stateLock.withLock {
                cancelled = true
                return !completed
            }
            guard shouldAbort else { return }
            queue.async { [self] in
                self.abortOnQueue(CancellationError())
            }
        }

        private var isCancelled: Bool {
            stateLock.withLock { cancelled }
        }

        private func startOnQueue() {
            guard !isCancelled else {
                abortOnQueue(CancellationError())
                return
            }

            do {
                // Scan until the first H.264 IDR keyframe with SPS + PPS so we never
                // create an empty MP4 if the input has no decodable video.
                guard let firstKeyframe = try nextKeyframeUnit() else {
                    if demuxer.discoveredVideoPID == nil {
                        throw MpegTsRemuxError.noVideoStream
                    }
                    throw MpegTsRemuxError.noDecodableFrames
                }

                let formatDesc = try MpegTsToMp4Remuxer.makeFormatDescription(
                    sps: firstKeyframe.sps,
                    pps: firstKeyframe.pps
                )
                let dimensions = CMVideoFormatDescriptionGetDimensions(formatDesc)
                initialWidth = Int(dimensions.width)
                initialHeight = Int(dimensions.height)
                activeSPS = firstKeyframe.sps
                activePPS = firstKeyframe.pps
                activeFormatDescription = formatDesc
                basePTS90k = firstKeyframe.pts90k
                baseDTS90k = firstKeyframe.dts90k
                pendingUnit = firstKeyframe

                try? FileManager.default.removeItem(at: outputURL)
                let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
                assetWriter.shouldOptimizeForNetworkUse = true

                let input = AVAssetWriterInput(
                    mediaType: .video,
                    outputSettings: nil,
                    sourceFormatHint: formatDesc
                )
                input.expectsMediaDataInRealTime = false
                guard assetWriter.canAdd(input) else {
                    throw MpegTsRemuxError.writerFailed("Asset writer rejected H.264 passthrough input.")
                }
                assetWriter.add(input)

                guard assetWriter.startWriting() else {
                    let message = assetWriter.error?.localizedDescription ?? "Unable to start writing."
                    throw MpegTsRemuxError.writerFailed(message)
                }
                assetWriter.startSession(atSourceTime: .zero)

                writer = assetWriter
                writerInput = input

                input.requestMediaDataWhenReady(on: queue) { [self] in
                    self.pumpOnQueue()
                }
            } catch {
                abortOnQueue(error)
            }
        }

        private func pumpOnQueue() {
            guard !finishing else { return }
            guard !isCancelled else {
                abortOnQueue(CancellationError())
                return
            }
            guard let input = writerInput, let writer else { return }

            do {
                while input.isReadyForMoreMediaData {
                    if isCancelled {
                        abortOnQueue(CancellationError())
                        return
                    }
                    if writer.status == .failed {
                        let msg = writer.error?.localizedDescription ?? "Asset writer failed."
                        throw MpegTsRemuxError.writerFailed(msg)
                    }

                    if let nextUnit = try nextAccessUnit() {
                        if let current = pendingUnit {
                            try appendUnit(current, nextPTS90k: nextUnit.pts90k, to: input)
                        }
                        pendingUnit = nextUnit
                    } else {
                        // EOF: flush the final buffered unit and finish writing.
                        if let finalUnit = pendingUnit {
                            pendingUnit = nil
                            try appendUnit(finalUnit, nextPTS90k: nil, to: input)
                        }
                        finishWritingOnQueue()
                        return
                    }
                }
            } catch {
                abortOnQueue(error)
            }
        }

        private func appendUnit(
            _ unit: H264AccessUnit,
            nextPTS90k: Int64?,
            to input: AVAssetWriterInput
        ) throws {
            let formatDesc: CMVideoFormatDescription
            if unit.sps == activeSPS, unit.pps == activePPS, let existing = activeFormatDescription {
                formatDesc = existing
            } else {
                let updated = try MpegTsToMp4Remuxer.makeFormatDescription(sps: unit.sps, pps: unit.pps)
                activeSPS = unit.sps
                activePPS = unit.pps
                activeFormatDescription = updated
                formatDesc = updated
            }

            var relDTS = max(0, unit.dts90k - baseDTS90k)
            if let prevDTS = lastEmittedDTS90k, relDTS <= prevDTS {
                relDTS = prevDTS + 1
            }
            let relPTS = max(relDTS, unit.pts90k - basePTS90k)
            lastEmittedDTS90k = relDTS

            let durationTicks: Int64
            if let nextPTS90k {
                let nextRel = nextPTS90k - basePTS90k
                let delta = nextRel - relPTS
                if delta > 0 && delta <= 90_000 * 10 {
                    durationTicks = delta
                    lastDuration90k = delta
                } else {
                    durationTicks = lastDuration90k
                }
            } else {
                durationTicks = lastDuration90k
            }

            let pts = CMTime(value: relPTS, timescale: 90_000)
            let dts = CMTime(value: relDTS, timescale: 90_000)
            let duration = CMTime(value: durationTicks, timescale: 90_000)

            let sampleBuffer = try MpegTsToMp4Remuxer.makeSampleBuffer(
                nalUnits: unit.nalUnits,
                formatDescription: formatDesc,
                pts: pts,
                dts: dts,
                duration: duration,
                isKeyframe: unit.isKeyframe
            )

            guard input.append(sampleBuffer) else {
                let message = writer?.error?.localizedDescription ?? "Writer rejected video sample."
                throw MpegTsRemuxError.writerFailed(message)
            }
            emittedFrames += 1
            lastEndPTS90k = max(lastEndPTS90k, relPTS + durationTicks)
        }

        private func finishWritingOnQueue() {
            guard !finishing, let writer, let input = writerInput else { return }
            finishing = true
            closeInput()
            input.markAsFinished()
            writer.finishWriting { [self] in
                self.queue.async { [self] in
                    self.handleWriterFinishedOnQueue()
                }
            }
        }

        private func handleWriterFinishedOnQueue() {
            if isCancelled {
                try? FileManager.default.removeItem(at: outputURL)
                complete(.failure(CancellationError()))
                return
            }
            guard let writer else {
                complete(.failure(MpegTsRemuxError.writerFailed("Missing asset writer.")))
                return
            }
            if writer.status == .completed {
                let attrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path)
                let outputBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let result = MpegTsRemuxResult(
                    frameCount: emittedFrames,
                    durationSeconds: Double(lastEndPTS90k) / 90_000.0,
                    width: initialWidth,
                    height: initialHeight,
                    outputBytes: outputBytes
                )
                complete(.success(result))
            } else {
                try? FileManager.default.removeItem(at: outputURL)
                let msg = writer.error?.localizedDescription ?? "Failed to finalize MP4."
                complete(.failure(MpegTsRemuxError.writerFailed(msg)))
            }
        }

        private func abortOnQueue(_ error: Error) {
            finishing = true
            closeInput()
            if let writer, writer.status == .writing {
                writer.cancelWriting()
            }
            self.writer = nil
            self.writerInput = nil
            try? FileManager.default.removeItem(at: outputURL)
            complete(.failure(error))
        }

        private func complete(_ outcome: Result<MpegTsRemuxResult, Error>) {
            let cont: CheckedContinuation<MpegTsRemuxResult, Error>? = stateLock.withLock {
                guard !completed else { return nil }
                completed = true
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(with: outcome)
        }

        private func nextKeyframeUnit() throws -> H264AccessUnit? {
            while let unit = try nextAccessUnit() {
                if unit.isKeyframe {
                    return unit
                }
            }
            return nil
        }

        private func nextAccessUnit() throws -> H264AccessUnit? {
            while true {
                if bufferReadIndex < bufferedUnits.count {
                    let unit = bufferedUnits[bufferReadIndex]
                    bufferReadIndex += 1
                    if bufferReadIndex == bufferedUnits.count {
                        bufferedUnits.removeAll(keepingCapacity: true)
                        bufferReadIndex = 0
                    }
                    return unit
                }
                if reachedEOF {
                    return nil
                }
                try readNextChunk()
            }
        }

        private func readNextChunk() throws {
            guard let handle = fileHandle else {
                reachedEOF = true
                return
            }
            let chunk: Data
            if #available(iOS 13.4, macOS 10.15.4, *) {
                do {
                    chunk = try handle.read(upToCount: MpegTsToMp4Remuxer.readChunkSize) ?? Data()
                } catch {
                    throw MpegTsRemuxError.ioFailed(error.localizedDescription)
                }
            } else {
                chunk = handle.readData(ofLength: MpegTsToMp4Remuxer.readChunkSize)
            }

            if chunk.isEmpty {
                reachedEOF = true
                try demuxer.finish { unit in
                    bufferedUnits.append(unit)
                }
                closeInput()
                return
            }

            totalBytesRead += Int64(chunk.count)
            if totalBytesRead > maxInputBytes {
                throw MpegTsRemuxError.inputTooLarge(limitBytes: maxInputBytes)
            }

            try demuxer.push(chunk) { unit in
                bufferedUnits.append(unit)
            }
        }

        private func closeInput() {
            guard let handle = fileHandle else { return }
            fileHandle = nil
            if #available(iOS 13.4, macOS 10.15.4, *) {
                try? handle.close()
            } else {
                handle.closeFile()
            }
        }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
