import RctlRealtime
import UIKit

/// Square thumbnail tile for the Photos grid. Loads downsampled thumbnails via
/// `RemotePhotoThumbnailCache` and cancels off-screen loads on reuse/end-display.
@MainActor
final class RemotePhotoGridCell: UICollectionViewCell {
    static let reuseIdentifier = "rc.remote.photo.grid.cell"

    private let imageView = UIImageView()
    private let fallbackIcon = RCIconView(.image, pointSize: 24)
    private let topLeftPill = MediaBadgePill()
    private let bottomRightPill = MediaBadgePill()

    private(set) var assetID: String?
    private(set) var activeCacheKey: String?
    private weak var thumbnailCache: RemotePhotoThumbnailCache?
    private var currentAsset: DeviceMediaAsset?
    private var configuredGeneration: Int = -1
    private var configuredPixelSize: Int = 0
    private var fallbackGlyph: RCIconGlyph = .image
    private var lastLaidOutSize: CGSize = .zero
    private var topLeftPillNeedsLayout = true
    private var bottomRightPillNeedsLayout = true

    /// Lazily supplies VoiceOver custom actions so scrolling never allocates
    /// per-cell action arrays and closures when VoiceOver is inactive.
    var accessibilityActionsProvider: (() -> [UIAccessibilityCustomAction])?

