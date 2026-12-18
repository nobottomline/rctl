import UIKit

/// Inline transfer status banner (download, upload, preview preparation) with
/// live byte progress, a progress track, and a Cancel control. Designed for the
/// dark remote tool chrome and frame-based layout.
@MainActor
final class RemoteTransferBannerView: RCView {
    struct State: Equatable, Sendable {
        var icon: RCIconGlyph
        var title: String
        var detail: String
        /// `nil` renders an indeterminate pulse-free partial track; `0...1` fills proportionally.
        var fraction: Double?
        var cancellable: Bool
    }

    var onCancel: (() -> Void)?

    private let card = UIView()
    private let iconView = RCIconView(.download, pointSize: 18)
    private let titleLabel = RCLabel(style: .footnoteStrong, lines: 1)
    private let detailLabel = RCLabel(style: .caption, color: RCColor.textSecondary, lines: 1)
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let cancelButton = RCIconButton(icon: .x, variant: .ghost, diameter: 34, accessibilityLabel: "Cancel transfer")

    private(set) var state: State?

    override func setUp() {
        backgroundColor = .clear
        card.applyCornerRadius(RCRadius.md)
        card.layer.borderWidth = RCLayout.hairline
        addSubview(card)

        iconView.isUserInteractionEnabled = false
        card.addSubview(iconView)

        titleLabel.lineBreakMode = .byTruncatingMiddle
        card.addSubview(titleLabel)

        detailLabel.usesMonospacedDigits = true
        detailLabel.lineBreakMode = .byTruncatingTail
        card.addSubview(detailLabel)

        trackLayer.cornerRadius = 2
        fillLayer.cornerRadius = 2
        card.layer.addSublayer(trackLayer)
        card.layer.addSublayer(fillLayer)

        cancelButton.accessibilityIdentifier = "remote-transfer-cancel"
        cancelButton.onTap = { [weak self] in self?.onCancel?() }
        card.addSubview(cancelButton)
    }

    func apply(_ next: State?) {
        guard next != state else { return }
        state = next
        guard let next else {
            isHidden = true
            return
        }
        isHidden = false
        iconView.glyph = next.icon
        titleLabel.text = next.title
        detailLabel.text = next.detail
        cancelButton.isHidden = !next.cancellable
        setNeedsLayout()
    }

    override func updateAppearance() {
        card.backgroundColor = RCColor.elevated
        card.layer.borderColor = RCColor.lineStrong.cgColor(for: self)
        iconView.tintColor = RCColor.accent
        withoutImplicitAnimations {
            trackLayer.backgroundColor = RCColor.surfaceSunken.cgColor(for: self)
            fillLayer.backgroundColor = RCColor.accent.cgColor(for: self)
        }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        guard !isHidden else { return CGSize(width: size.width, height: 0) }
        let horizontalPadding: CGFloat = RCSpace.md * 2
        let trailingWidth: CGFloat = cancelButton.isHidden ? 0 : (34 + RCSpace.sm)
        let textWidth = max(80, size.width - horizontalPadding - 20 - RCSpace.md - trailingWidth)
        let titleH = titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let detailH = detailLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let contentH = max(36, titleH + 2 + detailH)
        let height = RCSpace.md + contentH + RCSpace.sm + 4 + RCSpace.md
        return CGSize(width: size.width, height: ceil(height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isHidden, bounds.width > 0 else { return }
        card.frame = bounds

        let inset = RCSpace.md
        let iconSide: CGFloat = 18
        let cancelSide: CGFloat = cancelButton.isHidden ? 0 : 34
        let textX = inset + iconSide + RCSpace.md
        let textRight = bounds.width - inset - (cancelSide > 0 ? cancelSide + RCSpace.sm : 0)
        let textWidth = max(40, textRight - textX)

        let titleH = ceil(titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let detailH = ceil(detailLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let textBlockH = titleH + 2 + detailH
        let topH = max(34, textBlockH)
        let topY = inset

        iconView.frame = RCLayout.pixelAligned(CGRect(x: inset, y: topY + (topH - iconSide) / 2, width: iconSide, height: iconSide))
        let textStartY = topY + (topH - textBlockH) / 2
        titleLabel.frame = RCLayout.pixelAligned(CGRect(x: textX, y: textStartY, width: textWidth, height: titleH))
        detailLabel.frame = RCLayout.pixelAligned(CGRect(x: textX, y: titleLabel.frame.maxY + 2, width: textWidth, height: detailH))
        if !cancelButton.isHidden {
            cancelButton.frame = RCLayout.pixelAligned(CGRect(x: bounds.width - inset - cancelSide, y: topY + (topH - cancelSide) / 2, width: cancelSide, height: cancelSide))
        }

        let trackY = topY + topH + RCSpace.sm
        let trackWidth = max(0, bounds.width - inset * 2)
        let fraction = state?.fraction.map { min(max($0, 0), 1) } ?? 0.25
        withoutImplicitAnimations {
            trackLayer.frame = CGRect(x: inset, y: trackY, width: trackWidth, height: 4)
            fillLayer.frame = CGRect(x: inset, y: trackY, width: trackWidth * CGFloat(fraction), height: 4)
        }
    }
}
