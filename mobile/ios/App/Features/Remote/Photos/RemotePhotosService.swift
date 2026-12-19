import CoreGraphics
import Foundation
import ImageIO
import RctlRealtime

enum RemotePhotosError: LocalizedError, Equatable, Sendable {
    case unavailable(RemoteFeatureBlock)
    case assetNotFound
    case notDeletable
    case previewTooLarge(Int64)
    case previewUnavailable
    case photoLibraryDenied
    case device(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(block):
            block.message
        case .assetNotFound:
            "This item is no longer available on the device."
        case .notDeletable:
            "This item cannot be deleted from Photos."
        case let .previewTooLarge(bytes):
            "Download the \(RemoteFormatters.byteCount(bytes)) original to view it without exhausting memory."
        case .previewUnavailable:
            "Preview is unavailable for this item."
        case .photoLibraryDenied:
            "Photos access is off. Allow adding photos in Settings to save items."
        case let .device(message):
            message
        }
    }
}

protocol RemotePhotosService: Sendable {
    func listMedia(
        filter: DeviceMediaFilter,
        query: String,
        cursor: Int,
        limit: Int,
        refresh: Bool
    ) async throws -> DeviceMediaPage

    func thumbnailData(id: String) async throws -> Data
    func previewData(id: String) async throws -> Data

    @discardableResult
    func downloadOriginal(
        asset: DeviceMediaAsset,
        motionResource: Bool,
        to destination: URL,
        maxBytes: Int,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64

    func deleteAsset(id: String) async throws
}

/// Live LAN implementation backed by `RemoteDeviceServices.http(for:)`.
/// Fails closed without issuing any request when `.photos` or `.photosDelete`
/// is unavailable (including relay sessions).
final class LiveRemotePhotosService: RemotePhotosService, @unchecked Sendable {
    private let services: RemoteDeviceServices

    init(services: RemoteDeviceServices) {
        self.services = services
    }

    func listMedia(
        filter: DeviceMediaFilter,
        query: String,
        cursor: Int,
        limit: Int,
        refresh: Bool
    ) async throws -> DeviceMediaPage {
        let http = try await resolveHTTP(for: .photos)
        return try await http.listMedia(filter: filter, query: query, cursor: cursor, limit: limit, refresh: refresh)
    }

    func thumbnailData(id: String) async throws -> Data {
        let http = try await resolveHTTP(for: .photos)
        return try await http.mediaThumbnailData(id: id)
    }

    func previewData(id: String) async throws -> Data {
        let http = try await resolveHTTP(for: .photos)
        return try await http.mediaPreviewData(id: id)
    }

    @discardableResult
    func downloadOriginal(
        asset: DeviceMediaAsset,
        motionResource: Bool,
        to destination: URL,
        maxBytes: Int,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64 {
        let http = try await resolveHTTP(for: .photos)
        let remotePath: String
        if motionResource {
            guard let motionPath = asset.motionPath else { throw RemotePhotosError.assetNotFound }
            remotePath = motionPath
        } else {
            remotePath = asset.path
        }
        return try await http.downloadFile(at: remotePath, to: destination, maxBytes: maxBytes, progress: progress)
    }

    func deleteAsset(id: String) async throws {
        let http = try await resolveHTTP(for: .photosDelete)
        try await http.deleteMediaAsset(id: id)
    }

    private func resolveHTTP(for capability: RemoteCapability) async throws -> LocalDeviceHTTP {
        let result: Result<LocalDeviceHTTP, RemotePhotosError> = await MainActor.run {
            switch services.availability(of: capability) {
            case .available:
                if let http = services.http(for: capability) {
                    return .success(http)
                }
                return .failure(.unavailable(.localNetworkOnly))
            case let .unavailable(block):
                return .failure(.unavailable(block))
            }
        }
        return try result.get()
    }
}

/// Synthetic in-memory Photos library with procedurally drawn placeholder
/// images (no real photos). Supports filtering, search, pagination, previews,
/// downloads, and deletion.
final class DemoRemotePhotosService: RemotePhotosService, @unchecked Sendable {
    private struct Palette {
        let top: (CGFloat, CGFloat, CGFloat)
        let bottom: (CGFloat, CGFloat, CGFloat)
        let accent: (CGFloat, CGFloat, CGFloat)
    }

    private let lock = NSLock()
    private var assets: [DeviceMediaAsset]
    private var palettes: [String: Palette]

