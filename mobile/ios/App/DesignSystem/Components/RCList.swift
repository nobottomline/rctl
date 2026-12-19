import UIKit

/// Row views that participate in `RCListGroupView` separator hiding and height changes.
@MainActor
protocol RCListGroupRow: UIView {
    var groupHighlightHandler: ((UIView, Bool) -> Void)? { get set }
    var groupSizeHandler: ((UIView, Bool) -> Void)? { get set }
}

/// Tappable list row: leading tile, title, detail, trailing badge/accessory.
///
/// Frame layout computed once per width, content size category and content
/// (`Layout`, cached); the row never rebuilds subviews when reconfigured.
///
/// **Press feedback.** The `pressWash` highlight appears on the first frame
/// after touch-down. Inside a scroll view it waits ~60 ms after the touch
/// began (like `UITableView`) so a drag that starts on a row never flashes it;
/// a tap shorter than that still flashes briefly. Hosting scroll views should
/// return `true` from `touchesShouldCancel(in:)` for rows (collection and
/// table views already do): the `UIScrollView` default refuses to cancel
/// touches in any `UIControl`, which would stop a drag that starts after a
/// finger rested on a row.
///
/// **Large text.** At accessibility sizes, or whenever the title or detail
/// would be truncated to make room for the badge, the badge moves under the
/// detail instead (`Layout.isStacked`).
///
/// **Detail accessory.** Secondary metadata after the detail
/// ("192.168.1.20:8080 · rctld 0.3.0") gives way first: it truncates, then
/// disappears, before the detail itself is shortened (`Layout.detailSplit`).
@MainActor
final class RCListRow: RCControl, RCListGroupRow {
    enum Trailing: Equatable {
        case none
        case chevron
        case plus
        case badge(text: String, tone: RCStatusBadge.Tone, busy: Bool)
        case badgeAndChevron(text: String, tone: RCStatusBadge.Tone, busy: Bool)
        case caption(String)
        case captionAndChevron(String)
        case check
    }

    struct Content: Equatable {
        var title: String
        var detail: String?
        /// Metadata rendered after the detail as " · accessory" in the detail's
        /// style. Truncated, then dropped, before the detail is shortened.
        var detailAccessory: String?
        /// Render the detail in SF Mono (addresses, endpoints); truncates in the middle.
        var detailIsMonospaced = false
        var glyph: RCIconGlyph?
        var tileTone: RCIconTile.Tone = .accent
        var trailing: Trailing = .chevron
        /// Dimmed look for unavailable items; the row still sends taps.
        var appearsEnabled = true
        /// Lines the detail may wrap onto before it truncates. Applies to a
        /// detail without an accessory; 1 keeps the single-line row.
        var detailLines = 1

        init(title: String, detail: String? = nil, detailAccessory: String? = nil, detailIsMonospaced: Bool = false, glyph: RCIconGlyph? = nil, tileTone: RCIconTile.Tone = .accent, trailing: Trailing = .chevron, appearsEnabled: Bool = true, detailLines: Int = 1) {
            self.title = title
            self.detail = detail
            self.detailAccessory = detailAccessory
            self.detailIsMonospaced = detailIsMonospaced
            self.glyph = glyph
            self.tileTone = tileTone
            self.trailing = trailing
            self.appearsEnabled = appearsEnabled
            self.detailLines = max(1, detailLines)
        }
    }

    /// Resolved geometry of a row for one width and trait environment. A pure
    /// value: cached per width by the row and unit-tested directly.
    struct Layout: Equatable {
        var size: CGSize
        /// Badge placed under the detail instead of beside the text.
        var isStacked: Bool
        var titleLineCount: Int
        var tileFrame: CGRect
        var titleFrame: CGRect
        var detailFrame: CGRect
        /// `.zero` when the row has no accessory or it does not fit.
        var detailAccessoryFrame: CGRect = .zero
        var badgeFrame: CGRect
        var trailingViewFrame: CGRect
        var accessoryFrame: CGRect
    }

    private(set) var content: Content
    var onTap: (() -> Void)?
    var haptic: RCHaptics.Kind? = .light

    /// Custom trailing accessory (e.g. a small `RCIconButton`), placed before
    /// the chevron/plus/check. Sized with `sizeThatFits`; it receives its own
    /// touches. A `UIControl` with an accessibility label is also exposed as a
    /// VoiceOver custom action on the row.
    var trailingView: UIView? {
        didSet {
            guard trailingView !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let trailingView { addSubview(trailingView) }
            invalidateLayoutCache()
            setNeedsLayout()
        }
    }

    /// VoiceOver hint, e.g. "Opens remote control" or "Shows why this device is unavailable".
    var accessibilityHintText: String? {
        didSet { accessibilityHint = accessibilityHintText }
    }

