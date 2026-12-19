import CoreMedia
import CoreVideo
import Foundation
import RctlRealtime
import UIKit
import VideoToolbox

protocol RemoteCameraServicing: Sendable {
    /// `setLive` starts and stops the device camera (LAN HTTP). False over
    /// the relay, where the camera track itself is the lease and watching
    /// is a session media switch.
    var startsLiveCapture: Bool { get }
    /// The recording is exported as this controller's own (`capture.download`
    /// over the relay), so a status without a device path is still
    /// downloadable. False on LAN, which downloads by path.
    var exportsRecordingByOwnership: Bool { get }
    func status(renewLease: Bool) async throws -> DeviceCameraStatus
    func setLive(enabled: Bool, position: DeviceCameraPosition, fps: Int, bitrate: Int) async throws -> DeviceCameraStatus
    func setRecording(_ enabled: Bool) async throws -> DeviceCameraStatus
    func discardRecording() async throws -> DeviceCameraStatus
    func captureStill(position: DeviceCameraPosition) async throws -> Data
    func downloadRecording(
        remotePath: String,
        to destination: URL,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64
}

extension RemoteCameraServicing {
    var startsLiveCapture: Bool { true }
    var exportsRecordingByOwnership: Bool { false }
}

/// Live LAN camera client backed by `LocalDeviceHTTP`.
final class LiveRemoteCameraService: RemoteCameraServicing {
    private let http: LocalDeviceHTTP

    init(http: LocalDeviceHTTP) {
        self.http = http
    }

    func status(renewLease: Bool) async throws -> DeviceCameraStatus {
        try await http.cameraStatus(renewLease: renewLease)
    }

    func setLive(enabled: Bool, position: DeviceCameraPosition, fps: Int, bitrate: Int) async throws -> DeviceCameraStatus {
        try await http.setCameraLive(enabled: enabled, position: position, fps: fps, bitrate: bitrate)
    }

    func setRecording(_ enabled: Bool) async throws -> DeviceCameraStatus {
        try await http.setCameraRecording(enabled)
    }

    func discardRecording() async throws -> DeviceCameraStatus {
        try await http.discardCameraRecording()
    }

    func captureStill(position: DeviceCameraPosition) async throws -> Data {
        try await http.captureCameraStill(position: position)
    }

