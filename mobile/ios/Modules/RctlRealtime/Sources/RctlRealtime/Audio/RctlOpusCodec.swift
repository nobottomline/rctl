import AVFoundation
import Foundation

/// The Opus framing the device and the browser client use on every audio
/// DataChannel: 48 kHz, one 20 ms packet (960 frames) per message.
public enum RctlOpus {
    public static let sampleRate: Double = 48_000
    public static let framesPerPacket = 960
    /// RFC 6716 upper bound for one packet.
    public static let maximumPacketBytes = 1_275
    /// The bitrate Talk encodes at, matching the browser client.
    public static let talkBitRate = 24_000

    static func compressedFormat(channels: Int) -> AVAudioFormat? {
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        return AVAudioFormat(streamDescription: &description)
    }

    /// Deinterleaved Float32 at 48 kHz, the format both pipelines work in.
    static func pcmFormat(channels: Int) -> AVAudioFormat? {
        AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))
    }
}

public enum RctlOpusError: Error, Equatable, Sendable {
    case unsupportedChannelCount(Int)
    case codecUnavailable
    case invalidPacket
    case conversionFailed(Int32)
    case invalidFrame
}

/// Decodes one Opus stream with AudioToolbox's built-in codec. Not
/// thread-safe: the owning pipeline confines each instance to its serial
/// queue. The first packet after creation yields fewer than 960 frames
/// (codec pre-roll); later packets yield a full 20 ms.
public final class RctlOpusDecoder {
    public let channels: Int
    public let outputFormat: AVAudioFormat
    private let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let input: AVAudioCompressedBuffer
    private let scratchOutput: AVAudioPCMBuffer

    public init(channels: Int) throws {
        guard (1...2).contains(channels) else { throw RctlOpusError.unsupportedChannelCount(channels) }
        guard let inputFormat = RctlOpus.compressedFormat(channels: channels),
              let outputFormat = RctlOpus.pcmFormat(channels: channels),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
              let scratchOutput = AVAudioPCMBuffer(
                  pcmFormat: outputFormat,
                  frameCapacity: AVAudioFrameCount(RctlOpus.framesPerPacket * 2)
              ) else {
            throw RctlOpusError.codecUnavailable
        }
        self.channels = channels
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.converter = converter
        self.scratchOutput = scratchOutput
        input = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1,
                                        maximumPacketSize: RctlOpus.maximumPacketBytes)
    }

    /// Returns the decoded PCM, or nil while the codec is still priming.
    public func decode(_ packet: Data) throws -> AVAudioPCMBuffer? {
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat,
                                            frameCapacity: AVAudioFrameCount(RctlOpus.framesPerPacket * 2)) else {
            throw RctlOpusError.codecUnavailable
        }
        return try packet.withUnsafeBytes { raw in
            try decode(raw, into: output)
        }
    }

    /// Decodes directly into this decoder's reusable scratch buffer, avoiding a
    /// per-packet `AVAudioPCMBuffer` allocation. The returned buffer is only
    /// valid until the next decode call on this instance.
    func decodeIntoScratch(_ packet: UnsafeRawBufferPointer) throws -> AVAudioPCMBuffer? {
        try decode(packet, into: scratchOutput)
    }

    private func decode(_ packet: UnsafeRawBufferPointer, into output: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        let count = packet.count
        guard count > 0, count <= RctlOpus.maximumPacketBytes, let base = packet.baseAddress else {
            throw RctlOpusError.invalidPacket
        }
        input.data.copyMemory(from: base, byteCount: count)
        input.byteLength = UInt32(count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(count)
        )
        output.frameLength = 0
        var supplied = false
        var error: NSError?
        let input = input
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return input
        }
        if status == .error {
            throw RctlOpusError.conversionFailed(Int32(truncatingIfNeeded: error?.code ?? -1))
        }
        return output.frameLength > 0 ? output : nil
    }
}

/// Encodes mono 48 kHz Float32 into Opus packets, one per 960-frame input.
/// Not thread-safe; confined to the Talk pipeline's queue.
public final class RctlOpusEncoder {
    public let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let output: AVAudioCompressedBuffer
    private let frame: AVAudioPCMBuffer

    public init(bitRate: Int = RctlOpus.talkBitRate) throws {
        guard let inputFormat = RctlOpus.pcmFormat(channels: 1),
              let outputFormat = RctlOpus.compressedFormat(channels: 1),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
              let frame = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                           frameCapacity: AVAudioFrameCount(RctlOpus.framesPerPacket)) else {
            throw RctlOpusError.codecUnavailable
        }
        // Applied only when the codec lists it; otherwise its default stays.
        if converter.availableEncodeBitRates?.contains(NSNumber(value: bitRate)) ?? false {
            converter.bitRate = bitRate
        }
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.converter = converter
        self.frame = frame
        let maximum = max(converter.maximumOutputPacketSize, RctlOpus.maximumPacketBytes)
        output = AVAudioCompressedBuffer(format: outputFormat, packetCapacity: 1, maximumPacketSize: maximum)
    }

    /// Encodes exactly one 20 ms frame. Returns nil while the codec buffers
    /// its look-ahead and has no complete packet yet.
    public func encode(_ samples: UnsafeBufferPointer<Float>) throws -> Data? {
        guard samples.count == RctlOpus.framesPerPacket, let base = samples.baseAddress,
              let channel = frame.floatChannelData?[0] else { throw RctlOpusError.invalidFrame }
        channel.update(from: base, count: samples.count)
        frame.frameLength = AVAudioFrameCount(samples.count)
        output.byteLength = 0
        output.packetCount = 0
        var supplied = false
        var error: NSError?
        let frame = frame
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return frame
        }
        if status == .error {
            throw RctlOpusError.conversionFailed(Int32(truncatingIfNeeded: error?.code ?? -1))
        }
        guard output.packetCount > 0 else { return nil }
        let length: Int
        let offset: Int
        if let description = output.packetDescriptions?.pointee {
            length = Int(description.mDataByteSize)
            offset = Int(description.mStartOffset)
        } else {
            length = Int(output.byteLength)
            offset = 0
        }
        guard length > 0, length <= RctlOpus.maximumPacketBytes, offset >= 0,
              offset + length <= Int(output.byteLength) else { return nil }
        return Data(bytes: output.data.advanced(by: offset), count: length)
    }
}