    static let tileSide: CGFloat = 40
    /// Joins the detail and its accessory.
    static let detailAccessorySeparator = " · "
    static let insets = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 14)
    /// Narrowest text column allowed beside a badge before it stacks.
    static let minimumInlineTextWidth: CGFloat = 96
    /// Delay before the highlight shows when the row is inside a scroll view.
    static let scrollHighlightDelay: TimeInterval = 0.06

    private static let accessorySide: CGFloat = 16
    private static let detailSpacing: CGFloat = 2
    private static let stackedBadgeSpacing: CGFloat = 6

    private let tile: RCIconTile
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let detailLabel = RCLabel(style: .footnote, color: RCColor.textTertiary)
    private let detailAccessoryLabel = RCLabel(style: .footnote, color: RCColor.textTertiary)
    private let badge = RCStatusBadge()
    private let trailingCaptionLabel = RCLabel(style: .caption, color: RCColor.textTertiary)
    private let accessoryIcon = RCIconView(pointSize: 16)
    private let highlightLayer = CALayer()

    private var layoutCache: [(key: LayoutKey, layout: Layout)] = []
    private var cachedBadgeSize: CGSize?
    private var hasConfigured = false
    private var isFlashingHighlight = false

    private var touchDownTimestamp: TimeInterval?
    private(set) var isHighlightVisible = false
    private var didShowHighlightForTouch = false
    private var storedCustomActions: [UIAccessibilityCustomAction]?

    /// Set by `RCListGroupView` to hide separators beside a pressed row.
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    /// Set by `RCListGroupView` to animate its height when a row's height changes.
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    init(content: Content) {
        self.content = content
        tile = RCIconTile(glyph: content.glyph ?? .tabletSmartphone, tone: content.tileTone, side: Self.tileSide)
        super.init(frame: .zero)
        addSubview(tile)
        configure(content)
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .button
        layer.addSublayer(highlightLayer)
        highlightLayer.opacity = 0
        titleLabel.lineBreakMode = .byTruncatingTail
        detailAccessoryLabel.isHidden = true
        trailingCaptionLabel.usesMonospacedDigits = true
        trailingCaptionLabel.isHidden = true
        trailingCaptionLabel.isAccessibilityElement = false
        for view in [titleLabel, detailLabel, detailAccessoryLabel, badge, trailingCaptionLabel, accessoryIcon] as [UIView] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        badge.isAccessibilityElement = false
        addTapAction { [weak self] in self?.handleTap() }
    }

    // MARK: Content

    /// Applies new content. With `animated`, changed text and the tile
    /// crossfade, the badge resizes and frames move with a spring; a height
    /// change animates the enclosing `RCListGroupView` in the same motion.
    func configure(_ content: Content, animated: Bool = false) {
        let old = self.content
        guard content != old || !hasConfigured else { return }
        let animate = animated && hasConfigured && window != nil && bounds.width > 0
        hasConfigured = true
        self.content = content

        if animate {
            if old.title != content.title || old.appearsEnabled != content.appearsEnabled { crossfade(titleLabel) }
            if old.detail != content.detail || old.detailIsMonospaced != content.detailIsMonospaced { crossfade(detailLabel) }
            if old.detailAccessory != content.detailAccessory || old.detailIsMonospaced != content.detailIsMonospaced { crossfade(detailAccessoryLabel) }
            if old.glyph != content.glyph || Self.effectiveTone(old) != Self.effectiveTone(content) { crossfade(tile) }
        }

        titleLabel.performBatchUpdates {
            titleLabel.text = content.title
            titleLabel.color = content.appearsEnabled ? RCColor.text : RCColor.textSecondary
        }
        let detailStyle: RCTextStyle = content.detailIsMonospaced ? .monoSmall : .footnote
        detailLabel.performBatchUpdates {
            detailLabel.text = content.detail
            detailLabel.style = detailStyle
            detailLabel.numberOfLines = content.detailAccessory == nil ? content.detailLines : 1
            detailLabel.lineBreakMode = content.detailIsMonospaced && content.detailLines == 1 ? .byTruncatingMiddle : .byTruncatingTail
        }
        detailAccessoryLabel.performBatchUpdates {
            detailAccessoryLabel.text = content.detailAccessory.map { Self.detailAccessorySeparator + $0 }
            detailAccessoryLabel.style = detailStyle
            detailAccessoryLabel.lineBreakMode = .byTruncatingTail
        }
        if let glyph = content.glyph { tile.glyph = glyph }
        tile.tone = Self.effectiveTone(content)
        var appearing: [UIView] = []
        if setVisible(tile, content.glyph != nil, animated: animate) { appearing.append(tile) }

        if let badgeValue = content.trailing.badgeValue {
            badge.configure(text: badgeValue.text, tone: badgeValue.tone, busy: badgeValue.busy, animated: animate)
        }
        if setVisible(badge, content.trailing.badgeValue != nil, animated: animate) { appearing.append(badge) }
        if animate, old.trailing.captionText != content.trailing.captionText { crossfade(trailingCaptionLabel) }
        trailingCaptionLabel.text = content.trailing.captionText
        if setVisible(trailingCaptionLabel, content.trailing.captionText != nil, animated: animate) { appearing.append(trailingCaptionLabel) }
        if let glyph = content.trailing.accessoryGlyph {
            accessoryIcon.setGlyph(glyph, animated: animate && old.trailing.accessoryGlyph != nil)
        }
        if setVisible(accessoryIcon, content.trailing.accessoryGlyph != nil, animated: animate) { appearing.append(accessoryIcon) }
        accessoryIcon.tintColor = content.trailing == .check ? RCColor.accent : RCColor.textQuaternary

        updateAccessibility()
        let oldHeight = bounds.height
        invalidateLayoutCache()
        setNeedsLayout()
        guard bounds.width > 0 else { return }
        let newLayout = layout(forWidth: bounds.width)
        if !appearing.isEmpty {
            // Appearing elements fade in at their destination instead of flying in from a stale frame.
            UIView.performWithoutAnimation {
                if appearing.contains(tile) { tile.frame = newLayout.tileFrame }
                if appearing.contains(badge) { badge.frame = newLayout.badgeFrame; badge.layoutIfNeeded() }
                if appearing.contains(trailingCaptionLabel) { trailingCaptionLabel.frame = newLayout.badgeFrame }
                if appearing.contains(accessoryIcon) { accessoryIcon.frame = newLayout.accessoryFrame }
            }
        }
        invalidateIntrinsicContentSize()
        if let groupSizeHandler {
            // The group re-evaluates shared stacking and animates every affected row and its height.
            groupSizeHandler(self, animate)
            return
        }
        if abs(newLayout.size.height - oldHeight) > 0.5 {
            superview?.setNeedsLayout()
        }
        if animate {
            RCMotion.animate(RCMotion.snappy) { self.layoutIfNeeded() }
        }
    }

    private static func effectiveTone(_ content: Content) -> RCIconTile.Tone {
        content.appearsEnabled ? content.tileTone : .muted
    }

    private func crossfade(_ view: UIView) {
        let transition = CATransition()
        transition.type = .fade
        transition.duration = RCMotion.quickDuration
        transition.timingFunction = RCMotion.easeOut
        view.layer.add(transition, forKey: "rc.crossfade")
    }

    /// Shows or hides an element; animated changes fade. Returns true when a
    /// hidden element starts appearing (it needs its frame before the move).
    @discardableResult
    private func setVisible(_ view: UIView, _ visible: Bool, animated: Bool) -> Bool {
        guard animated else {
            view.isHidden = !visible
            view.alpha = 1
            return false
        }
        if visible {
            guard view.isHidden || view.alpha < 1 else { return false }
            let appearing = view.isHidden
            if appearing {
                view.alpha = 0
                view.isHidden = false
            }
            RCMotion.animate(duration: RCMotion.quickDuration) { view.alpha = 1 }
            return appearing
        }
        guard !view.isHidden, view.alpha > 0 else { return false }
        RCMotion.animate(duration: RCMotion.quickDuration, animations: { view.alpha = 0 }, completion: { _ in
            // Skip if the element was shown again while fading out.
            guard view.alpha == 0 else { return }
            view.isHidden = true
            view.alpha = 1
        })
        return false
    }

    override func updateAppearance() {
        withoutImplicitAnimations {
            highlightLayer.backgroundColor = RCColor.pressWash.cgColor(for: self)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory
            || traitCollection.layoutDirection != previousTraitCollection?.layoutDirection {
            invalidateLayoutCache()
        }
        super.traitCollectionDidChange(previousTraitCollection)
    }

    // MARK: Accessibility

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            if !isEnabled {
                NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showPendingHighlight), object: nil)
                NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideFlashedHighlight), object: nil)
                isFlashingHighlight = false
                setHighlightVisible(false)
            }
            updateAccessibility()
        }
    }

    private func updateAccessibility() {
        accessibilityLabel = content.title
        let status = content.trailing.badgeValue?.text ?? content.trailing.captionText
        // The accessory is spoken even when it does not fit on screen.
        let accessory = content.detail?.isEmpty == false ? content.detailAccessory : nil
        let value = [content.detail, accessory, status].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        accessibilityValue = value.isEmpty ? nil : value
        var traits: UIAccessibilityTraits = .button
        if content.trailing == .check { traits.insert(.selected) }
        if !isEnabled { traits.insert(.notEnabled) }
        accessibilityTraits = traits
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            var actions = storedCustomActions ?? []
            if let control = trailingView as? UIControl, control.isEnabled, !control.isHidden,
               let name = control.accessibilityLabel, !name.isEmpty {
                actions.append(UIAccessibilityCustomAction(name: name) { [weak control] _ in
                    guard let control else { return false }
                    let event: UIControl.Event = control.allControlEvents.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside
                    control.sendActions(for: event)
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

    // MARK: Press feedback

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchDownTimestamp = touches.first?.timestamp
        didShowHighlightForTouch = false
        if let haptic { RCHaptics.prepare(haptic) }
        super.touchesBegan(touches, with: event)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showPendingHighlight), object: nil)
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideFlashedHighlight), object: nil)
            isFlashingHighlight = false
            if isHighlightVisible, !isHighlighted {
                isHighlightVisible = false
                withoutImplicitAnimations {
                    highlightLayer.removeAnimation(forKey: "opacity")
                    highlightLayer.opacity = 0
                }
                groupHighlightHandler?(self, false)
            }
        }
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showPendingHighlight), object: nil)
            if isHighlighted {
                NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideFlashedHighlight), object: nil)
                isFlashingHighlight = false
                let delay = highlightDelay()
                touchDownTimestamp = nil
                if delay <= 0 {
                    showPendingHighlight()
                } else {
                    perform(#selector(showPendingHighlight), with: nil, afterDelay: delay, inModes: [.common])
                }
            } else if !isFlashingHighlight {
                setHighlightVisible(false)
            }
        }
    }

    /// Remaining wait before the highlight may show: zero outside scroll views
    /// and for touches the scroll view already delayed (`delaysContentTouches`).
    private func highlightDelay() -> TimeInterval {
        guard let timestamp = touchDownTimestamp, isInsideScrollView() else { return 0 }
        let elapsed = ProcessInfo.processInfo.systemUptime - timestamp
        return max(0, Self.scrollHighlightDelay - elapsed)
    }

    private func isInsideScrollView() -> Bool {
        var view = superview
        while let current = view {
            if let scrollView = current as? UIScrollView, scrollView.isScrollEnabled { return true }
            view = current.superview
        }
        return false
    }

    @objc private func showPendingHighlight() {
        guard isHighlighted else { return }
        didShowHighlightForTouch = true
        setHighlightVisible(true)
    }

    @objc private func hideFlashedHighlight() {
        isFlashingHighlight = false
        guard !isHighlighted else { return }
        setHighlightVisible(false)
    }

    /// Drives the press highlight from an enclosing collection-view cell.
    func setExternalHighlight(_ visible: Bool) {
        setHighlightVisible(visible)
    }

    private func setHighlightVisible(_ visible: Bool) {
        guard visible != isHighlightVisible else { return }
        isHighlightVisible = visible
        let target: Float = visible ? 1 : 0
        let current = highlightLayer.presentation()?.opacity ?? highlightLayer.opacity
        withoutImplicitAnimations { highlightLayer.opacity = target }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current
        fade.toValue = target
        fade.duration = visible ? RCMotion.pressDuration : RCMotion.releaseDuration
        fade.timingFunction = RCMotion.easeOut
        highlightLayer.add(fade, forKey: "opacity")
        groupHighlightHandler?(self, visible)
    }

    @objc private func handleTap() {
        if !didShowHighlightForTouch, !isHighlightVisible {
            // A quick tap inside a scroll view ended before the highlight delay: flash it.
            didShowHighlightForTouch = true
            isFlashingHighlight = true
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showPendingHighlight), object: nil)
            setHighlightVisible(true)
            perform(#selector(hideFlashedHighlight), with: nil, afterDelay: RCMotion.pressDuration, inModes: [.common])
        }
        if let haptic { RCHaptics.play(haptic) }
        onTap?()
    }

    // MARK: Layout

    private struct LayoutKey: Equatable {
        var width: CGFloat
        var category: UIContentSizeCategory
        var direction: UITraitEnvironmentLayoutDirection
        var trailingViewSize: CGSize
        var forcesStacking: Bool
    }

    private func invalidateLayoutCache() {
        layoutCache.removeAll(keepingCapacity: true)
        cachedBadgeSize = nil
    }

    private var trailingViewSize: CGSize {
        guard let trailingView, !trailingView.isHidden else { return .zero }
        let fitted = trailingView.sizeThatFits(CGSize(width: RCLayout.minimumHitTarget * 2, height: RCLayout.minimumHitTarget))
        if fitted.width > 0, fitted.height > 0 { return fitted }
        let intrinsic = trailingView.intrinsicContentSize
        return CGSize(width: max(0, intrinsic.width), height: max(0, intrinsic.height))
    }

    /// Set by `RCListGroupView` so all badge rows of a card share one layout.
    fileprivate var groupStacksBadges = false {
        didSet {
            guard groupStacksBadges != oldValue else { return }
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }
    }

    /// Cached layout at `width` for the row's current traits.
    func layout(forWidth width: CGFloat) -> Layout {
        layout(forWidth: width, forcesStacking: groupStacksBadges)
    }

    private func layout(forWidth width: CGFloat, forcesStacking: Bool) -> Layout {
        let key = LayoutKey(width: width, category: traitCollection.preferredContentSizeCategory, direction: traitCollection.layoutDirection, trailingViewSize: trailingViewSize, forcesStacking: forcesStacking)
        if let hit = layoutCache.first(where: { $0.key == key }) { return hit.layout }
        let badgeSize: CGSize
        if content.trailing.badgeValue == nil {
            badgeSize = .zero
        } else if let cachedBadgeSize {
            badgeSize = cachedBadgeSize
        } else {
            badgeSize = badge.sizeThatFits(.zero)
            cachedBadgeSize = badgeSize
        }
        let computed = Self.layout(for: content, width: width, traits: traitCollection, badgeSize: badgeSize, trailingViewSize: key.trailingViewSize, forcesStacking: forcesStacking)
        if layoutCache.count >= 6 { layoutCache.removeFirst() }
        layoutCache.append((key, computed))
        return computed
    }

    /// Whether this row's own content needs the stacked layout at `width`.
    fileprivate func requiresStacking(forWidth width: CGFloat) -> Bool {
        layout(forWidth: width, forcesStacking: false).isStacked
    }

    /// Computes the row geometry without a view (deterministic, testable).
    /// `forcesStacking` stacks a badge row even when it would fit inline.
    static func layout(for content: Content, width: CGFloat, traits: UITraitCollection, badgeSize: CGSize = .zero, trailingViewSize: CGSize = .zero, forcesStacking: Bool = false) -> Layout {
        let width = max(0, width)
        let hasTile = content.glyph != nil
        let captionText = content.trailing.captionText
        let hasBadge = content.trailing.badgeValue != nil || captionText != nil
        let resolvedBadgeSize: CGSize
        if content.trailing.badgeValue != nil {
            resolvedBadgeSize = badgeSize
        } else if let captionText {
            resolvedBadgeSize = CGSize(
                width: ListTextMetrics.naturalWidth(captionText, style: .caption, traits: traits, monospacedDigits: true),
                height: RCTypography.lineHeight(.caption, compatibleWith: traits)
            )
        } else {
            resolvedBadgeSize = .zero
        }
        let hasAccessory = content.trailing.accessoryGlyph != nil
        let hasTrailingView = trailingViewSize.width > 0
        let detail = content.detail.flatMap { $0.isEmpty ? nil : $0 }
        let accessory = detail == nil ? nil : content.detailAccessory.flatMap { $0.isEmpty ? nil : $0 }
        let titleLineHeight = RCTypography.lineHeight(.bodyStrong, compatibleWith: traits)
        // One line box for both detail fonts so switching to/from an address never changes the height.
        let detailLineHeight = max(RCTypography.lineHeight(.footnote, compatibleWith: traits), RCTypography.lineHeight(.monoSmall, compatibleWith: traits))
        let detailStyle: RCTextStyle = content.detailIsMonospaced ? .monoSmall : .footnote
        // Natural widths of the detail and " · accessory"; measured only when an accessory needs a split.
        var detailWidths: (detail: CGFloat, accessory: CGFloat, minimumAccessory: CGFloat)?
        func measuredDetailWidths() -> (detail: CGFloat, accessory: CGFloat, minimumAccessory: CGFloat) {
            if let detailWidths { return detailWidths }
            let measured: (detail: CGFloat, accessory: CGFloat, minimumAccessory: CGFloat)
            if let detail, let accessory {
                let full = detailAccessorySeparator + accessory
                let minimum = accessory.count > minimumAccessoryCharacters
                    ? ListTextMetrics.naturalWidth(detailAccessorySeparator + String(accessory.prefix(minimumAccessoryCharacters)) + "…", style: detailStyle, traits: traits)
                    : nil
                let accessoryWidth = ListTextMetrics.naturalWidth(full, style: detailStyle, traits: traits)
                measured = (ListTextMetrics.naturalWidth(detail, style: detailStyle, traits: traits), accessoryWidth, minimum ?? accessoryWidth)
            } else {
                measured = (detail.map { ListTextMetrics.naturalWidth($0, style: detailStyle, traits: traits) } ?? 0, 0, 0)
            }
            detailWidths = measured
            return measured
        }

        let textX = insets.left + (hasTile ? tileSide + RCSpace.md : 0)
        var cursor = width - insets.right
        var accessoryX: CGFloat = 0
        if hasAccessory {
            cursor -= accessorySide
            accessoryX = cursor
            cursor -= RCSpace.xs
        }
        var trailingViewX: CGFloat = 0
        if hasTrailingView {
            cursor -= trailingViewSize.width
            trailingViewX = cursor
            cursor -= RCSpace.sm
        }
        let stackedTextWidth = max(0, cursor - textX)
        let inlineTextWidth = hasBadge ? max(0, cursor - resolvedBadgeSize.width - RCSpace.sm - textX) : stackedTextWidth

        var isStacked = false
        var inlineTitleLines: Int?
        if hasBadge {
            if forcesStacking || traits.preferredContentSizeCategory.isAccessibilityCategory || inlineTextWidth < minimumInlineTextWidth {
                isStacked = true
            } else {
                let measuredLines = ListTextMetrics.lineCount(content.title, style: .bodyStrong, width: inlineTextWidth, traits: traits)
                inlineTitleLines = measuredLines
                if measuredLines > 2 {
                    isStacked = true
                } else if detail != nil {
                    let widths = measuredDetailWidths()
                    // The whole line counts: stacking beside a badge keeps the metadata visible too.
                    if widths.detail + widths.accessory > inlineTextWidth { isStacked = true }
                }
            }
        }

        let textWidth = isStacked ? stackedTextWidth : inlineTextWidth
        let measuredTitleLines: Int
        if !isStacked, let inlineTitleLines {
            measuredTitleLines = inlineTitleLines
        } else {
            measuredTitleLines = ListTextMetrics.lineCount(content.title, style: .bodyStrong, width: textWidth, traits: traits)
        }
        let titleLines = min(2, measuredTitleLines)
        let titleHeight = CGFloat(titleLines) * titleLineHeight
        var detailHeight = detailLineHeight
        if let detail, accessory == nil, content.detailLines > 1 {
            let lines = ListTextMetrics.lineCount(detail, style: detailStyle, width: textWidth, traits: traits)
            detailHeight = CGFloat(min(content.detailLines, lines)) * RCTypography.lineHeight(detailStyle, compatibleWith: traits)
            detailHeight = max(detailLineHeight, detailHeight)
        }
        let textHeight = titleHeight + (detail == nil ? 0 : detailSpacing + detailHeight)
        let columnHeight = textHeight + (isStacked ? stackedBadgeSpacing + resolvedBadgeSize.height : 0)
        let contentHeight = max(hasTile ? tileSide : 0, columnHeight, isStacked ? 0 : resolvedBadgeSize.height, trailingViewSize.height, accessorySide)
        let height = ceil(contentHeight + insets.top + insets.bottom)

        var tileFrame = CGRect.zero
        var titleFrame: CGRect
        var detailFrame = CGRect.zero
        var detailAccessoryFrame = CGRect.zero
        var badgeFrame = CGRect.zero
        if isStacked {
            let top = insets.top
            if hasTile { tileFrame = CGRect(x: insets.left, y: top, width: tileSide, height: tileSide) }
            titleFrame = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
            var y = titleFrame.maxY
            if detail != nil {
                detailFrame = CGRect(x: textX, y: y + detailSpacing, width: textWidth, height: detailHeight)
                y = detailFrame.maxY
            }
            badgeFrame = CGRect(x: textX, y: y + stackedBadgeSpacing, width: min(resolvedBadgeSize.width, textWidth), height: resolvedBadgeSize.height)
        } else {
            if hasTile { tileFrame = CGRect(x: insets.left, y: (height - tileSide) / 2, width: tileSide, height: tileSide) }
            let top = ((height - textHeight) / 2).rounded()
            titleFrame = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
            if detail != nil {
                detailFrame = CGRect(x: textX, y: titleFrame.maxY + detailSpacing, width: textWidth, height: detailHeight)
            }
            if hasBadge {
                badgeFrame = CGRect(x: cursor - resolvedBadgeSize.width, y: ((height - resolvedBadgeSize.height) / 2).rounded(), width: resolvedBadgeSize.width, height: resolvedBadgeSize.height)
            }
        }
        if detail != nil, accessory != nil {
            let widths = measuredDetailWidths()
            let split = detailSplit(detailWidth: widths.detail, accessoryWidth: widths.accessory, minimumAccessoryWidth: widths.minimumAccessory, available: textWidth)
            detailFrame.size.width = split.detail
            if split.accessory > 0 {
                detailAccessoryFrame = CGRect(x: detailFrame.maxX, y: detailFrame.minY, width: split.accessory, height: detailFrame.height)
            }
        }
        let trailingViewFrame = hasTrailingView
            ? CGRect(x: trailingViewX, y: ((height - trailingViewSize.height) / 2).rounded(), width: trailingViewSize.width, height: trailingViewSize.height)
            : .zero
        let accessoryFrame = hasAccessory
            ? CGRect(x: accessoryX, y: ((height - accessorySide) / 2).rounded(), width: accessorySide, height: accessorySide)
            : .zero

        var result = Layout(
            size: CGSize(width: width, height: height),
            isStacked: isStacked,
            titleLineCount: titleLines,
            tileFrame: tileFrame,
            titleFrame: titleFrame,
            detailFrame: detailFrame,
            detailAccessoryFrame: detailAccessoryFrame,
            badgeFrame: badgeFrame,
            trailingViewFrame: trailingViewFrame,
            accessoryFrame: accessoryFrame
        )
        if traits.layoutDirection == .rightToLeft {
            func mirror(_ rect: CGRect) -> CGRect {
                rect == .zero ? rect : CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
            }
            result.tileFrame = mirror(result.tileFrame)
            result.titleFrame = mirror(result.titleFrame)
            result.detailFrame = mirror(result.detailFrame)
            result.detailAccessoryFrame = mirror(result.detailAccessoryFrame)
            result.badgeFrame = mirror(result.badgeFrame)
            result.trailingViewFrame = mirror(result.trailingViewFrame)
            result.accessoryFrame = mirror(result.accessoryFrame)
        }
        return result
    }

    /// Fewest accessory characters worth showing before an ellipsis; below that it is dropped.
    static let minimumAccessoryCharacters = 5

    /// Widths of the detail and its accessory in a text column of `available`
    /// points. The accessory (including its separator) fits whole, truncates
    /// while at least `minimumAccessoryWidth` remains, or is dropped (0); the
    /// detail keeps its natural width and is shortened only when it alone
    /// does not fit. Without an accessory the detail spans the column.
    nonisolated static func detailSplit(detailWidth: CGFloat, accessoryWidth: CGFloat, minimumAccessoryWidth: CGFloat, available: CGFloat) -> (detail: CGFloat, accessory: CGFloat) {
        let available = max(0, available)
        guard accessoryWidth > 0 else { return (available, 0) }
        if detailWidth + accessoryWidth <= available { return (detailWidth, accessoryWidth) }
        guard detailWidth < available else { return (available, 0) }
        let remaining = available - detailWidth
        guard remaining >= min(minimumAccessoryWidth, accessoryWidth) else { return (available, 0) }
        return (detailWidth, remaining)
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: bounds.width > 0 ? layout(forWidth: bounds.width).size.height : Self.tileSide + Self.insets.top + Self.insets.bottom)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(forWidth: size.width).size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let resolved = layout(forWidth: bounds.width)
        withoutImplicitAnimations {
            highlightLayer.frame = bounds.insetBy(dx: 4, dy: 2)
            highlightLayer.cornerRadius = RCRadius.md
            highlightLayer.cornerCurve = .continuous
        }
        // Elements absent from the layout keep their last frame while they fade out.
        if content.glyph != nil { tile.frame = resolved.tileFrame }
        titleLabel.frame = resolved.titleFrame
        if content.detail != nil { detailLabel.frame = resolved.detailFrame }
        detailAccessoryLabel.isHidden = resolved.detailAccessoryFrame.width <= 0
        if !detailAccessoryLabel.isHidden { detailAccessoryLabel.frame = resolved.detailAccessoryFrame }
        if content.trailing.badgeValue != nil { badge.frame = resolved.badgeFrame }
        if content.trailing.captionText != nil { trailingCaptionLabel.frame = resolved.badgeFrame }
        trailingView?.frame = resolved.trailingViewFrame
        if content.trailing.accessoryGlyph != nil { accessoryIcon.frame = resolved.accessoryFrame }
    }
}