    init(itemCount: Int = 18) {
        let built = Self.makeSampleLibrary(count: itemCount)
        self.assets = built.assets
        self.palettes = built.palettes
    }

    func listMedia(
        filter: DeviceMediaFilter,
        query: String,
        cursor: Int,
        limit: Int,
        refresh: Bool
    ) async throws -> DeviceMediaPage {
        try Task.checkCancellation()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot: [DeviceMediaAsset] = lock.withLock { assets }
        let filtered = snapshot.filter { asset in
            switch filter {
            case .all: break
            case .photo: if asset.kind != .photo { return false }
            case .video: if asset.kind != .video { return false }
            }
            if !trimmed.isEmpty, !asset.name.localizedCaseInsensitiveContains(trimmed) {
                return false
            }
            return true
        }
        let start = min(max(0, cursor), filtered.count)
        let clampedLimit = min(max(1, limit), DeviceMediaLimits.maxPageSize)
        let end = min(filtered.count, start + clampedLimit)
        let pageItems = Array(filtered[start..<end])
        let next = end < filtered.count ? end : nil
        return try DeviceMediaPage(items: pageItems, total: filtered.count, next: next)
    }

    func thumbnailData(id: String) async throws -> Data {
        try Task.checkCancellation()
        return try renderPlaceholderJPEG(id: id, pixelSize: 320)
    }

    func previewData(id: String) async throws -> Data {
        try Task.checkCancellation()
        return try renderPlaceholderJPEG(id: id, pixelSize: 1_024)
    }

    @discardableResult
    func downloadOriginal(
        asset: DeviceMediaAsset,
        motionResource: Bool,
        to destination: URL,
        maxBytes: Int,
        progress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> Int64 {
        try Task.checkCancellation()
        let bytes: Data
        if asset.kind == .photo && !motionResource {
            bytes = try renderPlaceholderJPEG(id: asset.id, pixelSize: 1_200)
        } else {
            // Small synthetic payload so Share/Save-to-Files works cleanly in demo mode.
            bytes = Data(repeating: 0x00, count: 4_096)
        }
        guard bytes.count <= maxBytes else { throw LocalDeviceAPIError.responseTooLarge }
        let total = Int64(bytes.count)
        progress?(0, total)
        let manager = FileManager.default
        try? manager.removeItem(at: destination)
        guard manager.createFile(atPath: destination.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        progress?(total, total)
        return total
    }

    func deleteAsset(id: String) async throws {
        try Task.checkCancellation()
        try lock.withLock {
            guard let index = assets.firstIndex(where: { $0.id == id }) else {
                throw RemotePhotosError.assetNotFound
            }
            guard assets[index].isDeletable else {
                throw RemotePhotosError.notDeletable
            }
            assets.remove(at: index)
        }
    }

    private func renderPlaceholderJPEG(id: String, pixelSize: Int) throws -> Data {
        let pair: (asset: DeviceMediaAsset, palette: Palette) = try lock.withLock {
            guard let asset = assets.first(where: { $0.id == id }),
                  let palette = palettes[id] else {
                throw RemotePhotosError.assetNotFound
            }
            return (asset, palette)
        }
        let width: Int
        let height: Int
        if let w = pair.asset.width, let h = pair.asset.height, w > 0, h > 0 {
            if w >= h {
                width = pixelSize
                height = max(1, Int((Double(pixelSize) * Double(h) / Double(w)).rounded()))
            } else {
                height = pixelSize
                width = max(1, Int((Double(pixelSize) * Double(w) / Double(h)).rounded()))
            }
        } else {
            width = pixelSize
            height = pixelSize
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw RemotePhotosError.previewUnavailable
        }

        let topColor = CGColor(colorSpace: colorSpace, components: [pair.palette.top.0, pair.palette.top.1, pair.palette.top.2, 1])!
        let bottomColor = CGColor(colorSpace: colorSpace, components: [pair.palette.bottom.0, pair.palette.bottom.1, pair.palette.bottom.2, 1])!
        let accentColor = CGColor(colorSpace: colorSpace, components: [pair.palette.accent.0, pair.palette.accent.1, pair.palette.accent.2, 0.85])!

        if let gradient = CGGradient(colorsSpace: colorSpace, colors: [topColor, bottomColor] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: CGFloat(height)),
                end: CGPoint(x: CGFloat(width), y: 0),
                options: []
            )
        }

        // Draw abstract geometric shapes so each tile is visually distinct.
        let minSide = CGFloat(min(width, height))
        context.setFillColor(accentColor)
        let circleDiameter = minSide * 0.44
        let circleRect = CGRect(
            x: CGFloat(width) * 0.56 - circleDiameter / 2,
            y: CGFloat(height) * 0.54 - circleDiameter / 2,
            width: circleDiameter,
            height: circleDiameter
        )
        context.fillEllipse(in: circleRect)

        // Foreground horizon silhouette
        context.setFillColor(CGColor(colorSpace: colorSpace, components: [0.06, 0.07, 0.09, 0.42])!)
        context.move(to: CGPoint(x: 0, y: 0))
        context.addLine(to: CGPoint(x: 0, y: CGFloat(height) * 0.30))
        context.addLine(to: CGPoint(x: CGFloat(width) * 0.38, y: CGFloat(height) * 0.46))
        context.addLine(to: CGPoint(x: CGFloat(width) * 0.68, y: CGFloat(height) * 0.28))
        context.addLine(to: CGPoint(x: CGFloat(width), y: CGFloat(height) * 0.42))
        context.addLine(to: CGPoint(x: CGFloat(width), y: 0))
        context.closePath()
        context.fillPath()

        guard let cgImage = context.makeImage() else {
            throw RemotePhotosError.previewUnavailable
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            throw RemotePhotosError.previewUnavailable
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw RemotePhotosError.previewUnavailable
        }
        return data as Data
    }

