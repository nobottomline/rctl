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
    private static let pesRetainedCapacityLimit = 512 * 1024

    public let maxPESBytes: Int

    private var remainder: [UInt8] = []
    private var pmtPID: UInt16?
    private var videoPID: UInt16?
    private var pesBuffer: [UInt8] = []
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
        self.pesBuffer.reserveCapacity(min(self.maxPESBytes, 64 * 1024))
    }

    /// Feeds raw bytes from an MPEG-TS stream and invokes `emit` for each
    /// complete H.264 access unit discovered.
    public func push(_ chunk: Data, emit: (H264AccessUnit) throws -> Void) throws {
        guard !chunk.isEmpty else { return }
        try chunk.withUnsafeBytes { raw in
            try push(raw, emit: emit)
        }
    }

    /// Zero-copy raw buffer entry point used by streaming file remuxing.
    func push(_ raw: UnsafeRawBufferPointer, emit: (H264AccessUnit) throws -> Void) throws {
        let count = raw.count
        guard count > 0, let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }

        var offset = 0
        // If a previous chunk left a partial trailing packet, stitch only the
        // straddling packet (+1 sync verification byte) instead of copying the
        // entire incoming chunk.
        if !remainder.isEmpty {
            let needed = Self.packetSize + 1
            let take = min(count, max(0, needed - remainder.count))
            if take > 0 {
                remainder.append(contentsOf: UnsafeBufferPointer(start: base, count: take))
                offset = take
            }
            if remainder.count < Self.packetSize {
                return
            }
            var remOffset = 0
            let remCount = remainder.count
            try remainder.withUnsafeBufferPointer { remBuf in
                guard let remBase = remBuf.baseAddress else { return }
                while remOffset < remCount {
                    if remBase[remOffset] != Self.syncByte {
                        guard let synced = findSyncOffset(base: remBase, from: remOffset, count: remCount) else {
                            remOffset = remCount
                            break
                        }
                        remOffset = synced
                    }
                    guard remCount - remOffset >= Self.packetSize else { break }
                    if remOffset + Self.packetSize < remCount, remBase[remOffset + Self.packetSize] != Self.syncByte {
                        remOffset += 1
                        continue
                    }
                    try parsePacket(base: remBase + remOffset, emit: emit)
                    remOffset += Self.packetSize
                }
            }
            let leftover = remCount - remOffset
            if leftover == 0 {
                remainder.removeAll(keepingCapacity: true)
            } else if leftover <= offset {
                // Rewind into `base` so the main in-place loop handles the sync byte cleanly.
                offset -= leftover
                remainder.removeAll(keepingCapacity: true)
            } else {
                // Leftover spans past `offset` (chunk was tiny): compact remainder and wait for more.
                if remOffset > 0 {
                    remainder.removeFirst(remOffset)
                }
                if offset < count {
                    remainder.append(contentsOf: UnsafeBufferPointer(start: base + offset, count: count - offset))
                }
                return
            }
        }

        while offset < count {
            if base[offset] != Self.syncByte {
                guard let synced = findSyncOffset(base: base, from: offset, count: count) else {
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

        if offset < count {
            remainder.append(contentsOf: UnsafeBufferPointer(start: base + offset, count: count - offset))
        }
    }

    /// Flushes any trailing buffered PES packet at end of stream.
    public func finish(emit: (H264AccessUnit) throws -> Void) throws {
        if hasActivePES, !pesBuffer.isEmpty {
            hasActivePES = false
            try flushActivePES(emit: emit)
        }
        pesBuffer.removeAll(keepingCapacity: false)
        remainder.removeAll(keepingCapacity: false)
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
                try flushActivePES(emit: emit)
            }
            guard length <= maxPESBytes else {
                pesBuffer.removeAll(keepingCapacity: false)
                hasActivePES = false
                throw MpegTsRemuxError.oversizedPES(limitBytes: maxPESBytes)
            }
            hasActivePES = true
            let keepCapacity = pesBuffer.capacity <= Self.pesRetainedCapacityLimit
            pesBuffer.removeAll(keepingCapacity: keepCapacity)
            pesBuffer.append(contentsOf: UnsafeBufferPointer(start: ptr, count: length))
        } else if hasActivePES {
            guard pesBuffer.count + length <= maxPESBytes else {
                pesBuffer.removeAll(keepingCapacity: false)
                hasActivePES = false
                throw MpegTsRemuxError.oversizedPES(limitBytes: maxPESBytes)
            }
            pesBuffer.append(contentsOf: UnsafeBufferPointer(start: ptr, count: length))
        }
    }

    private func flushActivePES(emit: (H264AccessUnit) throws -> Void) throws {
        let count = pesBuffer.count
        guard count >= 9 else { return }

        let unit: H264AccessUnit? = pesBuffer.withUnsafeBufferPointer { buf -> H264AccessUnit? in
            guard let bytes = buf.baseAddress else { return nil }
            // PES start code prefix: 0x00 0x00 0x01
            guard bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0x01 else { return nil }
            // Video stream_id: 0xE0..0xEF
            let streamID = bytes[3]
            guard streamID >= 0xE0, streamID <= 0xEF else { return nil }

            let declaredLength = (Int(bytes[4]) << 8) | Int(bytes[5])
            let pesEnd: Int
            if declaredLength > 0, 6 + declaredLength <= count {
                pesEnd = 6 + declaredLength
            } else {
                pesEnd = count
            }

            // Optional PES header marker bits: '10'
            guard (bytes[6] & 0xC0) == 0x80 else { return nil }
            let ptsDtsFlags = (bytes[7] >> 6) & 0x03
            let headerDataLength = Int(bytes[8])
            let payloadStart = 9 + headerDataLength
            guard payloadStart < pesEnd else { return nil }

            let pts90k: Int64
            let dts90k: Int64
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

            var frameNALs: [Data] = []
            frameNALs.reserveCapacity(4)
            var isKeyframe = false
            var hasVCL = false

            Self.scanAnnexBNALRanges(base: bytes, start: payloadStart, end: pesEnd, maxCount: Self.maxNALUnitsPerAccessUnit) { nalStart, nalLength in
                let nalPtr = bytes + nalStart
                let nalType = nalPtr[0] & 0x1F
                switch nalType {
                case 7: // SPS — skip allocation when unchanged
                    if nalLength <= Self.maxParameterSetBytes {
                        if !Self.dataEquals(activeSPS, ptr: nalPtr, count: nalLength) {
                            activeSPS = Data(bytes: nalPtr, count: nalLength)
                        }
                    }
                case 8: // PPS — skip allocation when unchanged
                    if nalLength <= Self.maxParameterSetBytes {
                        if !Self.dataEquals(activePPS, ptr: nalPtr, count: nalLength) {
                            activePPS = Data(bytes: nalPtr, count: nalLength)
                        }
                    }
                case 9: // Access Unit Delimiter — skip without allocating
                    return
                case 5: // IDR slice
                    isKeyframe = true
                    hasVCL = true
                    frameNALs.append(Data(bytes: nalPtr, count: nalLength))
                case 1...4: // Non-IDR VCL slices
                    hasVCL = true
                    frameNALs.append(Data(bytes: nalPtr, count: nalLength))
                default:
                    frameNALs.append(Data(bytes: nalPtr, count: nalLength))
                }
            }

            guard hasVCL, let sps = activeSPS, let pps = activePPS else { return nil }
            return H264AccessUnit(
                pts90k: pts90k,
                dts90k: dts90k,
                isKeyframe: isKeyframe,
                sps: sps,
                pps: pps,
                nalUnits: frameNALs
            )
        }

        if let unit {
            try emit(unit)
        }
    }

    @inline(__always)
    private static func dataEquals(_ existing: Data?, ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        guard let existing, existing.count == count else { return false }
        return existing.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return count == 0 }
            return memcmp(base, ptr, count) == 0
        }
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
            var results: [Data] = []
            scanAnnexBNALRanges(base: base, start: bounds.lowerBound, end: bounds.upperBound, maxCount: maxCount) { nalStart, nalLength in
                results.append(Data(bytes: base + nalStart, count: nalLength))
            }
            return results
        }
    }

    /// Boyer-Moore-style 3-byte-skip Annex-B start-code scanner. Because both
    /// `00 00 01` and `00 00 00 01` consist exclusively of bytes `<= 1`, any
    /// byte `> 1` at `i + 2` rules out a start code beginning at `i`, `i + 1`,
    /// or `i + 2`.
    private static func scanAnnexBNALRanges(
        base: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        maxCount: Int,
        visit: (Int, Int) -> Void
    ) {
        guard maxCount > 0, end - start >= 4 else { return }
        var emitted = 0
        var nalStart = -1
        var i = start

        while i + 2 < end {
            let b2 = base[i + 2]
            if b2 > 1 {
                i += 3
                continue
            }
            var startCodeLen = 0
            if base[i] == 0x00 && base[i + 1] == 0x00 {
                if b2 == 0x01 {
                    startCodeLen = 3
                } else if b2 == 0x00 && i + 3 < end && base[i + 3] == 0x01 {
                    startCodeLen = 4
                }
            }
            if startCodeLen > 0 {
                if nalStart >= 0 && nalStart < i {
                    visit(nalStart, i - nalStart)
                    emitted += 1
                    if emitted >= maxCount { return }
                }
                i += startCodeLen
                nalStart = i
            } else {
                i += 1
            }
        }

        if nalStart >= 0 && nalStart < end && emitted < maxCount {
            visit(nalStart, end - nalStart)
        }
    }
}
