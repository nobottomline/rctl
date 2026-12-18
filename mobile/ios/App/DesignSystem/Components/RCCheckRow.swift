import UIKit

/// Multi-select row with a token-styled checkbox, title, optional secondary
/// line (e.g. a group name), and optional trailing caption (e.g.
/// "Device update required").
///
/// Supports three availability states:
/// - `.enabled`: interactive in both checked and unchecked states.
/// - `.disabled`: muted and never toggleable.
/// - `.disabledRemovable`: muted and toggleable only while checked (once
///   unchecked, it cannot be selected again).
///
/// Shares `RCListRow`'s metrics and participates in `RCListGroupView`.
@MainActor
final class RCCheckRow: RCControl, RCListGroupRow {
    enum Availability: Equatable, Sendable {
        /// Normal interactive row.
        case enabled
        /// Muted; cannot be checked or unchecked.
        case disabled
        /// Muted; can be unchecked while selected, cannot be re-selected once unchecked.
        case disabledRemovable
    }

    struct Content: Equatable, Sendable {
        var title: String
        var detail: String?
        var trailingCaption: String?
        var isChecked = false
        var availability: Availability = .enabled
        /// Optional VoiceOver hint override when the row is unavailable or removable-only.
        var disabledHint: String?

        init(
            title: String,
            detail: String? = nil,
            trailingCaption: String? = nil,
            isChecked: Bool = false,
            availability: Availability = .enabled,
            disabledHint: String? = nil
        ) {
            self.title = title
            self.detail = detail
            self.trailingCaption = trailingCaption
            self.isChecked = isChecked
            self.availability = availability
            self.disabledHint = disabledHint
        }
    }

    /// Resolved geometry of a check row for one width and trait environment.
    struct Layout: Equatable {
        var size: CGSize
        var isStacked: Bool
        var checkBoxFrame: CGRect
        var titleFrame: CGRect
        var detailFrame: CGRect
        var trailingCaptionFrame: CGRect
    }

    private(set) var content: Content
    /// Called once per user-initiated toggle with the new `isChecked` value.
    var onToggle: ((Bool) -> Void)?
    var haptic: RCHaptics.Kind? = .selection
    /// Optional VoiceOver hint used when the row is enabled.
    var accessibilityHintText: String? {
        didSet { updateAccessibility() }
    }

    var title: String {
        get { content.title }
        set {
            var next = content
            next.title = newValue
            configure(next, animated: false)
        }
    }

    var detail: String? {
        get { content.detail }
        set {
            var next = content
            next.detail = newValue
            configure(next, animated: false)
        }
    }

    var trailingCaption: String? {
        get { content.trailingCaption }
        set {
            var next = content
            next.trailingCaption = newValue
            configure(next, animated: false)
        }
    }

    var isChecked: Bool {
        get { content.isChecked }
        set { setChecked(newValue, animated: false) }
    }

    var availability: Availability {
        get { content.availability }
        set {
            var next = content
            next.availability = newValue
            configure(next, animated: false)
        }
    }