    private static func makeSampleLibrary(count: Int) -> (assets: [DeviceMediaAsset], palettes: [String: Palette]) {
        let swatchList: [Palette] = [
            Palette(top: (0.14, 0.24, 0.36), bottom: (0.85, 0.53, 0.32), accent: (0.98, 0.80, 0.46)),
            Palette(top: (0.12, 0.28, 0.24), bottom: (0.28, 0.56, 0.44), accent: (0.76, 0.90, 0.74)),
            Palette(top: (0.26, 0.16, 0.30), bottom: (0.64, 0.32, 0.38), accent: (0.96, 0.70, 0.54)),
            Palette(top: (0.15, 0.18, 0.28), bottom: (0.32, 0.48, 0.64), accent: (0.86, 0.92, 0.98)),
            Palette(top: (0.32, 0.22, 0.14), bottom: (0.76, 0.54, 0.30), accent: (0.96, 0.84, 0.60)),
            Palette(top: (0.16, 0.20, 0.22), bottom: (0.42, 0.48, 0.52), accent: (0.92, 0.66, 0.34)),
        ]

        var assets: [DeviceMediaAsset] = []
        var palettes: [String: Palette] = [:]
        let baseEpoch: Int64 = 1_760_000_000

        for index in 0..<max(1, count) {
            let number = 1001 + index
            let id = String(format: "demo-media-%03d", index + 1)
            let isVideo = index % 4 == 1
            let isLive = !isVideo && index % 5 == 0
            let isGif = !isVideo && !isLive && index == 6
            let created = baseEpoch - Int64(index * 4_200)
            let ext = isVideo ? "MOV" : (isGif ? "GIF" : "HEIC")
            let name = isVideo ? "CLIP_\(number).\(ext)" : "IMG_\(number).\(ext)"
            let path = "/var/mobile/Media/DCIM/100APPLE/\(name)"
            let size: Int64 = isVideo ? Int64(8_400_000 + index * 1_200_000) : Int64(1_850_000 + index * 210_000)
            let width = index % 3 == 0 ? 3_024 : 4_032
            let height = index % 3 == 0 ? 4_032 : 3_024
            let duration: Double? = isVideo ? Double(14 + index * 9) : nil
            let motionPath = isLive ? "/var/mobile/Media/DCIM/100APPLE/IMG_\(number).MOV" : nil
            let motionName = isLive ? "IMG_\(number).MOV" : nil
            let motionSize: Int64? = isLive ? 3_100_000 : nil
            let deletable = index != count - 1 // Last item simulates a non-deletable DCIM fallback entry.

            if let asset = try? DeviceMediaAsset(
                id: id,
                name: name,
                path: path,
                kind: isVideo ? .video : .photo,
                size: size,
                created: created,
                width: width,
                height: height,
                duration: duration,
                isAnimated: isGif,
                isLivePhoto: isLive,
                motionPath: motionPath,
                motionName: motionName,
                motionSize: motionSize,
                isDeletable: deletable
            ) {
                assets.append(asset)
                palettes[id] = swatchList[index % swatchList.count]
            }
        }
        return (assets, palettes)
    }
}
