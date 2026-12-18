import Combine
import ImageIO
import UIKit

/// Bounded thumbnail cache and ImageIO downsampler for the Photos grid.
///
/// - Never decodes full-resolution images into the grid: ImageIO decodes
///   directly at `maxPixelSize` with EXIF orientation applied.
/// - Bounds memory via `NSCache.totalCostLimit` (bytes of decoded bitmap) and
///   `countLimit`, and clears on memory warnings.
/// - Cancels off-screen loads when cells scroll out of view or are reused.
@MainActor
final class RemotePhotoThumbnailCache {
    static let defaultCostLimit = 24 * 1_024 * 1_024
    static let defaultCountLimit = 240

    // Immutable CFDictionary shared read-only across background ImageIO decode threads.
    nonisolated(unsafe) private static let sourceOptions: CFDictionary = [
        kCGImageSourceShouldCache: false,
    ] as CFDictionary

    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: (token: UInt64, task: Task<Void, Never>)] = [:]
    private var nextLoadToken: UInt64 = 0
    private var memoryWarningCancellable: AnyCancellable?

    var totalCostLimit: Int { cache.totalCostLimit }
    var countLimit: Int { cache.countLimit }

    init(costLimit: Int = RemotePhotoThumbnailCache.defaultCostLimit, countLimit: Int = RemotePhotoThumbnailCache.defaultCountLimit) {
        cache.totalCostLimit = max(1, costLimit)
        cache.countLimit = max(1, countLimit)
        memoryWarningCancellable = NotificationCenter.default
            .publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.clear() }
            }
    }

    static func cacheKey(id: String, generation: Int, maxPixelSize: Int) -> String {
        "\(id):\(generation):\(maxPixelSize)"
    }

    func cachedImage(id: String, generation: Int, maxPixelSize: Int) -> UIImage? {
        cache.object(forKey: Self.cacheKey(id: id, generation: generation, maxPixelSize: maxPixelSize) as NSString)
    }

    func store(_ image: UIImage, id: String, generation: Int, maxPixelSize: Int) {
        let key = Self.cacheKey(id: id, generation: generation, maxPixelSize: maxPixelSize) as NSString
        cache.setObject(image, forKey: key, cost: Self.imageByteCost(image))
    }

    /// Loads and downsamples the thumbnail for `id`. Cancelling via `cancelLoad(key:)`
    /// stops the underlying fetch and decode work.
    @discardableResult
    func load(
        id: String,
        generation: Int,
        maxPixelSize: Int,
        fetch: @escaping @Sendable () async throws -> Data,
        completion: @escaping @MainActor (UIImage?) -> Void
    ) -> String {
        let key = Self.cacheKey(id: id, generation: generation, maxPixelSize: maxPixelSize)
        let nsKey = key as NSString
        if let hit = cache.object(forKey: nsKey) {
            completion(hit)
            return key
        }
        inFlight[key]?.task.cancel()
        nextLoadToken &+= 1
        let token = nextLoadToken
        let pixelBound = max(64, maxPixelSize)
        let task = Task { [weak self] in
            do {
                let raw = try await fetch()
                try Task.checkCancellation()
                let image = await Task.detached(priority: .userInitiated) {
                    Self.downsample(data: raw, maxPixelSize: pixelBound)
                }.value
                try Task.checkCancellation()
                guard let self else { return }
                if self.inFlight[key]?.token == token {
                    self.inFlight.removeValue(forKey: key)
                }
                if let image {
                    self.cache.setObject(image, forKey: nsKey, cost: Self.imageByteCost(image))
                }
                completion(image)
            } catch is CancellationError {
                if let self, self.inFlight[key]?.token == token {
                    self.inFlight.removeValue(forKey: key)
                }
            } catch {
                if let self, self.inFlight[key]?.token == token {
                    self.inFlight.removeValue(forKey: key)
                }
                completion(nil)
            }
        }
        inFlight[key] = (token, task)
        return key
    }

    func cancelLoad(forKey key: String) {
        inFlight.removeValue(forKey: key)?.task.cancel()
    }

    func cancelAllLoads() {
        let pending = inFlight.values
        inFlight.removeAll()
        pending.forEach { $0.task.cancel() }
    }

    func clear() {
        cancelAllLoads()
        cache.removeAllObjects()
    }

    var activeLoadCount: Int { inFlight.count }

    /// Downsamples encoded image bytes directly with ImageIO so full pixel buffers
    /// are never allocated in RAM.
    nonisolated static func downsample(data: Data, maxPixelSize: Int) -> UIImage? {
        guard !data.isEmpty, maxPixelSize > 0 else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Decodes a bounded animated GIF into a `UIImage` animation using ImageIO.
    nonisolated static func decodeAnimatedImage(from url: URL, maxPixelSize: Int = 1_200, maxFrames: Int = 120) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }
        let frameCount = min(CGImageSourceGetCount(source), maxFrames)
        guard frameCount > 0 else { return nil }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        var images: [UIImage] = []
        images.reserveCapacity(frameCount)
        var totalDuration: TimeInterval = 0
        for index in 0..<frameCount {
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, index, thumbOptions as CFDictionary) else {
                continue
            }
            images.append(UIImage(cgImage: cgImage))
            totalDuration += frameDuration(source: source, index: index)
        }
        guard !images.isEmpty else { return nil }
        if images.count == 1 { return images[0] }
        return UIImage.animatedImage(with: images, duration: max(0.2, totalDuration))
    }

    private nonisolated static func frameDuration(source: CGImageSource, index: Int) -> TimeInterval {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] else {
            return 0.1
        }
        let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double
        let clamped = gif[kCGImagePropertyGIFDelayTime] as? Double
        let value = unclamped ?? clamped ?? 0.1
        return value < 0.02 ? 0.1 : value
    }

    nonisolated static func imageByteCost(_ image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        let pixels = Int((image.size.width * image.scale).rounded()) * Int((image.size.height * image.scale).rounded())
        return max(1, pixels * 4)
    }
}