private extension RCListRow.Trailing {
    var badgeValue: (text: String, tone: RCStatusBadge.Tone, busy: Bool)? {
        switch self {
        case let .badge(text, tone, busy), let .badgeAndChevron(text, tone, busy): (text, tone, busy)
        case .none, .chevron, .plus, .caption, .captionAndChevron, .check: nil
        }
    }

    var captionText: String? {
        switch self {
        case let .caption(text), let .captionAndChevron(text): text.isEmpty ? nil : text
        case .none, .chevron, .plus, .badge, .badgeAndChevron, .check: nil
        }
    }

    var accessoryGlyph: RCIconGlyph? {
        switch self {
        case .chevron, .badgeAndChevron, .captionAndChevron: .chevronRight
        case .plus: .plus
        case .check: .check
        case .none, .badge, .caption: nil
        }
    }
}

/// Text measurement for row layout with explicit traits (no label instances).
@MainActor
enum ListTextMetrics {
    private static let maximumCachedUTF8Length = 256
    private static let maximumCacheEntries = 1024

    private struct WidthKey: Hashable {
        let text: String
        let style: RCTextStyle
        let category: UIContentSizeCategory
        let boldText: Bool
        let monospacedDigits: Bool
    }

    private struct LineCountKey: Hashable {
        let text: String
        let style: RCTextStyle
        let widthBits: UInt
        let category: UIContentSizeCategory
        let boldText: Bool
        let lineBreakMode: NSLineBreakMode
    }

