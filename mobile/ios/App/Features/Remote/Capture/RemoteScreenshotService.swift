import Foundation
import RctlRealtime
import UIKit

protocol RemoteScreenshotServicing: Sendable {
    func captureFullResolutionPNG() async throws -> Data
}

final class LiveRemoteScreenshotService: RemoteScreenshotServicing {
    private let http: LocalDeviceHTTP

    init(http: LocalDeviceHTTP) {
        self.http = http
    }

    func captureFullResolutionPNG() async throws -> Data {
        try await http.captureScreenshot()
    }
}

/// `screen.snapshot` over the relay: the same full-resolution PNG, streamed
/// on the screen peer's transfer channel within the LAN size bound.
final class RelayRemoteScreenshotService: RemoteScreenshotServicing {
    private let transfers: ControllerTransferClient

    init(transfers: ControllerTransferClient) {
        self.transfers = transfers
    }

    func captureFullResolutionPNG() async throws -> Data {
        try await RelayRemoteTransfers.data(.screenSnapshot, transfers: transfers,
                                            maximumBytes: ControllerTransferBounds.screenshotBytes)
    }
}

final class DemoRemoteScreenshotService: RemoteScreenshotServicing {
    func captureFullResolutionPNG() async throws -> Data {
        await MainActor.run {
            let size = CGSize(width: 1080, height: 1440)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                let cg = ctx.cgContext
                let colors = [
                    UIColor(red: 0.16, green: 0.14, blue: 0.12, alpha: 1).cgColor,
                    UIColor(red: 0.09, green: 0.09, blue: 0.10, alpha: 1).cgColor,
                ] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                    cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
                }
                UIColor(white: 1, alpha: 0.08).setFill()
                let cols = 4
                let side: CGFloat = 132
                let gapX = (size.width - CGFloat(cols) * side) / CGFloat(cols + 1)
                for row in 0..<5 {
                    for col in 0..<cols {
                        let rect = CGRect(
                            x: gapX + CGFloat(col) * (side + gapX),
                            y: 160 + CGFloat(row) * (side + 88),
                            width: side,
                            height: side
                        )
                        UIBezierPath(roundedRect: rect, cornerRadius: 30).fill()
                    }
                }
            }
            return image.pngData() ?? Data()
        }
    }
}

/// Rotates raw native-portrait framebuffer PNGs using the device's reported
/// `UIInterfaceOrientation` (from the `state` DataChannel) so landscape screens
/// preview and save upright, matching `web/src/lib/engine.ts:orientedBlob`.
enum RemoteScreenshotOrientation {
    /// Clockwise rotation in degrees matching `ORIENT_DEG` and `RctlMetalVideoRenderer`.
    static func rotationDegrees(forDeviceOrientation orientation: Int) -> Int {
        switch orientation {
        case 1: 0
        case 2: 180
        case 3: 270
        case 4: 90
        default: 0
        }
    }

    static func orientPNGData(
        _ data: Data,
        deviceOrientation: Int
    ) throws -> (image: UIImage, pngData: Data, width: Int, height: Int) {
        try RemoteImageLimits.validate(data)
        guard let decoded = UIImage(data: data), let cgImage = decoded.cgImage else {
            throw DeviceScreenshotError.invalidPNGData
        }
        let degrees = rotationDegrees(forDeviceOrientation: deviceOrientation)
        let sw = cgImage.width
        let sh = cgImage.height
        guard degrees != 0 else {
            return (decoded, data, sw, sh)
        }

        let swapsAxes = degrees == 90 || degrees == 270
        let targetWidth = swapsAxes ? sh : sw
        let targetHeight = swapsAxes ? sw : sh
        let radians: CGFloat = switch degrees {
        case 90: .pi / 2
        case 180: .pi
        case 270: -.pi / 2
        default: 0
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let rotated = UIGraphicsImageRenderer(
            size: CGSize(width: targetWidth, height: targetHeight),
            format: format
        ).image { context in
            let cg = context.cgContext
            cg.translateBy(x: CGFloat(targetWidth) / 2, y: CGFloat(targetHeight) / 2)
            cg.rotate(by: radians)
            UIImage(cgImage: cgImage).draw(
                in: CGRect(x: -CGFloat(sw) / 2, y: -CGFloat(sh) / 2, width: CGFloat(sw), height: CGFloat(sh))
            )
        }

        guard let encoded = rotated.pngData() else {
            throw DeviceScreenshotError.invalidPNGData
        }
        return (rotated, encoded, targetWidth, targetHeight)
    }
}

/// Result of taking a screenshot via LAN full-res PNG or decoded-frame fallback.
enum RemoteScreenshotOutcome: Sendable {
    case fullResolution(payload: CapturedImagePayload, image: UIImage)
    case streamFrame(payload: CapturedImagePayload, image: UIImage, fellBackFromFullRes: Bool)
}

enum RemoteScreenshotCaptureError: LocalizedError, Equatable, Sendable {
    case unavailable(RemoteFeatureBlock)
    case noDecodedFrame
    case fullResolutionFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(block):
            return block.message
        case .noDecodedFrame:
            return "No video frame is available to capture yet."
        case let .fullResolutionFailed(message):
            return message
        }
    }
}

