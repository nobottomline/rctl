import Foundation

/// Errors thrown while demuxing or remuxing an MPEG-TS H.264 camera recording.
public enum MpegTsRemuxError: LocalizedError, Equatable, Sendable {
    case emptyInput
    case inputTooLarge(limitBytes: Int64)
    case noVideoStream
    case oversizedPES(limitBytes: Int)
    case noDecodableFrames
    case invalidFormatDescription(Int32)
    case writerFailed(String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "The recording file is empty."
        case .inputTooLarge:
            return "The recording is larger than this device can remux."
        case .noVideoStream:
            return "The recording does not contain an H.264 video stream."
        case .oversizedPES:
            return "The recording contains an oversized video frame."
        case .noDecodableFrames:
            return "The recording contains no complete H.264 keyframes."
        case let .invalidFormatDescription(status):
            return "Could not read H.264 video parameters (status \(status))."
        case let .writerFailed(message):
            return "Could not write the MP4 file: \(message)"
        case let .ioFailed(message):
            return "Could not read the recording file: \(message)"
        }
    }
}

/// One demuxed H.264 access unit extracted from an MPEG-TS video PES packet.
public struct H264AccessUnit: Equatable, Sendable {
    /// Unwrapped presentation timestamp in 90 kHz clock ticks.
    public let pts90k: Int64
    /// Unwrapped decode timestamp in 90 kHz clock ticks.
    public let dts90k: Int64
    /// True when the access unit contains an H.264 IDR slice (NAL type 5).
    public let isKeyframe: Bool
    /// Active Sequence Parameter Set bytes (without Annex-B start code).
    public let sps: Data
    /// Active Picture Parameter Set bytes (without Annex-B start code).
    public let pps: Data
    /// Ordered non-parameter-set NAL units (without start codes) for AVCC packing.
    public let nalUnits: [Data]
}

/// Streaming pure-Swift MPEG-TS demuxer for H.264 elementary streams.
///
/// Parses 188-byte transport packets, dynamically discovers the PMT PID from
/// PAT (PID `0x0000`) and the H.264 video PID (`stream_type == 0x1B`) from PMT,
/// reassembles bounded PES packets, unwraps 33-bit 90 kHz PTS/DTS values, and
/// splits Annex-B payloads into H.264 NAL units.
///
/// Designed for bounded memory use on malformed or adversarial inputs:
/// - Rejects PES packets exceeding `maxPESBytes` instead of growing unboundedly.
/// - Bounds parameter-set sizes and NAL counts per access unit.
/// - Recovers from sync loss without crashing or reading out of bounds.
public final class MpegTsDemuxer {
    public static let packetSize = 188
    public static let syncByte: UInt8 = 0x47
    public static let defaultMaxPESBytes = 4 * 1024 * 1024
    public static let defaultMaxInputBytes: Int64 = 512 * 1024 * 1024
    public static let maxParameterSetBytes = 4096
    public static let maxNALUnitsPerAccessUnit = 512

    private static let patPID: UInt16 = 0x0000
    private static let h264StreamType: UInt8 = 0x1B
    private static let ptsModulus: Int64 = 1 << 33
    private static let ptsHalfModulus: Int64 = 1 << 32

    public let maxPESBytes: Int

    private var remainder = Data()
    private var pmtPID: UInt16?
    private var videoPID: UInt16?
    private var pesBuffer = Data()
    private var hasActivePES = false

    private var activeSPS: Data?
    private var activePPS: Data?
    private var lastRawPTS: UInt64?
    private var ptsWrapOffset: Int64 = 0
    private var lastRawDTS: UInt64?
    private var dtsWrapOffset: Int64 = 0
    private var fallbackPTS90k: Int64 = 0

    public var discoveredPMTPID: UInt16? { pmtPID }
    public var discoveredVideoPID: UInt16? { videoPID }

    public init(maxPESBytes: Int = MpegTsDemuxer.defaultMaxPESBytes) {
        self.maxPESBytes = max(1024, maxPESBytes)
        self.remainder.reserveCapacity(Self.packetSize * 2)
    }

    /// Feeds raw bytes from an MPEG-TS stream and invokes `emit` for each
    /// complete H.264 access unit discovered.
    public func push(_ chunk: Data, emit: (H264AccessUnit) throws -> Void) throws {
        guard !chunk.isEmpty else { return }

        if remainder.isEmpty {
            try processBuffer(chunk, emit: emit)
        } else {
            remainder.append(chunk)
            let combined = remainder
            remainder = Data()
            try processBuffer(combined, emit: emit)
        }
    }