    private static var widthCache: [WidthKey: CGFloat] = [:]
    private static var lineCountCache: [LineCountKey: Int] = [:]
    private static var memoryWarningObserver: NSObjectProtocol?

    private static func installMemoryWarningObserverIfNeeded() {
        guard memoryWarningObserver == nil else { return }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { invalidateCache() }
        }
    }

    static func invalidateCache() {
        widthCache.removeAll(keepingCapacity: false)
        lineCountCache.removeAll(keepingCapacity: false)
    }

    /// Width a single-line `RCLabel` needs to show `text` without truncating,
    /// rounded up to whole points (never below the pixel-rounded ink width).
    static func naturalWidth(_ text: String, style: RCTextStyle, traits: UITraitCollection, monospacedDigits: Bool = false) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let cacheable = text.utf8.count <= maximumCachedUTF8Length
        let key: WidthKey?
        if cacheable {
            let k = WidthKey(
                text: text,
                style: style,
                category: RCTypography.resolvedCategory(traits),
                boldText: traits.legibilityWeight == .bold,
                monospacedDigits: monospacedDigits
            )
            if let cached = widthCache[k] {
                return cached
            }
            key = k
        } else {
            key = nil
        }
        let width = ceil(attributed(text, style: style, traits: traits, monospacedDigits: monospacedDigits).size().width)
        if let key {
            installMemoryWarningObserverIfNeeded()
            if widthCache.count >= maximumCacheEntries {
                widthCache.removeAll(keepingCapacity: true)
            }
            widthCache[key] = width
        }
        return width
    }

    static func lineCount(_ text: String, style: RCTextStyle, width: CGFloat, traits: UITraitCollection, lineBreakMode: NSLineBreakMode = .byWordWrapping) -> Int {
        guard !text.isEmpty, width > 0 else { return 1 }
        let cacheable = text.utf8.count <= maximumCachedUTF8Length
        let key: LineCountKey?
        if cacheable {
            let k = LineCountKey(
                text: text,
                style: style,
                widthBits: width.bitPattern,
                category: RCTypography.resolvedCategory(traits),
                boldText: traits.legibilityWeight == .bold,
                lineBreakMode: lineBreakMode
            )
            if let cached = lineCountCache[k] {
                return cached
            }
            key = k
        } else {
            key = nil
        }
        let rect = attributed(text, style: style, traits: traits, lineBreakMode: lineBreakMode).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin],
            context: nil
        )
        let lineHeight = max(1, RCTypography.lineHeight(style, compatibleWith: traits))
        let lines = max(1, Int((rect.height / lineHeight).rounded()))
        if let key {
            installMemoryWarningObserverIfNeeded()
            if lineCountCache.count >= maximumCacheEntries {
                lineCountCache.removeAll(keepingCapacity: true)
            }
            lineCountCache[key] = lines
        }
        return lines
    }

    static func wrappingHeight(_ text: String, style: RCTextStyle, width: CGFloat, traits: UITraitCollection, lineBreakMode: NSLineBreakMode = .byWordWrapping) -> CGFloat {
        let lines = lineCount(text, style: style, width: width, traits: traits, lineBreakMode: lineBreakMode)
        return CGFloat(lines) * RCTypography.lineHeight(style, compatibleWith: traits)
    }

    /// Exactly the string `RCLabel` renders: uppercased overlines and no
    /// tracking after the last character. Measuring with that negative kern
    /// left in made widths a fraction short, and a label laid out at that
    /// width truncated ("Stat…").
    private static func attributed(_ text: String, style: RCTextStyle, traits: UITraitCollection, lineBreakMode: NSLineBreakMode = .byWordWrapping, monospacedDigits: Bool = false) -> NSAttributedString {
        RCTypography.attributedString(text, style: style, color: RCColor.text, lineBreakMode: lineBreakMode,
                                      compatibleWith: traits, monospacedDigits: monospacedDigits)
    }
}

