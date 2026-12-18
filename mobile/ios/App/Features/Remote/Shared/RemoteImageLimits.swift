import ImageIO
import UIKit

/// Pixel bounds for images that come from the device (screenshots, camera
/// stills). The size is read from the image header before anything is
/// decoded, so a small file that claims a huge canvas is refused instead of
/// allocating its bitmap.
enum RemoteImageLimits {
    /// Longest side accepted. The largest iPad screen (2732 px) and iPad
    /// camera stills (4032 px) fit well under it.
    static let maxPixelsPerSide = 8_192
    /// Library originals (panoramas included) saved through the iOS 13 UIKit
    /// path, which decodes the full bitmap before writing it.
    static let maxLibraryPixelsPerSide = 16_384
    /// Total pixels for that path: a 16k panorama (~62 MP) fits, a square
    /// 16k canvas (~1 GiB of RGBA) does not.
    static let maxLibraryPixels = 64_000_000

    enum Failure: LocalizedError, Equatable {
        case unreadable
        case tooLarge(width: Int, height: Int)

        var errorDescription: String? {
            switch self {
            case .unreadable: "The image from the device could not be read."
            case let .tooLarge(width, height): "The image from the device is too large to open (\(width) × \(height))."
            }
        }
    }

    /// The pixel size from the header of `data`'s first image.
    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    /// Throws unless `data` is an image no larger than `maxSide` per side.
    static func validate(_ data: Data, maxSide: Int = maxPixelsPerSide, maxPixels: Int? = nil) throws {
        guard let size = pixelSize(of: data) else { throw Failure.unreadable }
        guard size.width <= maxSide, size.height <= maxSide,
              maxPixels.map({ size.width * size.height <= $0 }) ?? true else {
            throw Failure.tooLarge(width: size.width, height: size.height)
        }
    }
}
