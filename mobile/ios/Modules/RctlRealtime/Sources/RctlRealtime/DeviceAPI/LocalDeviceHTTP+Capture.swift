import Foundation

/// Validation errors for device clipboard requests.
public enum DeviceClipboardError: LocalizedError, Equatable, Sendable {
    case emptyText
    case containsNullCharacter
    case tooLarge(limitBytes: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyText:
            return "Enter text before sending it to the device."
        case .containsNullCharacter:
            return "Clipboard text cannot include null characters."
        case let .tooLarge(limitBytes):
            let kb = max(1, limitBytes / 1024)
            return "Clipboard text is limited to \(kb) KB."
        }
    }
}

/// Validation errors for full-resolution screenshot capture.
public enum DeviceScreenshotError: LocalizedError, Equatable, Sendable {
    case invalidPNGData

    public var errorDescription: String? {
        switch self {
        case .invalidPNGData:
            return "The device did not return a valid PNG screenshot."
        }
    }
}

/// Stream encoder preset matching the browser client (`web/src/components/DeviceControls.tsx`).
public struct DeviceQualityPreset: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let scale: Double
    public let fps: Int
    public let bitrate: Int

    public init(id: String, title: String, subtitle: String, scale: Double, fps: Int, bitrate: Int) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.scale = scale
        self.fps = fps
        self.bitrate = bitrate
    }

    public static let smooth = DeviceQualityPreset(
        id: "smooth",
        title: "Smooth",
        subtitle: "60 fps · 5 Mbps · 50% scale",
        scale: 0.5,
        fps: 60,
        bitrate: 5_000_000
    )

    public static let balanced = DeviceQualityPreset(
        id: "balanced",
        title: "Balanced",
        subtitle: "30 fps · 2.5 Mbps · 50% scale",
        scale: 0.5,
        fps: 30,
        bitrate: 2_500_000
    )

    public static let saver = DeviceQualityPreset(
        id: "saver",
        title: "Saver",
        subtitle: "24 fps · 1.2 Mbps · 40% scale",
        scale: 0.4,
        fps: 24,
        bitrate: 1_200_000
    )

    public static let all: [DeviceQualityPreset] = [.smooth, .balanced, .saver]
}

/// Validated `/config` parameters for the device's shared H.264 screen encoder.
public struct DeviceQualityConfig: Equatable, Sendable {
    public static let scaleRange: ClosedRange<Double> = 0.1...1.0
    public static let fpsRange: ClosedRange<Int> = 5...60
    public static let bitrateRange: ClosedRange<Int> = 300_000...25_000_000

    public let scale: Double
    public let fps: Int
    public let bitrate: Int

    public init(scale: Double, fps: Int, bitrate: Int) {
        let finiteScale = scale.isFinite ? scale : 0.5
        self.scale = min(max(finiteScale, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
        self.fps = min(max(fps, Self.fpsRange.lowerBound), Self.fpsRange.upperBound)
        self.bitrate = min(max(bitrate, Self.bitrateRange.lowerBound), Self.bitrateRange.upperBound)
    }

    public init(preset: DeviceQualityPreset) {
        self.init(scale: preset.scale, fps: preset.fps, bitrate: preset.bitrate)
    }

    public var matchingPreset: DeviceQualityPreset? {
        DeviceQualityPreset.all.first {
            abs($0.scale - scale) < 0.005 && $0.fps == fps && $0.bitrate == bitrate
        }
    }
}

public extension LocalDeviceHTTP {
    static let maximumScreenshotBytes = 64 * 1024 * 1024
    static let maximumClipboardSendBytes = 64 * 1024
    static let maximumClipboardReceiveBytes = 256 * 1024

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Captures a full-resolution lossless PNG from `/v1/screenshot`.
    func captureScreenshot() async throws -> Data {
        let request = LocalDeviceRequest(
            .get,
            "/v1/screenshot",
            responseLimit: Self.maximumScreenshotBytes,
            timeout: 15
        )
        let png = try await data(request)
        guard Self.isValidPNG(png) else {
            throw DeviceScreenshotError.invalidPNGData
        }
        return png
    }

    /// Reads the controlled device's plain-text clipboard (`GET /v1/clipboard`).
    func clipboardText() async throws -> String {
        struct WireClipboard: Decodable {
            let text: String
        }
        let request = LocalDeviceRequest(
            .get,
            "/v1/clipboard",
            responseLimit: Self.maximumClipboardReceiveBytes,
            timeout: 10
        )
        let reply = try await json(WireClipboard.self, request)
        return reply.text
    }

    /// Writes plain UTF-8 text to the controlled device's clipboard (`POST /v1/clipboard`).
    /// Rejects empty strings, NUL bytes (which truncate C-string IPC), and payloads above 64 KiB.
    func setClipboardText(_ text: String) async throws {
        let payload = try Self.validateClipboardText(text)
        let request = LocalDeviceRequest(
            .post,
            "/v1/clipboard",
            body: payload,
            contentType: "text/plain; charset=utf-8",
            responseLimit: 16 * 1024,
            timeout: 10
        )
        try await perform(request)
    }

    /// Applies an encode quality profile to the device's shared screen encoder (`GET /config`).
    func applyQuality(_ config: DeviceQualityConfig) async throws {
        let scaleText = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), config.scale)
        let request = LocalDeviceRequest(
            .get,
            "/config",
            query: [
                ("scale", scaleText),
                ("fps", String(config.fps)),
                ("bitrate", String(config.bitrate)),
            ],
            responseLimit: 16 * 1024,
            timeout: 10
        )
        try await perform(request)
    }

    static func validateClipboardText(_ text: String) throws -> Data {
        guard !text.isEmpty else { throw DeviceClipboardError.emptyText }
        if text.unicodeScalars.contains(where: { $0.value == 0 }) {
            throw DeviceClipboardError.containsNullCharacter
        }
        let data = Data(text.utf8)
        guard data.count <= maximumClipboardSendBytes else {
            throw DeviceClipboardError.tooLarge(limitBytes: maximumClipboardSendBytes)
        }
        return data
    }

    static func isValidPNG(_ data: Data) -> Bool {
        guard data.count >= pngSignature.count else { return false }
        return data.prefix(pngSignature.count).elementsEqual(pngSignature)
    }
}
