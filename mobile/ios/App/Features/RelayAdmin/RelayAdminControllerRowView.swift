import UIKit

/// A controller in the list: tile, name, device, then the presence badge
/// with permissions, last request and open sessions beside it. The list row
/// of the design system has one detail line, which on a phone cuts the
/// metadata the browser admin shows; this row gives it a line of its own and
/// wraps it instead of dropping it. Same metrics, press feedback and group
/// contract as `RCListRow`.
@MainActor
final class RelayAdminControllerRowView: RCControl, RCListGroupRow {
    struct Content: Equatable {
        var title: String
        var detail: String
        var meta: String
        var glyph: RCIconGlyph
        var tileTone: RCIconTile.Tone
        var badge: String
        var badgeTone: RCStatusBadge.Tone
        var isBusy = false
    }

    struct Layout: Equatable {
        var size: CGSize
        var tile: CGRect
        var title: CGRect
        var detail: CGRect
        var badge: CGRect
        var meta: CGRect
        var trailing: CGRect
        /// The badge sits on its own line with the metadata below it.
        var isStacked: Bool
    }

    private(set) var content: Content
    var onTap: (() -> Void)?
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?
    var accessibilityHintText: String? { didSet { accessibilityHint = accessibilityHintText } }

    /// A small control at the trailing edge (the row's More button). It is
    /// also offered to VoiceOver as a custom action.
    var trailingView: UIControl? {
        didSet {
            guard trailingView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let trailingView { addSubview(trailingView) }
            cachedLayout = nil
            setNeedsLayout()
        }
    }

    private let tile: RCIconTile
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let detailLabel = RCLabel(style: .footnote, color: RCColor.textTertiary)
    private let metaLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let badge = RCStatusBadge()
    private var highlight: RCRowHighlight?
    private var cachedLayout: (width: CGFloat, category: UIContentSizeCategory, layout: Layout)?
    private var storedCustomActions: [UIAccessibilityCustomAction]?

    private static let insets = RCListRow.insets
    private static let lineSpacing: CGFloat = 2
    private static let badgeGap: CGFloat = 6
    private static let metaGap: CGFloat = RCSpace.sm