    var disabledHint: String? {
        get { content.disabledHint }
        set {
            var next = content
            next.disabledHint = newValue
            configure(next, animated: false)
        }
    }

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            applyVisualState(animated: false)
            updateAccessibility()
            if !canToggle { highlight?.cancel() }
        }
    }

    /// Whether tapping this row currently changes its checked state.
    var canToggle: Bool {
        guard isEnabled else { return false }
        switch content.availability {
        case .enabled: return true
        case .disabled: return false
        case .disabledRemovable: return content.isChecked
        }
    }

    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    static let insets = RCListRow.insets
    static let checkBoxSide: CGFloat = 22
    /// Leading inset aligning `RCListGroupView` separators with the row text.
    static let textLeadingInset: CGFloat = insets.left + checkBoxSide + RCSpace.md
    private static let detailSpacing: CGFloat = 2
    private static let stackedCaptionSpacing: CGFloat = 4
    private static let checkGlyphSize: CGFloat = 13

    private let checkBoxView = UIView()
    private let checkIcon = RCIconView(.check, pointSize: RCCheckRow.checkGlyphSize, strokeWidth: 2.5)
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let detailLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let trailingCaptionLabel = RCLabel(style: .caption, color: RCColor.textTertiary, lines: 0)
    private var highlight: RCRowHighlight?
    private var layoutCache: [(key: LayoutKey, layout: Layout)] = []
    private var hasConfigured = false

    init(
        title: String,
        detail: String? = nil,
        trailingCaption: String? = nil,
        isChecked: Bool = false,
        availability: Availability = .enabled
    ) {
        let initial = Content(
            title: title,
            detail: detail,
            trailingCaption: trailingCaption,
            isChecked: isChecked,
            availability: availability
        )
        self.content = initial
        super.init(frame: .zero)
        configure(initial, animated: false)
    }

    init(content: Content) {
        self.content = content
        super.init(frame: .zero)
        configure(content, animated: false)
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

        checkBoxView.isUserInteractionEnabled = false
        checkBoxView.isAccessibilityElement = false
        checkBoxView.applyCornerRadius(RCRadius.xs)
        checkBoxView.addSubview(checkIcon)
        addSubview(checkBoxView)

        titleLabel.lineBreakMode = .byTruncatingTail
        for view in [titleLabel, detailLabel, trailingCaptionLabel] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        trailingCaptionLabel.isHidden = true

        addTapAction { [weak self] in self?.handleTap() }
    }

    // MARK: State & content

    /// Programmatically sets `isChecked` without invoking `onToggle`.
    func setChecked(_ checked: Bool, animated: Bool) {
        var next = content
        next.isChecked = checked
        configure(next, animated: animated)
    }

    func configure(_ content: Content, animated: Bool = false) {
        let old = self.content
        guard content != old || !hasConfigured else { return }
        let animate = animated && hasConfigured && window != nil && bounds.width > 0
        let firstConfigure = !hasConfigured
        hasConfigured = true
        self.content = content

        titleLabel.text = content.title
        detailLabel.text = content.detail
        detailLabel.isHidden = content.detail?.isEmpty != false
        trailingCaptionLabel.text = content.trailingCaption
        trailingCaptionLabel.isHidden = content.trailingCaption?.isEmpty != false

        applyVisualState(animated: animate && (old.isChecked != content.isChecked || old.availability != content.availability))
        if animate, !old.isChecked, content.isChecked {
            animateCheckIn()
        }
        if !canToggle {
            highlight?.cancel()
        }
        updateAccessibility()

        let layoutAffectsGeometry = firstConfigure
            || old.title != content.title
            || old.detail != content.detail
            || old.trailingCaption != content.trailingCaption
        guard layoutAffectsGeometry else { return }

        let oldHeight = bounds.height
        invalidateLayoutCache()
        setNeedsLayout()
        invalidateIntrinsicContentSize()
        guard bounds.width > 0 else { return }
        let newLayout = layout(forWidth: bounds.width)
        if let groupSizeHandler {
            groupSizeHandler(self, animate)
            return
        }
        if abs(newLayout.size.height - oldHeight) > 0.5 {
            superview?.setNeedsLayout()
        }
    }

    private var isMuted: Bool {
        !isEnabled || content.availability != .enabled
    }

    private func applyVisualState(animated: Bool) {
        let checked = content.isChecked
        let muted = isMuted
        titleLabel.color = muted ? RCColor.textSecondary : RCColor.text
        detailLabel.color = RCColor.textTertiary
        trailingCaptionLabel.color = RCColor.textTertiary

        let boxFill: UIColor
        let boxBorder: UIColor
        let borderWidth: CGFloat
        let iconTint: UIColor
        if muted {
            boxFill = RCColor.surfaceSunken
            boxBorder = checked ? RCColor.lineStrong : RCColor.line
            borderWidth = 1
            iconTint = RCColor.textTertiary
        } else if checked {
            boxFill = RCColor.accent
            boxBorder = RCColor.accent
            borderWidth = 0
            iconTint = RCColor.onAccent
        } else {
            boxFill = RCColor.elevated
            boxBorder = RCColor.lineStrong
            borderWidth = 1.5
            iconTint = RCColor.onAccent
        }

        let duration = animated ? (RCMotion.reduceMotion ? RCMotion.reducedDuration : RCMotion.quickDuration) : 0
        RCLayerAnimation.set(checkBoxView.layer, "backgroundColor", to: boxFill.cgColor(for: self), duration: duration)
        RCLayerAnimation.set(checkBoxView.layer, "borderColor", to: boxBorder.cgColor(for: self), duration: duration)
        withoutImplicitAnimations {
            checkBoxView.layer.borderWidth = borderWidth
        }
        checkIcon.tintColor = iconTint
        if animated {
            RCMotion.animate(duration: RCMotion.quickDuration) {
                self.checkIcon.alpha = checked ? 1 : 0
            }
        } else {
            checkIcon.alpha = checked ? 1 : 0
        }
    }

    private func animateCheckIn() {
        guard !RCMotion.reduceMotion else { return }
        checkIcon.drawIn(duration: 0.22)
        checkBoxView.transform = CGAffineTransform(scaleX: 0.86, y: 0.86)
        RCMotion.animate(RCMotion.bouncy) {
            self.checkBoxView.transform = .identity
        }
    }

    override func updateAppearance() {
        highlight?.updateAppearance()
        applyVisualState(animated: false)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory
            || traitCollection.layoutDirection != previousTraitCollection?.layoutDirection {
            invalidateLayoutCache()
        }
        super.traitCollectionDidChange(previousTraitCollection)
    }

    // MARK: Interaction

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard canToggle else { return }
        highlight?.touchesBegan(touches)
        if let haptic { RCHaptics.prepare(haptic) }
        super.touchesBegan(touches, with: event)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            highlight?.setHighlighted(isHighlighted, enabled: canToggle)
        }
    }

    private func handleTap() {
        guard canToggle else { return }
        highlight?.flashIfNeeded()
        if let haptic { RCHaptics.play(haptic) }
        let next = !content.isChecked
        setChecked(next, animated: window != nil)
        sendActions(for: .valueChanged)
        onToggle?(next)
    }

    // MARK: Accessibility

    private func updateAccessibility() {
        accessibilityLabel = content.title
        let state = content.isChecked ? "Checked" : "Unchecked"
        let parts = [content.detail, content.trailingCaption, state]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        accessibilityValue = parts.joined(separator: ", ")

        var traits: UIAccessibilityTraits = .button
        if content.isChecked { traits.insert(.selected) }
        if !canToggle { traits.insert(.notEnabled) }
        accessibilityTraits = traits

        if !isEnabled || content.availability == .disabled {
            if let custom = content.disabledHint, !custom.isEmpty {
                accessibilityHint = custom
            } else if let caption = content.trailingCaption, !caption.isEmpty {
                accessibilityHint = "Unavailable. \(caption)"
            } else {
                accessibilityHint = "Unavailable"
            }
        } else if content.availability == .disabledRemovable {
            if let custom = content.disabledHint, !custom.isEmpty {
                accessibilityHint = custom
            } else if content.isChecked {
                accessibilityHint = "Double-tap to remove. Cannot be selected again while unavailable."
            } else if let caption = content.trailingCaption, !caption.isEmpty {
                accessibilityHint = "Unavailable. \(caption)"
            } else {
                accessibilityHint = "Unavailable"
            }
        } else {
            accessibilityHint = accessibilityHintText
        }
    }

    override func accessibilityActivate() -> Bool {
        guard canToggle else { return false }
        handleTap()
        return true
    }

    // MARK: Layout

    private struct LayoutKey: Equatable {
        var width: CGFloat
        var category: UIContentSizeCategory
        var direction: UITraitEnvironmentLayoutDirection
    }

    private func invalidateLayoutCache() {
        layoutCache.removeAll(keepingCapacity: true)
    }

    func layout(forWidth width: CGFloat) -> Layout {
        let key = LayoutKey(
            width: width,
            category: traitCollection.preferredContentSizeCategory,
            direction: traitCollection.layoutDirection
        )
        if let hit = layoutCache.first(where: { $0.key == key }) { return hit.layout }
        let computed = Self.layout(for: content, width: width, traits: traitCollection)
        if layoutCache.count >= 6 { layoutCache.removeFirst() }
        layoutCache.append((key, computed))
        return computed
    }

    /// Computes row geometry without a view (deterministic, testable).
    static func layout(for content: Content, width: CGFloat, traits: UITraitCollection) -> Layout {
        let width = max(0, width)
        let detail = content.detail.flatMap { $0.isEmpty ? nil : $0 }
        let caption = content.trailingCaption.flatMap { $0.isEmpty ? nil : $0 }

        let textX = insets.left + checkBoxSide + RCSpace.md
        let fullTextWidth = max(0, width - textX - insets.right)
        let captionLineHeight = RCTypography.lineHeight(.caption, compatibleWith: traits)
        let captionNaturalWidth = caption.map { ListTextMetrics.naturalWidth($0, style: .caption, traits: traits) } ?? 0

        let inlineTextWidth: CGFloat
        if caption != nil {
            inlineTextWidth = max(0, fullTextWidth - captionNaturalWidth - RCSpace.sm)
        } else {
            inlineTextWidth = fullTextWidth
        }

        var isStacked = false
        if caption != nil {
            if traits.preferredContentSizeCategory.isAccessibilityCategory
                || inlineTextWidth < RCListRow.minimumInlineTextWidth
                || captionNaturalWidth > fullTextWidth * 0.48 {
                isStacked = true
            } else if ListTextMetrics.lineCount(content.title, style: .bodyStrong, width: inlineTextWidth, traits: traits) > 2 {
                isStacked = true
            }
        }

        let textWidth = isStacked ? fullTextWidth : inlineTextWidth
        let titleLineHeight = RCTypography.lineHeight(.bodyStrong, compatibleWith: traits)
        let titleLines = min(2, ListTextMetrics.lineCount(content.title, style: .bodyStrong, width: textWidth, traits: traits))
        let titleHeight = CGFloat(titleLines) * titleLineHeight
        let detailHeight = detail.map { ListTextMetrics.wrappingHeight($0, style: .footnote, width: textWidth, traits: traits) } ?? 0
        let textHeight = titleHeight + (detail == nil ? 0 : detailSpacing + detailHeight)

        let stackedCaptionHeight: CGFloat
        if isStacked, let caption {
            stackedCaptionHeight = ListTextMetrics.wrappingHeight(caption, style: .caption, width: fullTextWidth, traits: traits)
        } else {
            stackedCaptionHeight = 0
        }
        let columnHeight = textHeight + (isStacked && caption != nil ? stackedCaptionSpacing + stackedCaptionHeight : 0)
        let contentHeight = max(checkBoxSide, columnHeight, (!isStacked && caption != nil) ? captionLineHeight : 0)
        let height = max(RCLayout.minimumHitTarget, ceil(contentHeight + insets.top + insets.bottom))

        let checkBoxFrame: CGRect
        let titleFrame: CGRect
        let detailFrame: CGRect
        let trailingCaptionFrame: CGRect
        if isStacked {
            let top = insets.top
            checkBoxFrame = CGRect(
                x: insets.left,
                y: top + ((titleLineHeight - checkBoxSide) / 2).rounded(),
                width: checkBoxSide,
                height: checkBoxSide
            )
            titleFrame = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
            var y = titleFrame.maxY
            if detail != nil {
                detailFrame = CGRect(x: textX, y: y + detailSpacing, width: textWidth, height: detailHeight)
                y = detailFrame.maxY
            } else {
                detailFrame = .zero
            }
            trailingCaptionFrame = caption != nil
                ? CGRect(x: textX, y: y + stackedCaptionSpacing, width: fullTextWidth, height: stackedCaptionHeight)
                : .zero
        } else {
            checkBoxFrame = CGRect(
                x: insets.left,
                y: ((height - checkBoxSide) / 2).rounded(),
                width: checkBoxSide,
                height: checkBoxSide
            )
            let textTop = ((height - textHeight) / 2).rounded()
            titleFrame = CGRect(x: textX, y: textTop, width: textWidth, height: titleHeight)
            detailFrame = detail != nil
                ? CGRect(x: textX, y: titleFrame.maxY + detailSpacing, width: textWidth, height: detailHeight)
                : .zero
            if caption != nil {
                let captionWidth = min(captionNaturalWidth, fullTextWidth)
                trailingCaptionFrame = CGRect(
                    x: width - insets.right - captionWidth,
                    y: ((height - captionLineHeight) / 2).rounded(),
                    width: captionWidth,
                    height: captionLineHeight
                )
            } else {
                trailingCaptionFrame = .zero
            }
        }

        var result = Layout(
            size: CGSize(width: width, height: height),
            isStacked: isStacked,
            checkBoxFrame: checkBoxFrame,
            titleFrame: titleFrame,
            detailFrame: detailFrame,
            trailingCaptionFrame: trailingCaptionFrame
        )
        if traits.layoutDirection == .rightToLeft {
            func mirror(_ rect: CGRect) -> CGRect {
                rect == .zero ? rect : CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
            }
            result.checkBoxFrame = mirror(result.checkBoxFrame)
            result.titleFrame = mirror(result.titleFrame)
            result.detailFrame = mirror(result.detailFrame)
            result.trailingCaptionFrame = mirror(result.trailingCaptionFrame)
        }
        return result
    }

    override var intrinsicContentSize: CGSize {
        let fallbackHeight = max(RCLayout.minimumHitTarget, Self.checkBoxSide + Self.insets.top + Self.insets.bottom)
        return CGSize(width: UIView.noIntrinsicMetric, height: bounds.width > 0 ? layout(forWidth: bounds.width).size.height : fallbackHeight)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(forWidth: size.width).size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight?.layout(in: bounds)
        let resolved = layout(forWidth: bounds.width)
        checkBoxView.bounds = CGRect(origin: .zero, size: resolved.checkBoxFrame.size)
        checkBoxView.center = CGPoint(x: resolved.checkBoxFrame.midX, y: resolved.checkBoxFrame.midY)
        checkIcon.frame = checkBoxView.bounds
        titleLabel.frame = resolved.titleFrame
        if content.detail?.isEmpty == false { detailLabel.frame = resolved.detailFrame }
        if content.trailingCaption?.isEmpty == false {
            trailingCaptionLabel.textAlignment = resolved.isStacked ? .natural : (effectiveUserInterfaceLayoutDirection == .rightToLeft ? .left : .right)
            trailingCaptionLabel.frame = resolved.trailingCaptionFrame
        }
    }
}