/// Card that stacks row views with inset hairline separators and animates
/// insertions, removals, moves and its own height.
///
/// **Transitions.** `.rows` animates each inserted, removed and moved row.
/// `.replace` is for one state replacing another (loading skeleton → rows,
/// notice → rows): leaving rows fade out first, then the card reflows and
/// arriving rows fade in, so the two states never show at once. During the
/// fade-out the group still lays out (and reports the height of) the rows on
/// screen; `targetItemIDs` already names the rows it is moving to.
///
/// **Height changes.** The group never resizes itself; its host owns the
/// frame. Whenever `setItems` (or a row's `configure(_:animated:)`) changes
/// the fitted height, `onHeightChange` is called with the new height —
/// inside the group's `RCMotion.standard` animation when animated. Hosts
/// re-lay out there (`view.setNeedsLayout(); view.layoutIfNeeded()`), so the
/// card, its shadow, the moving rows and everything below the card share one
/// spring.
@MainActor
final class RCListGroupView: RCSurfaceView {
    struct Item {
        let id: String
        let view: UIView
        init(id: String, view: UIView) {
            self.id = id
            self.view = view
        }
    }

    /// Identity changes between two id lists (moves are survivors whose
    /// relative order changed).
    struct Diff: Equatable {
        var inserted: [String] = []
        var removed: [String] = []
        var moved: [String] = []

        var isEmpty: Bool { inserted.isEmpty && removed.isEmpty && moved.isEmpty }
    }

    /// Leading inset of separators (aligns with row text after the tile).
    var separatorInset: CGFloat = 12 + 40 + 12 { didSet { setNeedsLayout() } }
    private(set) var items: [Item] = []
    /// New fitted height; called inside the animation when animated (see type docs).
    var onHeightChange: ((CGFloat) -> Void)?
    /// True while skeleton rows from `showPlaceholder(rows:animated:)` are displayed.
    private(set) var isShowingPlaceholder = false

    enum Transition: Equatable, Sendable {
        /// Immediate.
        case none
        /// Rows insert, remove and move individually while the card springs.
        case rows
        /// Leaving rows fade out, then the card reflows and arriving rows fade in.
        case replace
    }

    /// Rows on screen, or the rows a running `.replace` is moving to.
    var targetItemIDs: [String] { (pendingReplacement?.items ?? items).map(\.id) }
    /// Whether the rows on screen, or those a running `.replace` is moving to, are skeletons.
    var isTargetPlaceholder: Bool { pendingReplacement?.isPlaceholder ?? isShowingPlaceholder }

    nonisolated static let replaceFadeOutDuration: TimeInterval = 0.09
    nonisolated static let replaceFadeInDuration: TimeInterval = 0.16

    private struct PendingReplacement {
        var items: [Item]
        var isPlaceholder: Bool
        let token: Int
        /// Rows fading out; any that are part of the final rows fade back in.
        var fading: [UIView]
    }

    private var pendingReplacement: PendingReplacement?
    private var replacementToken = 0

    private static let separatorTrailingInset: CGFloat = 14
    private static let placeholderPrefix = "rc.placeholder."
    /// Inserted rows start fading in once neighbors have mostly cleared their slot.
    private static let insertionFadeDelay: TimeInterval = 0.1
    private static let fadeInKey = "rc.fadeIn"
    private static let fadeOutKey = "rc.fadeOut"

    private var separators: [String: RCSeparator] = [:]
    private var departing: [ObjectIdentifier: Int] = [:]
    private var departureToken = 0
    private var highlightedIDs: Set<String> = []
    private var runningMoves = 0
    private var lifted: [ObjectIdentifier: UIView] = [:]

    init() {
        super.init(style: .card, cornerRadius: RCRadius.lg)
        contentInsets = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
    }

    /// A group showing `rows` skeleton rows (loading state).
    static func placeholder(rows: Int) -> RCListGroupView {
        let group = RCListGroupView()
        group.showPlaceholder(rows: rows, animated: false)
        return group
    }

    /// Replaces the content with `rows` skeleton rows sized like device rows.
    /// A later `setItems(_:animated:)` crossfades them into real rows.
    func showPlaceholder(rows: Int, animated: Bool) {
        showPlaceholder(rows: rows, transition: animated ? .rows : .none)
    }

    func showPlaceholder(rows: Int, transition: Transition) {
        let count = max(1, rows)
        let known = (pendingReplacement?.items ?? []) + items
        let placeholders = (0..<count).map { index -> Item in
            let id = Self.placeholderPrefix + String(index)
            let view = known.first(where: { $0.id == id })?.view ?? ListSkeletonRow(index: index)
            return Item(id: id, view: view)
        }
        performTransition(to: placeholders, placeholder: true, transition: transition)
    }

    /// Replaces the rows. Views are matched by identity: reused views move to
    /// their new position, new ones fade in, removed ones fade and shrink out.
    /// Ids must be unique (later duplicates are ignored). See the type docs
    /// for how the height change is animated.
    func setItems(_ newItems: [Item], animated: Bool) {
        setItems(newItems, transition: animated ? .rows : .none)
    }

    func setItems(_ newItems: [Item], transition: Transition) {
        performTransition(to: newItems, placeholder: false, transition: transition)
    }