    init(content: Content) {
        self.content = content
        tile = RCIconTile(glyph: content.glyph, tone: content.tileTone, side: RCListRow.tileSide)
        super.init(frame: .zero)
        apply(content, animated: false)
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .button
        let highlight = RCRowHighlight(host: self)
        highlight.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            self.groupHighlightHandler?(self, visible)
        }
        self.highlight = highlight
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.lineBreakMode = .byTruncatingTail
        for view in [titleLabel, detailLabel, metaLabel, badge] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        addTapAction { [weak self] in self?.handleTap() }
    }

    func configure(_ content: Content, animated: Bool) {
        guard content != self.content else { return }
        let old = self.content
        self.content = content
        apply(content, animated: animated && window != nil)
        let geometry = old.title != content.title || old.detail != content.detail || old.meta != content.meta || old.badge != content.badge
        guard geometry else { return }
        let oldHeight = bounds.height
        cachedLayout = nil
        setNeedsLayout()
        guard bounds.width > 0 else { return }
        if let groupSizeHandler {
            groupSizeHandler(self, animated && window != nil)
        } else if abs(layout(forWidth: bounds.width).size.height - oldHeight) > 0.5 {
            superview?.setNeedsLayout()
        }
    }

    private func apply(_ content: Content, animated: Bool) {
        tile.glyph = content.glyph
        tile.tone = content.tileTone
        if tile.superview == nil { addSubview(tile) }
        titleLabel.text = content.title
        detailLabel.text = content.detail
        metaLabel.text = content.meta
        badge.configure(text: content.badge, tone: content.badgeTone, busy: content.isBusy, animated: animated)
        accessibilityLabel = content.title
        accessibilityValue = [content.detail, content.badge, content.meta].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    // MARK: Layout

    func layout(forWidth width: CGFloat) -> Layout {
        let category = traitCollection.preferredContentSizeCategory
        if let cachedLayout, cachedLayout.width == width, cachedLayout.category == category { return cachedLayout.layout }
        let trailingSize = trailingView?.sizeThatFits(.zero) ?? .zero
        let badgeSize = badge.sizeThatFits(.zero)
        let resolved = Self.layout(for: content, width: width, traits: traitCollection, badgeSize: badgeSize, trailingSize: trailingSize)
        cachedLayout = (width, category, resolved)
        return resolved
    }

    static func layout(for content: Content, width: CGFloat, traits: UITraitCollection, badgeSize: CGSize, trailingSize: CGSize) -> Layout {
        let large = traits.preferredContentSizeCategory.isAccessibilityCategory
        let textX = insets.left + RCListRow.tileSide + RCSpace.md
        var right = width - insets.right
        var trailing = CGRect.zero
        if trailingSize.width > 0 {
            right -= trailingSize.width
            trailing.size = trailingSize
            trailing.origin.x = right
            right -= RCSpace.sm
        }
        let textWidth = max(0, right - textX)
        let titleLine = RCTypography.lineHeight(.bodyStrong, compatibleWith: traits)
        let footLine = RCTypography.lineHeight(.footnote, compatibleWith: traits)
        let titleLines = min(large ? 3 : 2, ListTextMetrics.lineCount(content.title, style: .bodyStrong, width: textWidth, traits: traits))
        var y = insets.top
        let title = CGRect(x: textX, y: y, width: textWidth, height: CGFloat(titleLines) * titleLine)
        y = title.maxY + lineSpacing
        let detailLines = min(large ? 3 : 2, ListTextMetrics.lineCount(content.detail, style: .footnote, width: textWidth, traits: traits))
        let detail = CGRect(x: textX, y: y, width: textWidth, height: CGFloat(detailLines) * footLine)
        y = detail.maxY

        let badgeWidth = min(badgeSize.width, textWidth)
        let metaWidth = ListTextMetrics.naturalWidth(content.meta, style: .footnote, traits: traits)
        let inline = !large && badgeWidth + metaGap + metaWidth <= textWidth
        var badge: CGRect
        var meta: CGRect
        if inline {
            y += badgeGap
            let lineHeight = max(badgeSize.height, footLine)
            badge = CGRect(x: textX, y: y + (lineHeight - badgeSize.height) / 2, width: badgeWidth, height: badgeSize.height)
            meta = CGRect(x: badge.maxX + metaGap, y: y + (lineHeight - footLine) / 2, width: textWidth - badgeWidth - metaGap, height: footLine)
            y += lineHeight
        } else {
            // Text lines stay together; the badge closes the row, as in stacked list rows.
            let height = ListTextMetrics.wrappingHeight(content.meta, style: .footnote, width: textWidth, traits: traits)
            meta = CGRect(x: textX, y: y + lineSpacing, width: textWidth, height: height)
            badge = CGRect(x: textX, y: meta.maxY + badgeGap, width: badgeWidth, height: badgeSize.height)
            y = badge.maxY
        }
        let height = ceil(max(y + insets.bottom, insets.top + RCListRow.tileSide + insets.bottom))
        let tile = CGRect(x: insets.left, y: insets.top, width: RCListRow.tileSide, height: RCListRow.tileSide)
        trailing.origin.y = ((height - trailing.height) / 2).rounded()
        var result = Layout(size: CGSize(width: width, height: height), tile: tile, title: title, detail: detail,
                            badge: badge, meta: meta, trailing: trailing, isStacked: !inline)
        if traits.layoutDirection == .rightToLeft {
            func mirror(_ rect: CGRect) -> CGRect {
                rect == .zero ? rect : CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
            }
            result.tile = mirror(result.tile)
            result.title = mirror(result.title)
            result.detail = mirror(result.detail)
            result.badge = mirror(result.badge)
            result.meta = mirror(result.meta)
            result.trailing = mirror(result.trailing)
        }
        return result
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        layout(forWidth: size.width).size
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight?.layout(in: bounds)
        let resolved = layout(forWidth: bounds.width)
        tile.frame = resolved.tile
        titleLabel.frame = resolved.title
        detailLabel.numberOfLines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 3 : 2
        titleLabel.numberOfLines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 3 : 2
        detailLabel.frame = resolved.detail
        badge.frame = resolved.badge
        metaLabel.numberOfLines = resolved.isStacked ? 0 : 1
        metaLabel.frame = resolved.meta
        trailingView?.frame = resolved.trailing
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory
            || traitCollection.layoutDirection != previousTraitCollection?.layoutDirection {
            cachedLayout = nil
        }
        super.traitCollectionDidChange(previousTraitCollection)
    }

    override func updateAppearance() {
        highlight?.updateAppearance()
    }

    // MARK: Interaction

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        highlight?.touchesBegan(touches)
        RCHaptics.prepare(.light)
        super.touchesBegan(touches, with: event)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            highlight?.setHighlighted(isHighlighted, enabled: isEnabled)
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // The trailing control keeps its own touches inside its 44 pt target.
        if let trailingView, !trailingView.isHidden, trailingView.isEnabled,
           let hit = trailingView.hitTest(convert(point, to: trailingView), with: event) {
            return hit
        }
        return super.hitTest(point, with: event)
    }

    private func handleTap() {
        highlight?.flashIfNeeded()
        RCHaptics.play(.light)
        onTap?()
    }

    // MARK: Accessibility

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            var actions = storedCustomActions ?? []
            if let control = trailingView, control.isEnabled, !control.isHidden,
               let name = control.accessibilityLabel, !name.isEmpty {
                actions.append(UIAccessibilityCustomAction(name: name) { [weak control] _ in
                    guard let control else { return false }
                    control.sendActions(for: .touchUpInside)
                    return true
                })
            }
            return actions.isEmpty ? nil : actions
        }
        set { storedCustomActions = newValue }
    }

    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        handleTap()
        return true
    }
}