/// Orchestrates screenshot capture respecting `.screenshotFull` and `.screenshotFrame`:
/// - `.screenshotFull` available (LAN `/v1/screenshot`, or `screen.snapshot`
///   on the relay's transfer channel): full resolution first, rotated upright
///   with `deviceOrientation`; on failure it falls back to the latest decoded
///   frame when `.screenshotFrame` is available.
/// - Otherwise (an older relay device): the latest decoded frame directly.
@MainActor
final class RemoteScreenshotCapturer {
    private let services: RemoteDeviceServices
    private let screenshotService: (any RemoteScreenshotServicing)?
    private let deviceOrientation: () -> Int
    private let captureDecodedFrame: () async -> UIImage?

    init(
        services: RemoteDeviceServices,
        screenshotService: (any RemoteScreenshotServicing)?,
        deviceOrientation: @escaping () -> Int,
        captureDecodedFrame: @escaping () async -> UIImage?
    ) {
        self.services = services
        self.screenshotService = screenshotService
        self.deviceOrientation = deviceOrientation
        self.captureDecodedFrame = captureDecodedFrame
    }

    func capture() async throws -> RemoteScreenshotOutcome {
        let fullAvailability = services.availability(of: .screenshotFull)
        let frameAvailability = services.availability(of: .screenshotFrame)

        if fullAvailability.isAvailable, let screenshotService {
            do {
                let rawPNG = try await screenshotService.captureFullResolutionPNG()
                try Task.checkCancellation()
                let orientation = deviceOrientation()
                let oriented = try await Task.detached(priority: .userInitiated) {
                    try RemoteScreenshotOrientation.orientPNGData(rawPNG, deviceOrientation: orientation)
                }.value
                try Task.checkCancellation()
                let payload = CapturedImagePayload(
                    title: "Screenshot",
                    subtitle: "Full resolution",
                    imageData: oriented.pngData,
                    filenamePrefix: "rctl-screenshot",
                    fileExtension: "png",
                    notice: nil,
                    pixelWidth: oriented.width,
                    pixelHeight: oriented.height
                )
                return .fullResolution(payload: payload, image: oriented.image)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to the latest decoded video frame when available.
                if frameAvailability.isAvailable,
                   let fallback = try await captureStreamFrame(fellBackFromFullRes: true) {
                    return fallback
                }
                throw RemoteScreenshotCaptureError.fullResolutionFailed(error.localizedDescription)
            }
        }

        if frameAvailability.isAvailable {
            guard let frame = try await captureStreamFrame(fellBackFromFullRes: false) else {
                throw RemoteScreenshotCaptureError.noDecodedFrame
            }
            return frame
        }

        let block = services.availability(of: RemoteTool.screenshot).block ?? frameAvailability.block ?? fullAvailability.block ?? .notConnected
        throw RemoteScreenshotCaptureError.unavailable(block)
    }

    private func captureStreamFrame(fellBackFromFullRes: Bool) async throws -> RemoteScreenshotOutcome? {
        guard let frameImage = await captureDecodedFrame() else { return nil }
        try Task.checkCancellation()
        guard let pngData = await Task.detached(priority: .userInitiated, operation: {
            frameImage.pngData()
        }).value else { return nil }
        try Task.checkCancellation()
        let width = frameImage.cgImage?.width ?? Int(frameImage.size.width * frameImage.scale)
        let height = frameImage.cgImage?.height ?? Int(frameImage.size.height * frameImage.scale)
        let notice = fellBackFromFullRes
            ? "Full-resolution capture failed. Showing the current video frame."
            : "Captured from the live video stream."
        let payload = CapturedImagePayload(
            title: "Screenshot",
            subtitle: "Stream frame",
            imageData: pngData,
            filenamePrefix: "rctl-screenshot",
            fileExtension: "png",
            notice: notice,
            pixelWidth: width,
            pixelHeight: height
        )
        return .streamFrame(payload: payload, image: frameImage, fellBackFromFullRes: fellBackFromFullRes)
    }
}