    private func performTransition(to newItems: [Item], placeholder: Bool, transition: Transition) {
        let canAnimate = window != nil && bounds.width > 0
        if var pending = pendingReplacement {
            guard transition != .none, canAnimate else {
                cancelPendingReplacement()
                finish(newItems, placeholder: placeholder, animated: false, style: .rows)
                return
            }
            // The running fade-out covers this change: retarget it.
            pending.items = newItems
            pending.isPlaceholder = placeholder
            let leaving = leavingViews(for: newItems).filter { view in !pending.fading.contains { $0 === view } }
            pending.fading += leaving
            pendingReplacement = pending
            fadeOut(leaving)
            return
        }
        guard transition == .replace, canAnimate else {
            finish(newItems, placeholder: placeholder, animated: transition == .rows && canAnimate, style: .rows)
            return
        }
        let leaving = leavingViews(for: newItems)
        guard !leaving.isEmpty else {
            finish(newItems, placeholder: placeholder, animated: true, style: .replace)
            return
        }
        replacementToken += 1
        let token = replacementToken
        pendingReplacement = PendingReplacement(items: newItems, isPlaceholder: placeholder, token: token, fading: leaving)
        fadeOut(leaving)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.replaceFadeOutDuration) { [weak self] in
            MainActor.assumeIsolated { self?.completeReplacement(token: token) }
        }
    }

    private func finish(_ newItems: [Item], placeholder: Bool, animated: Bool, style: Transition) {
        apply(newItems, animated: animated, style: style)
        isShowingPlaceholder = placeholder
        updateGroupAccessibility()
    }

    /// Displayed rows (and their separators) that are not part of `newItems`.
    private func leavingViews(for newItems: [Item]) -> [UIView] {
        let staying = Set(newItems.map { ObjectIdentifier($0.view) })
        return items.map(\.view).filter { !staying.contains(ObjectIdentifier($0)) }
    }

    private func fadeOut(_ views: [UIView]) {
        guard !views.isEmpty else { return }
        let viewIDs = Set(views.map(ObjectIdentifier.init))
        let ids = Set(items.filter { viewIDs.contains(ObjectIdentifier($0.view)) }.map(\.id))
        let separatorViews = ids.compactMap { separators[$0] }
        for view in views {
            view.accessibilityElementsHidden = true
            view.isUserInteractionEnabled = false
        }
        // Render-server fades: a replacement touches several rows at once.
        for view in views + separatorViews {
            let from = view.layer.presentation()?.opacity ?? view.layer.opacity
            view.layer.removeAnimation(forKey: Self.fadeInKey)
            UIView.performWithoutAnimation { view.alpha = 0 }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = from
            fade.toValue = 0
            fade.duration = Self.replaceFadeOutDuration
            fade.timingFunction = RCMotion.easeIn
            view.layer.add(fade, forKey: Self.fadeOutKey)
        }
    }

    private func completeReplacement(token: Int) {
        guard let pending = pendingReplacement, pending.token == token else { return }
        pendingReplacement = nil
        let animated = window != nil && bounds.width > 0
        finish(pending.items, placeholder: pending.isPlaceholder, animated: animated, style: .replace)
        // Rows that faded out but belong to the final state come back with the arrivals.
        let final = Set(pending.items.map { ObjectIdentifier($0.view) })
        for view in pending.fading {
            view.isUserInteractionEnabled = true
            guard final.contains(ObjectIdentifier(view)) else { continue }
            view.accessibilityElementsHidden = false
            view.layer.removeAnimation(forKey: Self.fadeOutKey)
            view.alpha = 1
            if animated { Self.fadeIn(view, duration: Self.replaceFadeInDuration, delay: 0) }
        }
    }

    /// Stops a running `.replace` before its rows change; faded rows are restored.
    private func cancelPendingReplacement() {
        guard let pending = pendingReplacement else { return }
        pendingReplacement = nil
        for view in pending.fading {
            view.accessibilityElementsHidden = false
            view.isUserInteractionEnabled = true
            view.layer.removeAnimation(forKey: Self.fadeOutKey)
            view.alpha = 1
        }
        for separator in separators.values {
            separator.layer.removeAnimation(forKey: Self.fadeOutKey)
            separator.alpha = 1
        }
    }

    static func diff(from old: [String], to new: [String]) -> Diff {
        let oldIndex = Dictionary(old.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var diff = Diff()
        for change in new.difference(from: old).inferringMoves() {
            switch change {
            case let .insert(_, id, associated):
                if associated == nil { diff.inserted.append(id) } else { diff.moved.append(id) }
            case let .remove(_, id, associated):
                if associated == nil { diff.removed.append(id) }
            }
        }
        diff.removed.sort { (oldIndex[$0] ?? 0) < (oldIndex[$1] ?? 0) }
        return diff
    }

    private func apply(_ requested: [Item], animated requestedAnimation: Bool, style: Transition) {
        var seen = Set<String>()
        let newItems = requested.filter { seen.insert($0.id).inserted }
        let animated = requestedAnimation && window != nil && bounds.width > 0
        let oldItems = items
        let newViews = Set(newItems.map { ObjectIdentifier($0.view) })
        let oldViews = Set(oldItems.map { ObjectIdentifier($0.view) })

        items = newItems
        highlightedIDs.formIntersection(Set(newItems.map(\.id)))
        contentView.accessibilityElements = newItems.map(\.view)

        var arriving: [UIView] = []
        for item in newItems {
            let key = ObjectIdentifier(item.view)
            if departing.removeValue(forKey: key) != nil {
                item.view.accessibilityElementsHidden = false
                if animated {
                    RCMotion.animate(duration: RCMotion.quickDuration) {
                        item.view.alpha = 1
                        item.view.transform = .identity
                    }
                } else {
                    item.view.alpha = 1
                    item.view.transform = .identity
                }
            } else if !oldViews.contains(key) || item.view.superview !== contentView {
                contentView.insertSubview(item.view, at: 0)
                arriving.append(item.view)
            }
            attachHooks(to: item.view)
        }

        var removedAny = false
        for item in oldItems where !newViews.contains(ObjectIdentifier(item.view)) {
            removedAny = true
            detachHooks(from: item.view)
            // A replacement already faded its leaving rows out.
            depart(item.view, animated: animated && style != .replace)
        }

        let width = bounds.width - contentInsets.left - contentInsets.right
        let frames = rowFrames(width: max(0, width))
        if !arriving.isEmpty {
            let arrivingSet = Set(arriving.map(ObjectIdentifier.init))
            UIView.performWithoutAnimation {
                for (index, item) in newItems.enumerated() where arrivingSet.contains(ObjectIdentifier(item.view)) {
                    item.view.transform = .identity
                    item.view.frame = frames[index]
                    item.view.layoutIfNeeded()
                    item.view.alpha = 1
                }
            }
        }
        updateSeparators(frames: frames, animated: animated, style: style)

        let newHeight = ceil((frames.last?.maxY ?? 0) + contentInsets.top + contentInsets.bottom)
        let heightChanged = abs(newHeight - bounds.height) > 0.5
        let sameOrder = oldItems.count == newItems.count && zip(oldItems, newItems).allSatisfy {
            $0.id == $1.id && $0.view === $1.view
        }
        guard animated else {
            setNeedsLayout()
            if heightChanged { onHeightChange?(newHeight) }
            return
        }
        if sameOrder && arriving.isEmpty && !removedAny && !heightChanged {
            setNeedsLayout()
            return
        }
        if !sameOrder {
            let movedIDs = Set(Self.diff(from: oldItems.map(\.id), to: newItems.map(\.id)).moved)
            if !movedIDs.isEmpty {
                newItems.filter { movedIDs.contains($0.id) && oldViews.contains(ObjectIdentifier($0.view)) }.forEach(lift)
            }
        }
        beginMove()
        RCMotion.animate(RCMotion.standard, animations: {
            self.setNeedsLayout()
            self.layoutIfNeeded()
            if heightChanged { self.onHeightChange?(newHeight) }
        }, completion: { [weak self] _ in
            self?.endMove()
        })
        if style == .replace {
            arriving.forEach { Self.fadeIn($0, duration: Self.replaceFadeInDuration, delay: 0) }
        } else {
            arriving.forEach { Self.fadeIn($0, duration: RCMotion.releaseDuration, delay: RCMotion.reduceMotion ? 0 : Self.insertionFadeDelay) }
        }
    }

    /// A reordered row travels above its neighbors on the card color, so
    /// transparent rows never show through each other mid-flight.
    private func lift(_ item: Item) {
        let view = item.view
        let key = ObjectIdentifier(view)
        guard lifted[key] != nil || (view.backgroundColor == nil && view.layer.backgroundColor == nil) else { return }
        lifted[key] = view
        withoutImplicitAnimations {
            view.layer.backgroundColor = RCColor.elevated.cgColor(for: self)
            view.layer.cornerRadius = RCRadius.md
            view.layer.cornerCurve = .continuous
        }
        contentView.bringSubviewToFront(view)
        if let separator = separators[item.id] { contentView.bringSubviewToFront(separator) }
    }

    /// Returns lifted rows to rest once every overlapping move has finished.
    private func settleLiftedRows() {
        for view in lifted.values {
            withoutImplicitAnimations {
                view.layer.backgroundColor = nil
                view.layer.cornerRadius = 0
            }
            if view.superview === contentView { contentView.sendSubviewToBack(view) }
        }
        lifted.removeAll()
    }

    /// Render-server fade that holds the start value through the delay
    /// (`UIViewPropertyAnimator` with a delay would show the final alpha first).
    private static func fadeIn(_ view: UIView, duration: TimeInterval, delay: TimeInterval) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = view.layer.opacity
        fade.duration = duration
        fade.timingFunction = RCMotion.easeOut
        fade.beginTime = view.layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        fade.fillMode = .backwards
        view.layer.add(fade, forKey: fadeInKey)
    }

    private func depart(_ view: UIView, animated: Bool) {
        guard animated else {
            view.removeFromSuperview()
            view.alpha = 1
            view.transform = .identity
            return
        }
        departureToken += 1
        let token = departureToken
        let key = ObjectIdentifier(view)
        departing[key] = token
        view.accessibilityElementsHidden = true
        if view.layer.animation(forKey: Self.fadeInKey) != nil {
            // Removed while still fading in: continue from what is on screen.
            view.alpha = CGFloat(view.layer.presentation()?.opacity ?? 0)
            view.layer.removeAnimation(forKey: Self.fadeInKey)
        }
        RCMotion.animate(duration: RCMotion.quickDuration, animations: {
            view.alpha = 0
            if !RCMotion.reduceMotion { view.transform = CGAffineTransform(scaleX: 0.96, y: 0.96) }
        }, completion: { [weak self] _ in
            guard let self, self.departing[key] == token else { return }
            self.departing[key] = nil
            view.removeFromSuperview()
            view.alpha = 1
            view.transform = .identity
            view.accessibilityElementsHidden = false
        })
    }

    /// Clips departing rows to the card while it shrinks.
    private func beginMove() {
        runningMoves += 1
        contentView.clipsToBounds = true
    }

    private func endMove() {
        runningMoves = max(0, runningMoves - 1)
        guard runningMoves == 0 else { return }
        contentView.clipsToBounds = false
        settleLiftedRows()
    }

    private func attachHooks(to view: UIView) {
        guard let row = view as? RCListGroupRow else { return }
        row.groupHighlightHandler = { [weak self] row, visible in self?.rowHighlightChanged(row, visible: visible) }
        row.groupSizeHandler = { [weak self] _, animated in self?.rowSizeChanged(animated: animated) }
    }

    private func detachHooks(from view: UIView) {
        if let row = view as? RCListGroupRow {
            row.groupHighlightHandler = nil
            row.groupSizeHandler = nil
        }
        if let listRow = view as? RCListRow {
            listRow.groupStacksBadges = false
        }
    }

    private func rowHighlightChanged(_ row: UIView, visible: Bool) {
        guard let id = items.first(where: { $0.view === row })?.id else { return }
        if visible { highlightedIDs.insert(id) } else { highlightedIDs.remove(id) }
        let duration = visible ? RCMotion.pressDuration : RCMotion.releaseDuration
        let targets = separatorAlphaTargets()
        RCMotion.animate(duration: duration) {
            for (separator, alpha) in targets { separator.alpha = alpha }
        }
    }

    private func rowSizeChanged(animated: Bool) {
        let newHeight = fittedHeight(width: bounds.width)
        let heightChanged = abs(newHeight - bounds.height) > 0.5
        guard animated, window != nil else {
            setNeedsLayout()
            if heightChanged { onHeightChange?(newHeight) }
            return
        }
        beginMove()
        RCMotion.animate(RCMotion.standard, animations: {
            self.setNeedsLayout()
            self.layoutIfNeeded()
            if heightChanged { self.onHeightChange?(newHeight) }
        }, completion: { [weak self] _ in
            self?.endMove()
        })
    }

    // MARK: Separators

    private func updateSeparators(frames: [CGRect], animated: Bool, style: Transition = .rows) {
        let needed = items.dropLast().map(\.id)
        let neededSet = Set(needed)
        for (id, separator) in separators where !neededSet.contains(id) {
            separators[id] = nil
            if animated {
                RCMotion.animate(duration: RCMotion.quickDuration, animations: { separator.alpha = 0 }, completion: { _ in
                    separator.removeFromSuperview()
                })
            } else {
                separator.removeFromSuperview()
            }
        }
        var created: [RCSeparator] = []
        for (index, id) in needed.enumerated() where separators[id] == nil {
            let separator = RCSeparator()
            contentView.addSubview(separator)
            separators[id] = separator
            UIView.performWithoutAnimation {
                separator.frame = separatorFrame(below: frames[index], width: frames[index].width)
            }
            created.append(separator)
        }
        let targets = separatorAlphaTargets()
        let createdSet = Set(created.map(ObjectIdentifier.init))
        UIView.performWithoutAnimation {
            for (separator, alpha) in targets where createdSet.contains(ObjectIdentifier(separator)) { separator.alpha = alpha }
        }
        if animated {
            if style == .replace {
                created.forEach { Self.fadeIn($0, duration: Self.replaceFadeInDuration, delay: 0) }
            } else {
                created.forEach { Self.fadeIn($0, duration: RCMotion.quickDuration, delay: RCMotion.reduceMotion ? 0 : Self.insertionFadeDelay) }
            }
            RCMotion.animate(duration: RCMotion.quickDuration) {
                for (separator, alpha) in targets where !createdSet.contains(ObjectIdentifier(separator)) { separator.alpha = alpha }
            }
        } else {
            for (separator, alpha) in targets { separator.alpha = alpha }
        }
    }

    /// Separators beside a highlighted row disappear, like iOS lists.
    private func separatorAlphaTargets() -> [(RCSeparator, CGFloat)] {
        guard items.count > 1 else { return [] }
        return (0..<(items.count - 1)).compactMap { index in
            let id = items[index].id
            guard let separator = separators[id] else { return nil }
            let hidden = highlightedIDs.contains(id) || highlightedIDs.contains(items[index + 1].id)
            return (separator, hidden ? 0 : 1)
        }
    }

    private func separatorFrame(below rowFrame: CGRect, width: CGFloat) -> CGRect {
        let hairline = RCLayout.hairline
        let length = max(0, width - separatorInset - Self.separatorTrailingInset)
        let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? Self.separatorTrailingInset : separatorInset
        return CGRect(x: x, y: RCLayout.pixelAligned(rowFrame.maxY - hairline), width: length, height: hairline)
    }

    // MARK: Layout

    private func rowFrames(width: CGFloat) -> [CGRect] {
        updateSharedStacking(width: width)
        var y: CGFloat = 0
        return items.map { item in
            let height = ceil(item.view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
            defer { y += height }
            return CGRect(x: 0, y: y, width: width, height: height)
        }
    }

    /// A card reads as one table: when any badge row must stack (large text,
    /// narrow column, long address), every badge row stacks, so statuses line
    /// up in one place instead of alternating between two.
    private func updateSharedStacking(width: CGFloat) {
        var rowCount = 0
        for item in items where item.view is RCListRow {
            rowCount += 1
        }
        guard rowCount > 1, width > 0 else {
            if rowCount > 0 {
                for item in items {
                    if let row = item.view as? RCListRow { row.groupStacksBadges = false }
                }
            }
            return
        }
        var stacks = false
        for item in items {
            if let row = item.view as? RCListRow, row.requiresStacking(forWidth: width) {
                stacks = true
                break
            }
        }
        for item in items {
            if let row = item.view as? RCListRow { row.groupStacksBadges = stacks }
        }
    }

    private func fittedHeight(width: CGFloat) -> CGFloat {
        let inner = max(0, width - contentInsets.left - contentInsets.right)
        let rows = rowFrames(width: inner).last?.maxY ?? 0
        return ceil(rows + contentInsets.top + contentInsets.bottom)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: fittedHeight(width: size.width))
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory else { return }
        // Rows re-measure during this trait pass; report the new height once it settles.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.bounds.width > 0 else { return }
                let height = self.fittedHeight(width: self.bounds.width)
                if abs(height - self.bounds.height) > 0.5 { self.onHeightChange?(height) }
            }
        }
    }

    override func layoutSubviews() {
        let shadowLayers = [layer] + (layer.sublayers ?? []).filter { $0 !== contentView.layer && $0.shadowPath != nil }
        let oldPaths = shadowLayers.map(\.shadowPath)
        super.layoutSubviews()
        let frames = rowFrames(width: contentView.bounds.width)
        for (index, item) in items.enumerated() {
            let frame = frames[index]
            item.view.bounds = CGRect(origin: item.view.bounds.origin, size: frame.size)
            item.view.center = CGPoint(x: frame.midX, y: frame.midY)
            if index < items.count - 1, let separator = separators[item.id] {
                separator.frame = separatorFrame(below: frame, width: frame.width)
            }
        }
        animateShadowPaths(of: shadowLayers, from: oldPaths)
    }

    /// `RCSurfaceView` sets shadow paths without actions; when the card's
    /// size is animating, run the paths on the same timing so the shadow
    /// never detaches from the card.
    private func animateShadowPaths(of layers: [CALayer], from oldPaths: [CGPath?]) {
        guard let sizeAnimation = (layer.animation(forKey: "bounds.size") ?? layer.animation(forKey: "bounds")) as? CABasicAnimation else { return }
        for (target, oldPath) in zip(layers, oldPaths) {
            guard let oldPath, let newPath = target.shadowPath, oldPath != newPath else { continue }
            guard let animation = sizeAnimation.copy() as? CABasicAnimation else { continue }
            animation.keyPath = "shadowPath"
            animation.isAdditive = false
            animation.fromValue = target.presentation()?.shadowPath ?? oldPath
            animation.toValue = newPath
            target.add(animation, forKey: "rc.shadowPath")
        }
    }

    private func updateGroupAccessibility() {
        isAccessibilityElement = isShowingPlaceholder
        accessibilityLabel = isShowingPlaceholder ? "Loading" : nil
        accessibilityTraits = isShowingPlaceholder ? .updatesFrequently : .none
    }
}