    func downloadRecording(
        remotePath: String,
        to destination: URL,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64 {
        try await http.downloadCameraRecording(remotePath: remotePath, to: destination, progress: progress)
    }
}

/// In-memory camera fake for Debug demo mode (`--rctl-remote-demo`).
/// Generates synthetic JPEG stills and a small valid synthetic MPEG-TS H.264
/// stream on download so the full UI and remux pipeline work offline.
actor DemoRemoteCameraService: RemoteCameraServicing {
    private static let demoRecordPath = "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts"

    private var enabled: Bool
    private var position: DeviceCameraPosition = .back
    private var generation: UInt64 = 1
    private var recording = false
    private var recordingStartedAt: Date?
    private var lastRecordBytes: UInt64
    private var lastRecordMs: UInt64

    init(initiallyLive: Bool = false, hasExistingRecording: Bool = true) {
        self.enabled = initiallyLive
        self.lastRecordBytes = hasExistingRecording ? 184_320 : 0
        self.lastRecordMs = hasExistingRecording ? 8_000 : 0
    }

    func status(renewLease: Bool) async throws -> DeviceCameraStatus {
        currentStatus()
    }

    func setLive(enabled: Bool, position: DeviceCameraPosition, fps: Int, bitrate: Int) async throws -> DeviceCameraStatus {
        self.enabled = enabled
        self.position = position
        self.generation += 1
        if !enabled, recording {
            stopRecordingState()
        }
        return currentStatus()
    }

    func setRecording(_ on: Bool) async throws -> DeviceCameraStatus {
        if on {
            guard enabled else { throw DeviceCameraError.liveCameraRequiredForRecording }
            recording = true
            recordingStartedAt = Date()
            lastRecordBytes = 0
            lastRecordMs = 0
        } else if recording {
            stopRecordingState()
        }
        return currentStatus()
    }

    func discardRecording() async throws -> DeviceCameraStatus {
        recording = false
        recordingStartedAt = nil
        lastRecordBytes = 0
        lastRecordMs = 0
        return currentStatus()
    }

    func captureStill(position: DeviceCameraPosition) async throws -> Data {
        guard !enabled else { throw DeviceCameraError.liveCameraActiveForStill }
        return await MainActor.run {
            Self.makeDemoStillJPEG(position: position)
        }
    }

    func downloadRecording(
        remotePath: String,
        to destination: URL,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64 {
        let tsData = Self.makeDemoMpegTsData()
        try tsData.write(to: destination, options: .atomic)
        let total = Int64(tsData.count)
        progress?(total, total)
        return total
    }

    private func stopRecordingState() {
        let elapsedMs = currentRecordingMilliseconds()
        recording = false
        recordingStartedAt = nil
        lastRecordMs = max(1_000, elapsedMs)
        lastRecordBytes = max(24_576, (lastRecordMs / 1000) * 18_432)
    }

    private func currentRecordingMilliseconds() -> UInt64 {
        guard recording, let start = recordingStartedAt else { return lastRecordMs }
        return UInt64(max(0, Date().timeIntervalSince(start) * 1000))
    }

    private func currentStatus() -> DeviceCameraStatus {
        let recMs = currentRecordingMilliseconds()
        let recBytes = recording ? max(18_432, (recMs / 1000) * 18_432) : lastRecordBytes
        return DeviceCameraStatus(
            enabled: enabled,
            state: enabled ? .live : .off,
            position: position,
            generation: generation,
            fps: 10,
            bitrate: 1_500_000,
            owner: enabled ? "com.example.demo" : nil,
            frames: enabled ? 120 : 0,
            bytes: enabled ? 1_240_000 : 0,
            lastFrameMilliseconds: enabled ? 16 : 0,
            recording: recording,
            recordBytes: recBytes,
            recordMilliseconds: recMs,
            recordPath: (recording || recBytes > 0) ? Self.demoRecordPath : nil
        )
    }

    @MainActor
    private static func makeDemoStillJPEG(position: DeviceCameraPosition) -> Data {
        let size = CGSize(width: 960, height: 720)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let colors: [CGColor] = position == .front
                ? [UIColor(red: 0.14, green: 0.22, blue: 0.28, alpha: 1).cgColor,
                   UIColor(red: 0.08, green: 0.10, blue: 0.12, alpha: 1).cgColor]
                : [UIColor(red: 0.24, green: 0.18, blue: 0.12, alpha: 1).cgColor,
                   UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            UIColor(white: 1, alpha: 0.16).setStroke()
            let frameRect = CGRect(x: 48, y: 48, width: size.width - 96, height: size.height - 96)
            let path = UIBezierPath(roundedRect: frameRect, cornerRadius: 24)
            path.lineWidth = 3
            path.stroke()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 32, weight: .semibold),
                .foregroundColor: UIColor(white: 1, alpha: 0.85),
            ]
            let text = "\(position.displayName) camera preview"
            let textSize = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2), withAttributes: attrs)
        }
        return image.jpegData(compressionQuality: 0.88) ?? Data([0xFF, 0xD8, 0xFF, 0xD9])
    }

    private static func makeDemoMpegTsData() -> Data {
        // Encode 4 synthetic 64x64 H.264 frames with VideoToolbox and wrap in minimal TS packets.
        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var frames: [(annexB: Data, keyframe: Bool, ptsUs: UInt64)] = []
        }
        let collector = Collector()
        let callback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
            guard status == noErr, let refcon, let sampleBuffer else { return }
            let collector = Unmanaged<Collector>.fromOpaque(refcon).takeUnretainedValue()
            var annexB = Data()
            let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
            let isKey: Bool = {
                guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
                      CFArrayGetCount(attachments) > 0 else { return true }
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
                let notSync = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
                return notSync == nil || unsafeBitCast(notSync, to: CFBoolean.self) == kCFBooleanFalse
            }()
            if isKey, let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<count {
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
            if let buf = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var totalLen = 0
                var dataPtr: UnsafeMutablePointer<CChar>?
                if CMBlockBufferGetDataPointer(
                    buf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr
                ) == noErr, let dataPtr {
                    var offset = 0
                    while offset + 4 <= totalLen {
                        var beLen: UInt32 = 0
                        memcpy(&beLen, dataPtr + offset, 4)
                        let nalLen = Int(UInt32(bigEndian: beLen))
                        offset += 4
                        guard nalLen > 0, offset + nalLen <= totalLen else { break }
                        annexB.append(contentsOf: startCode)
                        dataPtr.withMemoryRebound(to: UInt8.self, capacity: totalLen) { u8 in
                            annexB.append(u8 + offset, count: nalLen)
                        }
                        offset += nalLen
                    }
                }
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let ptsUs = UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000.0))
            collector.lock.lock()
            collector.frames.append((annexB, isKey, ptsUs))
            collector.lock.unlock()
        }

        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: 64, height: 64, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: callback, refcon: Unmanaged.passUnretained(collector).toOpaque(),
            compressionSessionOut: &session
        ) == noErr, let session else {
            return Data()
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        for idx in 0..<4 {
            var pb: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pb) == kCVReturnSuccess,
                  let pb else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                memset(base, Int32(40 + idx * 35), CVPixelBufferGetBytesPerRow(pb) * 64)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let props: CFDictionary? = idx == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue(idx), timescale: 10),
                duration: CMTime(value: 1, timescale: 10), frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil
            )
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)

        collector.lock.lock()
        let encodedFrames = collector.frames
        collector.lock.unlock()

        var out = Data()
        out.append(makePAT())
        out.append(makePMT())
        var cc: UInt8 = 0
        for frame in encodedFrames {
            let pts90k = (frame.ptsUs * 90) / 1000
            var pes = Data([0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x80, 0x80, 0x05])
            pes.append(contentsOf: [
                UInt8(0x20 | (((pts90k >> 30) & 7) << 1) | 1),
                UInt8((pts90k >> 22) & 0xFF),
                UInt8((((pts90k >> 15) & 0x7F) << 1) | 1),
                UInt8((pts90k >> 7) & 0xFF),
                UInt8(((pts90k & 0x7F) << 1) | 1),
            ])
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
                    pkt[3] = 0x10 | (cc & 0x0F); cc &+= 1
                    pes.copyBytes(to: &pkt[4], from: off..<(off + 184))
                    off += 184
                } else {
                    let af = 184 - rem
                    pkt[3] = 0x30 | (cc & 0x0F); cc &+= 1
                    pkt[4] = UInt8(af - 1)
                    if af > 1 { pkt[5] = 0x00 }
                    pes.copyBytes(to: &pkt[4 + af], from: off..<(off + rem))
                    off += rem
                }
                first = false
                out.append(contentsOf: pkt)
            }
        }
        return out
    }

    private static func makePAT() -> Data {
        var pkt = [UInt8](repeating: 0xFF, count: 188)
        pkt[0] = 0x47; pkt[1] = 0x40; pkt[2] = 0x00; pkt[3] = 0x10; pkt[4] = 0x00
        let pat: [UInt8] = [0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xE1, 0x00, 0, 0, 0, 0]
        for (i, b) in pat.enumerated() { pkt[5 + i] = b }
        return Data(pkt)
    }

    private static func makePMT() -> Data {
        var pkt = [UInt8](repeating: 0xFF, count: 188)
        pkt[0] = 0x47; pkt[1] = 0x41; pkt[2] = 0x00; pkt[3] = 0x10; pkt[4] = 0x00
        let pmt: [UInt8] = [0x02, 0xB0, 0x12, 0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x01, 0xF0, 0x00, 0x1B, 0xE1, 0x01, 0xF0, 0x00, 0, 0, 0, 0]
        for (i, b) in pmt.enumerated() { pkt[5 + i] = b }
        return Data(pkt)
    }
}
