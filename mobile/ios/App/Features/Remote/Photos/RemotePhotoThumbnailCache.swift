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

    /// Decoded bytes all frames of one animation may hold together.
    nonisolated static let animationDecodeBudget = 32 * 1_024 * 1_024
    /// Frames are never downsampled below this longest side to fit the
    /// budget; past that point frames are skipped instead.
    nonisolated static let animationMinimumPixelSize = 320
    /// Source frames read at most (for durations and striding); a longer
    /// animation plays only its beginning.
    nonisolated static let animationMaxSourceFrames = 2_000

    /// How an animation is decoded so its frames fit `budgetBytes`.
    struct AnimationDecodePlan: Equatable, Sendable {
        /// Longest side of each decoded frame, in pixels.
        var pixelSize: Int
        /// Source frames considered (from index 0).
        var sourceFrames: Int
        /// Every `stride`-th source frame is decoded.
        var stride: Int
        var decodedFrames: Int { (sourceFrames + stride - 1) / stride }
        var estimatedBytes: Int
    }

    /// Plans an animated decode from the source's frame count and canvas size,
    /// shrinking frames first and then skipping frames so the decoded total
    /// stays within `budgetBytes`. Returns nil for an empty or sizeless source.
    nonisolated static func animationDecodePlan(
        frameCount: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        maxPixelSize: Int,
        maxFrames: Int,
        budgetBytes: Int = animationDecodeBudget,
        minimumPixelSize: Int = animationMinimumPixelSize
    ) -> AnimationDecodePlan? {
        guard frameCount > 0, pixelWidth > 0, pixelHeight > 0, maxPixelSize > 0, maxFrames > 0, budgetBytes > 0 else {
            return nil
        }
        let sourceFrames = min(frameCount, animationMaxSourceFrames)
        let longest = max(pixelWidth, pixelHeight)
        let aspect = Double(min(pixelWidth, pixelHeight)) / Double(longest)
        func frameBytes(_ size: Int) -> Int {
            let short = max(1, Int((Double(size) * aspect).rounded(.up)))
            return size * short * 4
        }
        var stride = max(1, (sourceFrames + maxFrames - 1) / maxFrames)
        var frames = (sourceFrames + stride - 1) / stride
        var pixelSize = min(maxPixelSize, longest)
        if frameBytes(pixelSize) * frames > budgetBytes {
            // Shrink the side by the square root of the overshoot, not below the floor.
            let scale = (Double(budgetBytes) / Double(frameBytes(pixelSize) * frames)).squareRoot()
            let floor = min(pixelSize, minimumPixelSize)
            pixelSize = max(floor, Int(Double(pixelSize) * scale))
            while pixelSize > floor, frameBytes(pixelSize) * frames > budgetBytes {
                pixelSize -= 1
            }
        }
        if frameBytes(pixelSize) * frames > budgetBytes {
            let affordable = max(1, budgetBytes / frameBytes(pixelSize))
            stride = max(stride, (sourceFrames + affordable - 1) / affordable)
            frames = (sourceFrames + stride - 1) / stride
        }
        return AnimationDecodePlan(pixelSize: pixelSize, sourceFrames: sourceFrames, stride: stride,
                                   estimatedBytes: frameBytes(pixelSize) * frames)
    }

    /// Decodes an animated GIF into a `UIImage` animation using ImageIO,
    /// bounded by `budgetBytes` of decoded frames (see `animationDecodePlan`).
    /// Returns nil when cancelled.
    nonisolated static func decodeAnimatedImage(
        from url: URL,
        maxPixelSize: Int = 1_200,
        maxFrames: Int = 120,
        budgetBytes: Int = animationDecodeBudget
    ) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              // ImageIO decodes each GIF frame at its full canvas before
              // downsampling, so the canvas itself must be bounded.
              width > 0, height > 0,
              width <= RemoteImageLimits.maxPixelsPerSide, height <= RemoteImageLimits.maxPixelsPerSide,
              let plan = animationDecodePlan(frameCount: CGImageSourceGetCount(source),
                                             pixelWidth: width, pixelHeight: height,
                                             maxPixelSize: maxPixelSize, maxFrames: maxFrames,
                                             budgetBytes: budgetBytes) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: plan.pixelSize,
        ]
        var images: [UIImage] = []
        images.reserveCapacity(plan.decodedFrames)
        var decodedBytes = 0
        var totalDuration: TimeInterval = 0
        for index in 0..<plan.sourceFrames {
            if Task.isCancelled { return nil }
            totalDuration += frameDuration(source: source, index: index)
            guard index % plan.stride == 0,
                  let cgImage = CGImageSourceCreateThumbnailAtIndex(source, index, thumbOptions as CFDictionary) else {
                continue
            }
            // The plan is an estimate from the canvas size; the real bytes are
            // the hard limit.
            decodedBytes += cgImage.bytesPerRow * cgImage.height
            guard decodedBytes <= budgetBytes else { break }
            images.append(UIImage(cgImage: cgImage))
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