/// Skeleton stand-in for a device row. Geometry comes from `RCListRow.layout`
/// for a representative device row, so loading never changes the card height
/// (including the stacked layout at accessibility sizes).
@MainActor
final class ListSkeletonRow: RCView {
    private let tile = RCSkeletonView()
    private let titleBar = RCSkeletonView()
    private let detailBar = RCSkeletonView()
    private let badgePill = RCSkeletonView()
    /// Hidden real badge, measured with this row's traits.
    private let badgeProbe = RCStatusBadge(text: "Online", tone: .neutral)
    private let titleFraction: CGFloat
    private let detailFraction: CGFloat
    private var cachedLayout: (width: CGFloat, category: UIContentSizeCategory, layout: RCListRow.Layout)?

    private static let sample = RCListRow.Content(
        title: "Device",
        detail: "192.168.1.20:8080",
        detailIsMonospaced: true,
        glyph: .tabletSmartphone,
        trailing: .badgeAndChevron(text: "Online", tone: .neutral, busy: false)
    )

    init(index: Int) {
        let titles: [CGFloat] = [0.52, 0.38, 0.46]
        let details: [CGFloat] = [0.34, 0.44, 0.28]
        titleFraction = titles[index % titles.count]
        detailFraction = details[index % details.count]
        super.init(frame: .zero)
    }