    /// Flushes any trailing buffered PES packet at end of stream.
    public func finish(emit: (H264AccessUnit) throws -> Void) throws {
        if hasActivePES, !pesBuffer.isEmpty {
            let pending = pesBuffer
            pesBuffer.removeAll(keepingCapacity: false)
            hasActivePES = false
            try flushPES(pending, emit: emit)
        }
        remainder.removeAll(keepingCapacity: false)
    }

    // MARK: - Packet framing

    private func processBuffer(_ data: Data, emit: (H264AccessUnit) throws -> Void) throws {
        let count = data.count
        var offset = 0

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }

            while offset < count {
                if base[offset] != Self.syncByte {
                    guard let synced = findSyncOffset(base: base, from: offset, count: count) else {
                        // Discard bytes without a sync byte; keep nothing if none found.
                        offset = count
                        break
                    }
                    offset = synced
                }

                guard count - offset >= Self.packetSize else {
                    break
                }

                // If there is at least one more byte after this packet and it is not
                // a sync byte, verify we didn't lock onto a false 0x47 byte in garbage.
                if offset + Self.packetSize < count, base[offset + Self.packetSize] != Self.syncByte {
                    offset += 1
                    continue
                }

                try parsePacket(base: base + offset, emit: emit)
                offset += Self.packetSize
            }
        }

        if offset < count {
            remainder = Data(data.subdata(in: offset..<count))
        }
    }

    private func findSyncOffset(base: UnsafePointer<UInt8>, from start: Int, count: Int) -> Int? {
        var i = start
        while i < count {
            if base[i] == Self.syncByte {
                if i + Self.packetSize < count {
                    if base[i + Self.packetSize] == Self.syncByte {
                        return i
                    }
                } else {
                    return i
                }
            }
            i += 1
        }
        return nil
    }

    private func parsePacket(base: UnsafePointer<UInt8>, emit: (H264AccessUnit) throws -> Void) throws {
        let b1 = base[1]
        let b2 = base[2]
        let b3 = base[3]

        // Transport Error Indicator
        if (b1 & 0x80) != 0 { return }
        // Transport Scrambling Control (non-zero = scrambled)
        if (b3 & 0xC0) != 0 { return }

        let pusi = (b1 & 0x40) != 0
        let pid = (UInt16(b1 & 0x1F) << 8) | UInt16(b2)
        let afc = (b3 >> 4) & 0x03

        // Payload present only when afc == 1 or afc == 3.
        guard afc == 1 || afc == 3 else { return }

        var payloadStart = 4
        if afc == 3 {
            let afLength = Int(base[4])
            payloadStart = 5 + afLength
            guard payloadStart < Self.packetSize else { return }
        }

        let payloadLength = Self.packetSize - payloadStart
        guard payloadLength > 0 else { return }
        let payloadPtr = base + payloadStart

        if pid == Self.patPID {
            parsePAT(payloadPtr, length: payloadLength, pusi: pusi)
        } else if let pmtPID, pid == pmtPID {
            parsePMT(payloadPtr, length: payloadLength, pusi: pusi)
        } else if let videoPID, pid == videoPID {
            try handleVideoPayload(payloadPtr, length: payloadLength, pusi: pusi, emit: emit)
        }
    }

    // MARK: - PAT & PMT

    private func parsePAT(_ ptr: UnsafePointer<UInt8>, length: Int, pusi: Bool) {
        guard pusi, length >= 1 else { return }
        let pointerField = Int(ptr[0])
        let sectionStart = 1 + pointerField
        guard sectionStart + 8 <= length else { return }

        let section = ptr + sectionStart
        let remaining = length - sectionStart
        // table_id must be 0x00 for PAT
        guard section[0] == 0x00 else { return }
        let sectionLength = (Int(section[1] & 0x0F) << 8) | Int(section[2])
        // Minimum: 5 header bytes after section_length + 4 CRC bytes = 9
        guard sectionLength >= 9, 3 + sectionLength <= remaining else { return }

        let entriesEnd = 3 + sectionLength - 4
        var cursor = 8
        while cursor + 4 <= entriesEnd {
            let programNumber = (UInt16(section[cursor]) << 8) | UInt16(section[cursor + 1])
            let programMapPID = (UInt16(section[cursor + 2] & 0x1F) << 8) | UInt16(section[cursor + 3])
            if programNumber != 0, programMapPID != 0, programMapPID != 0x1FFF {
                pmtPID = programMapPID
                return
            }
            cursor += 4
        }
    }

    private func parsePMT(_ ptr: UnsafePointer<UInt8>, length: Int, pusi: Bool) {
        guard pusi, length >= 1 else { return }
        let pointerField = Int(ptr[0])
        let sectionStart = 1 + pointerField
        guard sectionStart + 12 <= length else { return }

        let section = ptr + sectionStart
        let remaining = length - sectionStart
        // table_id must be 0x02 for PMT
        guard section[0] == 0x02 else { return }
        let sectionLength = (Int(section[1] & 0x0F) << 8) | Int(section[2])
        // Minimum: 9 bytes after section_length + 4 CRC bytes = 13
        guard sectionLength >= 13, 3 + sectionLength <= remaining else { return }

        let programInfoLength = (Int(section[10] & 0x0F) << 8) | Int(section[11])
        let entriesEnd = 3 + sectionLength - 4
        var cursor = 12 + programInfoLength
        guard cursor <= entriesEnd else { return }

        while cursor + 5 <= entriesEnd {
            let streamType = section[cursor]
            let elementaryPID = (UInt16(section[cursor + 1] & 0x1F) << 8) | UInt16(section[cursor + 2])
            let esInfoLength = (Int(section[cursor + 3] & 0x0F) << 8) | Int(section[cursor + 4])
            cursor += 5 + esInfoLength
            guard cursor <= entriesEnd else { break }

            if streamType == Self.h264StreamType, elementaryPID != 0, elementaryPID != 0x1FFF {
                if videoPID != elementaryPID {
                    videoPID = elementaryPID
                    pesBuffer.removeAll(keepingCapacity: true)
                    hasActivePES = false
                }
                return
            }
        }
    }

    // MARK: - PES reassembly

    private func handleVideoPayload(
        _ ptr: UnsafePointer<UInt8>,
        length: Int,
        pusi: Bool,
        emit: (H264AccessUnit) throws -> Void
    ) throws {
        if pusi {
            if hasActivePES, !pesBuffer.isEmpty {
                let completed = pesBuffer
                pesBuffer = Data()
                try flushPES(completed, emit: emit)
            }
            guard length <= maxPESBytes else {
                throw MpegTsRemuxError.oversizedPES(limitBytes: maxPESBytes)
            }
            hasActivePES = true
            pesBuffer.removeAll(keepingCapacity: true)
            pesBuffer.append(ptr, count: length)
        } else if hasActivePES {
            guard pesBuffer.count + length <= maxPESBytes else {
                pesBuffer.removeAll(keepingCapacity: false)
                hasActivePES = false
                throw MpegTsRemuxError.oversizedPES(limitBytes: maxPESBytes)
            }
            pesBuffer.append(ptr, count: length)
        }
    }

    private func flushPES(_ pes: Data, emit: (H264AccessUnit) throws -> Void) throws {
        guard pes.count >= 9 else { return }

        let parsed: (pts: Int64, dts: Int64, payloadRange: Range<Int>)? = pes.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            // PES start code prefix: 0x00 0x00 0x01
            guard bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0x01 else { return nil }
            // Video stream_id: 0xE0..0xEF
            let streamID = bytes[3]
            guard streamID >= 0xE0, streamID <= 0xEF else { return nil }

            let declaredLength = (Int(bytes[4]) << 8) | Int(bytes[5])
            let pesEnd: Int
            if declaredLength > 0, 6 + declaredLength <= pes.count {
                pesEnd = 6 + declaredLength
            } else {
                pesEnd = pes.count
            }

            // Optional PES header marker bits: '10'
            guard (bytes[6] & 0xC0) == 0x80 else { return nil }
            let ptsDtsFlags = (bytes[7] >> 6) & 0x03
            let headerDataLength = Int(bytes[8])
            let payloadStart = 9 + headerDataLength
            guard payloadStart <= pesEnd else { return nil }

            var pts90k: Int64
            var dts90k: Int64

            if (ptsDtsFlags == 0x02 || ptsDtsFlags == 0x03), headerDataLength >= 5,
               let rawPTS = Self.decode33BitTimestamp(bytes + 9) {
                pts90k = unwrapPTS(rawPTS)
                if ptsDtsFlags == 0x03, headerDataLength >= 10,
                   let rawDTS = Self.decode33BitTimestamp(bytes + 14) {
                    dts90k = unwrapDTS(rawDTS)
                } else {
                    dts90k = pts90k
                }
            } else {
                pts90k = fallbackPTS90k
                dts90k = fallbackPTS90k
                fallbackPTS90k += 9_000
            }

            return (pts90k, dts90k, payloadStart..<pesEnd)
        }

        guard let parsed, !parsed.payloadRange.isEmpty else { return }

        let nalUnits = Self.extractAnnexBNALUnits(from: pes, in: parsed.payloadRange, maxCount: Self.maxNALUnitsPerAccessUnit)
        guard !nalUnits.isEmpty else { return }

        var frameNALs: [Data] = []
        frameNALs.reserveCapacity(nalUnits.count)
        var isKeyframe = false
        var hasVCL = false

        for nal in nalUnits {
            guard let firstByte = nal.first else { continue }
            let nalType = firstByte & 0x1F
            switch nalType {
            case 7: // SPS
                if nal.count <= Self.maxParameterSetBytes {
                    activeSPS = nal
                }
            case 8: // PPS
                if nal.count <= Self.maxParameterSetBytes {
                    activePPS = nal
                }
            case 9: // Access Unit Delimiter — not needed in AVCC MP4 samples
                continue
            case 5: // IDR slice
                isKeyframe = true
                hasVCL = true
                frameNALs.append(nal)
            case 1...4: // Non-IDR VCL slices
                hasVCL = true
                frameNALs.append(nal)
            default:
                // Keep SEI (6) and other auxiliary NALs if paired with VCL slices.
                frameNALs.append(nal)
            }
        }

        guard hasVCL, let sps = activeSPS, let pps = activePPS else { return }

        let unit = H264AccessUnit(
            pts90k: parsed.pts,
            dts90k: parsed.dts,
            isKeyframe: isKeyframe,
            sps: sps,
            pps: pps,
            nalUnits: frameNALs
        )
        try emit(unit)
    }

    // MARK: - Timestamp decoding & unwrapping

    static func decode33BitTimestamp(_ bytes: UnsafePointer<UInt8>) -> UInt64? {
        // Marker bits: bit 0 of bytes[0], bytes[2], bytes[4] must be 1.
        guard (bytes[0] & 0x01) == 1, (bytes[2] & 0x01) == 1, (bytes[4] & 0x01) == 1 else {
            return nil
        }
        let b0 = UInt64(bytes[0])
        let b1 = UInt64(bytes[1])
        let b2 = UInt64(bytes[2])
        let b3 = UInt64(bytes[3])
        let b4 = UInt64(bytes[4])
        return ((b0 & 0x0E) << 29)
            | (b1 << 22)
            | ((b2 & 0xFE) << 14)
            | (b3 << 7)
            | (b4 >> 1)
    }

    private func unwrapPTS(_ raw: UInt64) -> Int64 {
        if let previous = lastRawPTS {
            let delta = Int64(raw) - Int64(previous)
            if delta < -Self.ptsHalfModulus {
                ptsWrapOffset += Self.ptsModulus
            } else if delta > Self.ptsHalfModulus {
                ptsWrapOffset -= Self.ptsModulus
            }
        }
        lastRawPTS = raw
        return Int64(raw) + ptsWrapOffset
    }

    private func unwrapDTS(_ raw: UInt64) -> Int64 {
        if let previous = lastRawDTS {
            let delta = Int64(raw) - Int64(previous)
            if delta < -Self.ptsHalfModulus {
                dtsWrapOffset += Self.ptsModulus
            } else if delta > Self.ptsHalfModulus {
                dtsWrapOffset -= Self.ptsModulus
            }
        }
        lastRawDTS = raw
        return Int64(raw) + dtsWrapOffset
    }

    // MARK: - Annex-B NAL splitting

    /// Splits an H.264 Annex-B byte range into raw NAL units (excluding 3-byte
    /// `00 00 01` and 4-byte `00 00 00 01` start codes).
    public static func extractAnnexBNALUnits(
        from data: Data,
        in range: Range<Int>? = nil,
        maxCount: Int = MpegTsDemuxer.maxNALUnitsPerAccessUnit
    ) -> [Data] {
        let bounds = range ?? (0..<data.count)
        guard bounds.lowerBound >= 0, bounds.upperBound <= data.count, bounds.count >= 4 else {
            return []
        }

        return data.withUnsafeBytes { raw -> [Data] in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            let end = bounds.upperBound
            var results: [Data] = []
            var nalStart: Int?
            var i = bounds.lowerBound

            while i < end {
                var startCodeLen = 0
                if i + 3 <= end, base[i] == 0x00, base[i + 1] == 0x00 {
                    if base[i + 2] == 0x01 {
                        startCodeLen = 3
                    } else if i + 4 <= end, base[i + 2] == 0x00, base[i + 3] == 0x01 {
                        startCodeLen = 4
                    }
                }

                if startCodeLen > 0 {
                    if let currentStart = nalStart, currentStart < i {
                        results.append(Data(bytes: base + currentStart, count: i - currentStart))
                        if results.count >= maxCount {
                            return results
                        }
                    }
                    i += startCodeLen
                    nalStart = i
                } else {
                    i += 1
                }
            }

            if let currentStart = nalStart, currentStart < end, results.count < maxCount {
                results.append(Data(bytes: base + currentStart, count: end - currentStart))
            }

            return results
        }
    }
}