    override var accessibilityLabel: String? {
        get {
            if let explicit = super.accessibilityLabel { return explicit }
            return currentAsset.map(Self.accessibilitySummary(for:))
        }
        set {
            super.accessibilityLabel = newValue
        }
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            if let provider = accessibilityActionsProvider {
                return provider()
            }
            return super.accessibilityCustomActions
        }
        set {
            accessibilityActionsProvider = nil
            super.accessibilityCustomActions = newValue
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setUp() {
        contentView.backgroundColor = RCColor.surfaceSunken
        contentView.applyCornerRadius(RCRadius.xs)
        contentView.clipsToBounds = true

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.isUserInteractionEnabled = false
        contentView.addSubview(imageView)

        fallbackIcon.tintColor = RCColor.textTertiary
        fallbackIcon.isHidden = true
        fallbackIcon.isUserInteractionEnabled = false
        contentView.addSubview(fallbackIcon)

        topLeftPill.isHidden = true
        bottomRightPill.isHidden = true
        contentView.addSubview(topLeftPill)
        contentView.addSubview(bottomRightPill)

        isAccessibilityElement = true
        accessibilityTraits = [.button, .image]
    }

    override var isHighlighted: Bool {
        didSet {
            contentView.alpha = isHighlighted ? 0.72 : 1
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelThumbnailLoad()
        assetID = nil
        currentAsset = nil
        configuredGeneration = -1
        configuredPixelSize = 0
        imageView.image = nil
        fallbackIcon.isHidden = true
        topLeftPill.isHidden = true
        bottomRightPill.isHidden = true
        accessibilityActionsProvider = nil
        super.accessibilityCustomActions = nil
    }

    func cancelThumbnailLoad() {
        if let key = activeCacheKey {
            thumbnailCache?.cancelLoad(forKey: key)
            activeCacheKey = nil
        }
    }

    func configure(
        asset: DeviceMediaAsset,
        generation: Int,
        pixelSize: Int,
        cache: RemotePhotoThumbnailCache,
        service: any RemotePhotosService
    ) {
        if assetID == asset.id,
           configuredGeneration == generation,
           configuredPixelSize == pixelSize,
           currentAsset == asset,
           thumbnailCache === cache,
           imageView.image != nil,
           activeCacheKey == nil {
            return
        }

        cancelThumbnailLoad()
        assetID = asset.id
        currentAsset = asset
        configuredGeneration = generation
        configuredPixelSize = pixelSize
        thumbnailCache = cache

        fallbackGlyph = asset.kind == .video ? .film : .image
        if !fallbackIcon.isHidden {
            fallbackIcon.isHidden = true
        }

        if asset.isLivePhoto {
            if topLeftPill.configure(text: "LIVE", icon: nil) {
                topLeftPillNeedsLayout = true
            }
            if topLeftPill.isHidden {
                topLeftPill.isHidden = false
            }
        } else if asset.isAnimated {
            if topLeftPill.configure(text: "GIF", icon: nil) {
                topLeftPillNeedsLayout = true
            }
            if topLeftPill.isHidden {
                topLeftPill.isHidden = false
            }
        } else if !topLeftPill.isHidden {
            topLeftPill.isHidden = true
        }

        if asset.kind == .video {
            let durationText = asset.duration.map { $0 > 0 ? RemoteFormatters.duration($0) : "Video" } ?? "Video"
            if bottomRightPill.configure(text: durationText, icon: .play) {
                bottomRightPillNeedsLayout = true
            }
            if bottomRightPill.isHidden {
                bottomRightPill.isHidden = false
            }
        } else if !bottomRightPill.isHidden {
            bottomRightPill.isHidden = true
        }

        let needsLayout = contentView.bounds.size != lastLaidOutSize
            || (!topLeftPill.isHidden && topLeftPillNeedsLayout)
            || (!bottomRightPill.isHidden && bottomRightPillNeedsLayout)
        if needsLayout {
            setNeedsLayout()
        }

        if let cached = cache.cachedImage(id: asset.id, generation: generation, maxPixelSize: pixelSize) {
            imageView.image = cached
            return
        }
        imageView.image = nil
        let targetID = asset.id
        activeCacheKey = cache.load(
            id: targetID,
            generation: generation,
            maxPixelSize: pixelSize,
            fetch: { try await service.thumbnailData(id: targetID) },
            completion: { [weak self] image in
                guard let self, self.assetID == targetID else { return }
                self.activeCacheKey = nil
                if let image {
                    self.imageView.image = image
                    self.fallbackIcon.isHidden = true
                } else {
                    self.imageView.image = nil
                    if self.fallbackIcon.glyph != self.fallbackGlyph {
                        self.fallbackIcon.glyph = self.fallbackGlyph
                    }
                    self.fallbackIcon.isHidden = false
                }
            }
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let sizeChanged = bounds.size != lastLaidOutSize
        if sizeChanged {
            lastLaidOutSize = bounds.size
            topLeftPillNeedsLayout = true
            bottomRightPillNeedsLayout = true
            imageView.frame = bounds
            let iconSide: CGFloat = 24
            fallbackIcon.frame = RCLayout.pixelAligned(CGRect(
                x: (bounds.width - iconSide) / 2,
                y: (bounds.height - iconSide) / 2,
                width: iconSide,
                height: iconSide
            ))
        }

        let pad: CGFloat = 6
        let maxPillWidth = max(24, bounds.width - pad * 2)
        if !topLeftPill.isHidden && topLeftPillNeedsLayout {
            topLeftPillNeedsLayout = false
            let fit = topLeftPill.sizeThatFits(CGSize(width: maxPillWidth, height: 24))
            topLeftPill.frame = RCLayout.pixelAligned(CGRect(x: pad, y: pad, width: min(maxPillWidth, ceil(fit.width)), height: ceil(fit.height)))
        }
        if !bottomRightPill.isHidden && bottomRightPillNeedsLayout {
            bottomRightPillNeedsLayout = false
            let fit = bottomRightPill.sizeThatFits(CGSize(width: maxPillWidth, height: 24))
            let width = min(maxPillWidth, ceil(fit.width))
            let height = ceil(fit.height)
            bottomRightPill.frame = RCLayout.pixelAligned(CGRect(x: bounds.width - pad - width, y: bounds.height - pad - height, width: width, height: height))
        }
    }

    private static func accessibilitySummary(for asset: DeviceMediaAsset) -> String {
        var parts: [String] = []
        if asset.isLivePhoto {
            parts.append("Live Photo")
        } else if asset.isAnimated {
            parts.append("Animated GIF")
        } else if asset.kind == .video {
            parts.append("Video")
        } else {
            parts.append("Photo")
        }
        parts.append(asset.name)
        if asset.kind == .video, let duration = asset.duration, duration > 0 {
            parts.append(RemoteFormatters.duration(duration))
        }
        parts.append(RemoteFormatters.byteCount(asset.size))
        return parts.joined(separator: ", ")
    }
}

@MainActor
private final class MediaBadgePill: RCView {
    private let iconView = RCIconView(.play, pointSize: 10)
    private let label = RCLabel(style: .caption, color: RCColor.onStage, lines: 1)
    private var showsIcon = false
    private var currentText: String?
    private var currentIcon: RCIconGlyph?

    override func setUp() {
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = UIColor(white: 0, alpha: 0.68)
        applyCornerRadius(RCRadius.xs)
        label.usesMonospacedDigits = true
        label.lineBreakMode = .byTruncatingTail
        iconView.tintColor = RCColor.onStage
        iconView.isHidden = true
        addSubview(iconView)
        addSubview(label)
    }

    @discardableResult
    func configure(text: String, icon: RCIconGlyph?) -> Bool {
        guard text != currentText || icon != currentIcon else { return false }
        currentText = text
        label.text = text
        if icon != currentIcon {
            currentIcon = icon
            if let icon {
                if iconView.glyph != icon {
                    iconView.glyph = icon
                }
                iconView.isHidden = false
                showsIcon = true
            } else {
                iconView.isHidden = true
                showsIcon = false
            }
        }
        setNeedsLayout()
        return true
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let iconSpace: CGFloat = showsIcon ? 14 : 0
        let textFit = label.sizeThatFits(CGSize(width: max(0, size.width - 12 - iconSpace), height: size.height))
        let width = min(size.width, ceil(textFit.width) + 12 + iconSpace)
        let height = max(20, ceil(textFit.height) + 4)
        return CGSize(width: width, height: height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let padX: CGFloat = 6
        var x = padX
        if showsIcon {
            let side: CGFloat = 10
            iconView.frame = RCLayout.pixelAligned(CGRect(x: x, y: (bounds.height - side) / 2, width: side, height: side))
            x = iconView.frame.maxX + 4
        }
        let textW = max(0, bounds.width - x - padX)
        let textH = ceil(label.sizeThatFits(CGSize(width: textW, height: bounds.height)).height)
        label.frame = RCLayout.pixelAligned(CGRect(x: x, y: (bounds.height - textH) / 2, width: textW, height: textH))
    }
}