    override func setUp() {
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        tile.cornerRadius = RCListRow.tileSide * 0.28
        titleBar.cornerRadius = RCRadius.xs
        detailBar.cornerRadius = RCRadius.xs
        badgePill.cornerRadius = RCRadius.lg
        badgeProbe.isHidden = true
        [tile, titleBar, detailBar, badgePill, badgeProbe].forEach(addSubview)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        cachedLayout = nil
    }

    private func layout(width: CGFloat) -> RCListRow.Layout {
        let category = traitCollection.preferredContentSizeCategory
        if let cachedLayout, cachedLayout.width == width, cachedLayout.category == category { return cachedLayout.layout }
        let computed = RCListRow.layout(for: Self.sample, width: width, traits: traitCollection, badgeSize: badgeProbe.sizeThatFits(.zero))
        cachedLayout = (width, category, computed)
        return computed
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(width: size.width).size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let resolved = layout(width: bounds.width)
        let titleLine = RCTypography.lineHeight(.bodyStrong, compatibleWith: traitCollection)
        let barHeight = (titleLine * 0.55).rounded()
        let detailHeight = (resolved.detailFrame.height * 0.5).rounded()
        tile.frame = resolved.tileFrame
        titleBar.frame = CGRect(x: resolved.titleFrame.minX, y: resolved.titleFrame.minY + (titleLine - barHeight) / 2, width: resolved.titleFrame.width * titleFraction, height: barHeight)
        detailBar.frame = CGRect(x: resolved.detailFrame.minX, y: resolved.detailFrame.midY - detailHeight / 2, width: resolved.detailFrame.width * detailFraction, height: detailHeight)
        badgePill.frame = resolved.badgeFrame.insetBy(dx: 0, dy: 2)
        if effectiveUserInterfaceLayoutDirection == .rightToLeft {
            for bar in [titleBar, detailBar] {
                // Layout frames are already mirrored; anchor the shortened bars to the leading (right) edge.
                let full = bar === titleBar ? resolved.titleFrame : resolved.detailFrame
                bar.frame.origin.x = full.maxX - bar.frame.width
            }
        }
    }
}

/// Shared scroll-aware press highlight for interactive list rows inside cards
/// (`RCToggleRow`, `RCCheckRow`, `RCKeyValueRow`), matching `RCListRow`'s timing
/// and separator-hiding contract.
@MainActor
final class RCRowHighlight: NSObject {
    private weak var host: UIControl?
    private let highlightLayer = CALayer()
    private var touchDownTimestamp: TimeInterval?
    private var didShowHighlightForTouch = false
    private var isFlashingHighlight = false
    private(set) var isVisible = false
    var onVisibilityChange: ((Bool) -> Void)?

    init(host: UIControl) {
        self.host = host
        super.init()
        highlightLayer.opacity = 0
        host.layer.insertSublayer(highlightLayer, at: 0)
    }

    func updateAppearance() {
        guard let host else { return }
        withoutImplicitAnimations {
            highlightLayer.backgroundColor = RCColor.pressWash.cgColor(for: host)
        }
    }

    func layout(in bounds: CGRect) {
        withoutImplicitAnimations {
            highlightLayer.frame = bounds.insetBy(dx: 4, dy: 2)
            highlightLayer.cornerRadius = RCRadius.md
            highlightLayer.cornerCurve = .continuous
        }
    }

    func touchesBegan(_ touches: Set<UITouch>) {
        touchDownTimestamp = touches.first?.timestamp
        didShowHighlightForTouch = false
    }

    func setHighlighted(_ highlighted: Bool, enabled: Bool) {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showPendingHighlight), object: nil)
        guard enabled else {
            cancel()
            return
        }
        if highlighted {
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideFlashedHighlight), object: nil)
            isFlashingHighlight = false
            let delay = highlightDelay()
            touchDownTimestamp = nil
            if delay <= 0 {
                showPendingHighlight()
            } else {
                perform(#selector(showPendingHighlight), with: nil, afterDelay: delay, inModes: [.common])
            }
        } else if !isFlashingHighlight {
            setVisible(false)
        }
    }

    /// Brief flash when a quick tap inside a scroll view ends before the scroll delay.
    func flashIfNeeded() {
        guard !didShowHighlightForTouch, !isVisible else { return }
        didShowHighlightForTouch = true
        isFlashingHighlight = true
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showPendingHighlight), object: nil)
        setVisible(true)
        perform(#selector(hideFlashedHighlight), with: nil, afterDelay: RCMotion.pressDuration, inModes: [.common])
    }

    func cancel() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showPendingHighlight), object: nil)
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideFlashedHighlight), object: nil)
        touchDownTimestamp = nil
        isFlashingHighlight = false
        setVisible(false)
    }

    private func highlightDelay() -> TimeInterval {
        guard let timestamp = touchDownTimestamp, isInsideScrollView() else { return 0 }
        let elapsed = ProcessInfo.processInfo.systemUptime - timestamp
        return max(0, RCListRow.scrollHighlightDelay - elapsed)
    }

    private func isInsideScrollView() -> Bool {
        var view = host?.superview
        while let current = view {
            if let scrollView = current as? UIScrollView, scrollView.isScrollEnabled { return true }
            view = current.superview
        }
        return false
    }

    @objc private func showPendingHighlight() {
        guard host?.isHighlighted == true else { return }
        didShowHighlightForTouch = true
        setVisible(true)
    }

    @objc private func hideFlashedHighlight() {
        isFlashingHighlight = false
        guard host?.isHighlighted != true else { return }
        setVisible(false)
    }

    private func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        let target: Float = visible ? 1 : 0
        let current = highlightLayer.presentation()?.opacity ?? highlightLayer.opacity
        withoutImplicitAnimations { highlightLayer.opacity = target }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current
        fade.toValue = target
        fade.duration = visible ? RCMotion.pressDuration : RCMotion.releaseDuration
        fade.timingFunction = RCMotion.easeOut
        highlightLayer.add(fade, forKey: "opacity")
        onVisibilityChange?(visible)
    }
}

