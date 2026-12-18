import UIKit

// Small views specific to the Controllers area. Frame layout with exact
// `sizeThatFits`, reconfigured in place, tokens only.

/// Token mapping for the Controllers area's semantic tones.
enum RelayAdminControllerStyle {
    static func badgeTone(_ tone: RelayAdminTone) -> RCStatusBadge.Tone {
        switch tone {
        case .muted: .neutral
        case .positive: .success
        case .signal: .accent
        case .danger: .danger
        }
    }
}

/// Status badges in a row that wraps when the column is narrow.
@MainActor
final class RelayAdminControllerBadgeStrip: RCView {
    private var badges: [RCStatusBadge] = []
    private static let spacing: CGFloat = RCSpace.sm

    func configure(_ values: [RelayAdminControllerBadge], animated: Bool) {
        while badges.count < values.count {
            let badge = RCStatusBadge()
            addSubview(badge)
            badges.append(badge)
        }
        while badges.count > values.count {
            badges.removeLast().removeFromSuperview()
        }
        for (badge, value) in zip(badges, values) {
            badge.configure(text: value.text, tone: RelayAdminControllerStyle.badgeTone(value.tone), animated: animated)
        }
        setNeedsLayout()
    }

    private func frames(width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for badge in badges {
            var size = badge.sizeThatFits(.zero)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + Self.spacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + Self.spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: frames(width: size.width).map(\.maxY).max() ?? 0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        for (badge, frame) in zip(badges, frames(width: bounds.width)) {
            badge.frame = rtl ? CGRect(x: bounds.width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
        }
    }
}

/// Granted permissions as pills inside a list card. Elevated ones carry a
/// shield and the word in their accessibility label, never color alone.
@MainActor
final class RelayAdminControllerChipFlowView: RCView {
    private var chips: [String: Chip] = [:]
    private var order: [String] = []
    private let emptyLabel = RCLabel("No permissions", style: .callout, color: RCColor.textTertiary)
    private static let insets = UIEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
    private static let spacing: CGFloat = RCSpace.sm

    override func setUp() {
        emptyLabel.isHidden = true
        addSubview(emptyLabel)
    }

    func configure(_ values: [RelayAdminControllerPermissionChip]) {
        let ids = values.map(\.id)
        for (id, chip) in chips where !ids.contains(id) {
            chip.removeFromSuperview()
            chips[id] = nil
        }
        for value in values {
            let chip = chips[value.id] ?? {
                let chip = Chip()
                addSubview(chip)
                chips[value.id] = chip
                return chip
            }()
            chip.configure(value)
        }
        order = ids
        emptyLabel.isHidden = !values.isEmpty
        accessibilityElements = values.isEmpty ? [emptyLabel] : ids.compactMap { chips[$0] }
        setNeedsLayout()
    }

    private func frames(width: CGFloat) -> [CGRect] {
        let inner = max(0, width - Self.insets.left - Self.insets.right)
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for id in order {
            guard let chip = chips[id] else { continue }
            var size = chip.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude))
            size.width = min(size.width, inner)
            if x > 0, x + size.width > inner {
                x = 0
                y += lineHeight + Self.spacing
                lineHeight = 0
            }
            frames.append(CGRect(x: Self.insets.left + x, y: Self.insets.top + y, width: size.width, height: size.height))
            x += size.width + Self.spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        if order.isEmpty {
            let line = RCTypography.lineHeight(.callout, compatibleWith: traitCollection)
            return CGSize(width: size.width, height: ceil(Self.insets.top + line + Self.insets.bottom))
        }
        let bottom = frames(width: size.width).map(\.maxY).max() ?? Self.insets.top
        return CGSize(width: size.width, height: ceil(bottom + Self.insets.bottom))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let laid = frames(width: bounds.width)
        for (id, frame) in zip(order, laid) {
            chips[id]?.frame = rtl ? CGRect(x: bounds.width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
        }
        let line = RCTypography.lineHeight(.callout, compatibleWith: traitCollection)
        emptyLabel.frame = CGRect(x: Self.insets.left, y: Self.insets.top, width: max(0, bounds.width - Self.insets.left - Self.insets.right), height: line)
    }

    /// One pill.
    @MainActor
    private final class Chip: RCView {
        private let icon = RCIconView(.shieldAlert, pointSize: 13, strokeWidth: 1.8)
        private let label = RCLabel(style: .footnoteStrong)
        private var value: RelayAdminControllerPermissionChip?
        private static let padding = UIEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        private static let iconGap: CGFloat = 5

        override func setUp() {
            isAccessibilityElement = true
            accessibilityTraits = .staticText
            icon.isAccessibilityElement = false
            label.isAccessibilityElement = false
            label.lineBreakMode = .byTruncatingTail
            addSubview(icon)
            addSubview(label)
        }

        func configure(_ value: RelayAdminControllerPermissionChip) {
            guard value != self.value else { return }
            self.value = value
            label.text = value.label
            icon.isHidden = !value.isElevated
            accessibilityLabel = value.label
            accessibilityValue = value.isElevated ? "Elevated" : value.isUnrecognized ? "Not recognized by this app" : nil
            updateAppearance()
            setNeedsLayout()
        }

        override func updateAppearance() {
            let elevated = value?.isElevated ?? false
            backgroundColor = elevated ? RCColor.accentSoft : RCColor.surfaceSunken
            label.color = elevated ? RCColor.accentText : (value?.isUnrecognized ?? false) ? RCColor.textTertiary : RCColor.text
            icon.tintColor = RCColor.accentText
        }

        private var lineHeight: CGFloat { RCTypography.lineHeight(.footnoteStrong, compatibleWith: traitCollection) }

        override func sizeThatFits(_ size: CGSize) -> CGSize {
            let iconWidth = icon.isHidden ? 0 : icon.pointSize + Self.iconGap
            let text = ceil(label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: lineHeight)).width)
            let width = Self.padding.left + iconWidth + text + Self.padding.right
            return CGSize(width: min(width, size.width), height: ceil(Self.padding.top + lineHeight + Self.padding.bottom))
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.cornerRadius = bounds.height / 2
            layer.cornerCurve = .continuous
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            var x = Self.padding.left
            if !icon.isHidden {
                let side = icon.pointSize
                let frame = CGRect(x: x, y: (bounds.height - side) / 2, width: side, height: side)
                icon.frame = RCLayout.pixelAligned(rtl ? CGRect(x: bounds.width - frame.maxX, y: frame.minY, width: side, height: side) : frame)
                x += side + Self.iconGap
            }
            let width = max(0, bounds.width - x - Self.padding.right)
            let frame = CGRect(x: x, y: Self.padding.top, width: width, height: lineHeight)
            label.frame = rtl ? CGRect(x: bounds.width - frame.maxX, y: frame.minY, width: width, height: lineHeight) : frame
        }
    }
}
