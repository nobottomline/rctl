import CoreImage
import UIKit

/// Crisp QR codes for pairing data: medium error correction, whole-pixel
/// modules scaled without interpolation, on a white plate with a quiet zone
/// so scanners read it in dark mode too.
enum QRCodeRenderer {
    /// Modules of white border around the code (the QR specification's quiet zone).
    static let quietZoneModules = 4

    /// Wraps the shared `CIContext` so both Xcode 16 (where `CIContext` is not
    /// yet marked `Sendable`) and newer SDKs compile cleanly under Swift 6
    /// strict concurrency with `-warnings-as-errors`. `CIContext` is immutable
    /// and thread-safe per Apple documentation.
    private struct ContextBox: @unchecked Sendable {
        let value: CIContext
    }

    /// Shared Core Image context; recreating a Metal-backed CIContext per QR
    /// render allocates GPU queues and shader pipelines on every call.
    private static let contextBox = ContextBox(
        value: CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
        ])
    )
    private static let whiteColor = UIColor.white.cgColor

    /// An image at most `side` points wide, or nil when the payload does not
    /// fit a QR code.
    @MainActor
    static func image(for payload: Data, side: CGFloat, scale: CGFloat = UIScreen.main.scale) -> UIImage? {
        guard let modules = moduleImage(for: payload) else { return nil }
        let count = modules.width + quietZoneModules * 2
        // Whole device pixels per module keep every edge sharp.
        let pixelsPerModule = max(1, Int(floor(side * scale / CGFloat(count))))
        let pixelSide = pixelsPerModule * count
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        format.preferredRange = .standard
        let pointSide = CGFloat(pixelSide) / scale
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: pointSide, height: pointSide), format: format)
        return renderer.image { context in
            let cg = context.cgContext
            cg.setFillColor(whiteColor)
            cg.fill(CGRect(x: 0, y: 0, width: pointSide, height: pointSide))
            cg.interpolationQuality = .none
            let inset = CGFloat(pixelsPerModule * quietZoneModules) / scale
            let codeSide = CGFloat(pixelsPerModule * modules.width) / scale
            // Core Graphics draws images bottom-up; flip so the code is not mirrored.
            cg.translateBy(x: 0, y: pointSide)
            cg.scaleBy(x: 1, y: -1)
            cg.draw(modules, in: CGRect(x: inset, y: inset, width: codeSide, height: codeSide))
        }
    }

    /// One pixel per module, black on white, without the generator's own margin.
    static func moduleImage(for payload: Data) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(payload, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        // The generator adds a one-module margin; the plate draws a full quiet zone instead.
        let cropped = output.cropped(to: output.extent.insetBy(dx: 1, dy: 1))
        return contextBox.value.createCGImage(cropped, from: cropped.extent)
    }
}
