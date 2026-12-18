import UIKit

/// Minimal pasteboard writer used by copyable controls so callers and tests
/// can verify local-only, expiring pasteboard writes without mutating the
/// shared simulator pasteboard.
@MainActor
protocol RCPasteboardWriting: AnyObject {
    func setExpiringLocalString(_ value: String, expirationDate: Date)
}

/// System pasteboard writer using iOS 10+ `setItems(_:options:)` with
/// `.localOnly` and `.expirationDate` (no iOS 14+ `UniformTypeIdentifiers`).
@MainActor
final class RCSystemPasteboard: RCPasteboardWriting {
    static let shared = RCSystemPasteboard()
    private let pasteboard: UIPasteboard

    init(pasteboard: UIPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func setExpiringLocalString(_ value: String, expirationDate: Date) {
        pasteboard.setItems(
            [["public.utf8-plain-text": value]],
            options: [
                .localOnly: true,
                .expirationDate: expirationDate,
            ]
        )
    }
}

/// Label + value detail row.
///
/// At standard text sizes, label and value sit on one horizontal line and the
/// value truncates in the middle or tail. At accessibility text sizes, or at
/// every size with `wrapsValue` (user agents, long audit details), the label
/// moves above a wrapping value so nothing is clipped. Empty values display
/// "—".
///
/// When `isCopyable` is true and the value is non-empty, tapping the row (or
/// choosing Copy from its long-press context menu / VoiceOver action) writes
/// the full value to the pasteboard as a local-only, expiring item and briefly
/// swaps the trailing copy glyph for a check. Participates in `RCListGroupView`.
@MainActor
final class RCKeyValueRow: RCControl, RCListGroupRow {
    enum Tone: Equatable, Sendable {
        case primary
        case secondary
        case accent
        case success
        case danger
    }

    enum Truncation: Equatable, Sendable {
        case tail
        case middle
    }

    struct Content: Equatable, Sendable {
        var label: String
        var value: String?
        var valueIsMonospaced = false
        var tone: Tone = .primary
        /// Explicit inline truncation; nil uses `.middle` for monospaced values and `.tail` otherwise.
        var truncation: Truncation?
        var isCopyable = false
        /// Lifetime in seconds for the local-only pasteboard item.
        var copyExpirationInterval: TimeInterval = RCKeyValueRow.defaultCopyExpiration
        /// Label above the value at every text size, the value wrapping onto
        /// as many lines as it needs instead of truncating.
        var wrapsValue = false

        init(
            label: String,
            value: String? = nil,
            valueIsMonospaced: Bool = false,
            tone: Tone = .primary,
            truncation: Truncation? = nil,
            isCopyable: Bool = false,
            copyExpirationInterval: TimeInterval = RCKeyValueRow.defaultCopyExpiration,
            wrapsValue: Bool = false
        ) {
            self.label = label
            self.value = value
            self.valueIsMonospaced = valueIsMonospaced
            self.tone = tone
            self.truncation = truncation
            self.isCopyable = isCopyable
            self.copyExpirationInterval = copyExpirationInterval
            self.wrapsValue = wrapsValue
        }
    }

    /// Resolved geometry of a key/value row for one width and trait environment.
    struct Layout: Equatable {
        var size: CGSize
        var isStacked: Bool
        var labelFrame: CGRect
        var valueFrame: CGRect
        var copyIconFrame: CGRect
    }

    nonisolated static let emptyPlaceholder = "—"
    nonisolated static let defaultCopyExpiration: TimeInterval = 120
    static let insets = RCListRow.insets
    private static let copyIconSide: CGFloat = 15
    private static let stackedSpacing: CGFloat = RCSpace.xs
    private static let inlineMaxLabelFraction: CGFloat = 0.42

    private(set) var content: Content
    /// Called after a successful copy with the full value written to the pasteboard.
    var onCopy: ((String) -> Void)?
    var haptic: RCHaptics.Kind? = .success
    /// Optional VoiceOver hint override.
    var accessibilityHintText: String? {
        didSet { updateAccessibility() }
    }
    /// Pasteboard destination (defaults to `UIPasteboard.general` via `RCSystemPasteboard.shared`).
    var pasteboard: RCPasteboardWriting = RCSystemPasteboard.shared
    /// Clock used to compute the pasteboard expiration date (injectable for tests).
    var now: () -> Date = Date.init
    /// Duration the check glyph stays visible after copying.
    var copyFeedbackDuration: TimeInterval = 1.4

    var label: String {
        get { content.label }
        set {
            var next = content
            next.label = newValue
            configure(next, animated: false)
        }
    }

    var value: String? {
        get { content.value }
        set {
            var next = content
            next.value = newValue
            configure(next, animated: false)
        }
    }

    var valueIsMonospaced: Bool {
        get { content.valueIsMonospaced }
        set {
            var next = content
            next.valueIsMonospaced = newValue
            configure(next, animated: false)
        }
    }

    var tone: Tone {
        get { content.tone }
        set {
            var next = content
            next.tone = newValue
            configure(next, animated: false)
        }
    }

    var truncation: Truncation? {
        get { content.truncation }
        set {
            var next = content
            next.truncation = newValue
            configure(next, animated: false)
        }
    }

    var isCopyable: Bool {
        get { content.isCopyable }
        set {
            var next = content
            next.isCopyable = newValue
            configure(next, animated: false)
        }
    }

    /// True while a non-empty value can be copied.
    var canCopy: Bool {
        isEnabled && content.isCopyable && hasValue
    }

    /// A disabled row cannot copy: the copy glyph and its reserved width go,
    /// a press in progress is cancelled, and VoiceOver hears static text.
    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            copyIcon.isHidden = !canCopy
            if canCopy { ensureContextMenuAttached() } else { highlight?.cancel() }
            updateAccessibility()
            relayout(animated: false)
        }
    }

    /// True while the brief post-copy check glyph is displayed.
    private(set) var isShowingCopiedFeedback = false

    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    private let labelView = RCLabel(style: .subheadline, color: RCColor.textSecondary)
    private let valueView = RCLabel(style: .subheadline, color: RCColor.text)
    private let copyIcon = RCIconView(.copy, pointSize: RCKeyValueRow.copyIconSide)
    private var highlight: RCRowHighlight?
    private var copyMenuInteraction: RCContextMenuInteraction?
    private var layoutCache: [(key: LayoutKey, layout: Layout)] = []
    private var hasConfigured = false
    private var copyFeedbackGeneration = 0

    init(
        label: String,
        value: String? = nil,
        valueIsMonospaced: Bool = false,
        tone: Tone = .primary,
        truncation: Truncation? = nil,
        isCopyable: Bool = false
    ) {
        let initial = Content(
            label: label,
            value: value,
            valueIsMonospaced: valueIsMonospaced,
            tone: tone,
            truncation: truncation,
            isCopyable: isCopyable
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
        let highlight = RCRowHighlight(host: self)
        highlight.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            self.groupHighlightHandler?(self, visible)
        }
        self.highlight = highlight

        for view in [labelView, valueView, copyIcon] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        copyIcon.isHidden = true

        addTapAction { [weak self] in self?.handleTap() }
    }

    private var nonEmptyValue: String? {
        guard let value = content.value, !value.isEmpty else { return nil }
        return value
    }

    private var hasValue: Bool { nonEmptyValue != nil }

    private var resolvedTruncation: Truncation {
        content.truncation ?? (content.valueIsMonospaced ? .middle : .tail)
    }

    // MARK: Content

    func configure(_ content: Content, animated: Bool = false) {
        let old = self.content
        guard content != old || !hasConfigured else { return }
        let animate = animated && hasConfigured && window != nil && bounds.width > 0
        let firstConfigure = !hasConfigured
        hasConfigured = true
        self.content = content

        if old.value != content.value, isShowingCopiedFeedback {
            resetCopyFeedback(animated: false)
        }

        labelView.performBatchUpdates {
            valueView.performBatchUpdates {
                labelView.text = content.label
                valueView.text = nonEmptyValue ?? Self.emptyPlaceholder
                valueView.style = (hasValue && content.valueIsMonospaced) ? .mono : .subheadline
                valueView.color = resolvedValueColor()
                applyTypographyLayoutMode()
            }
        }
        copyIcon.isHidden = !canCopy
        if canCopy {
            ensureContextMenuAttached()
        } else {
            highlight?.cancel()
        }

        updateAccessibility()

        let layoutChanged = firstConfigure
            || old.label != content.label
            || old.value != content.value
            || old.valueIsMonospaced != content.valueIsMonospaced
            || old.isCopyable != content.isCopyable
            || old.wrapsValue != content.wrapsValue
        guard layoutChanged else { return }
        relayout(animated: animate)
    }

    /// Invalidates the cached geometry and tells the group (or superview) when
    /// the height changed.
    private func relayout(animated animate: Bool) {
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

    private func resolvedValueColor() -> UIColor {
        guard hasValue else { return RCColor.textTertiary }
        switch content.tone {
        case .primary: return RCColor.text
        case .secondary: return RCColor.textSecondary
        case .accent: return RCColor.accentText
        case .success: return RCColor.successText
        case .danger: return RCColor.dangerText
        }
    }

    private func applyTypographyLayoutMode() {
        let stacked = content.wrapsValue || traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        labelView.numberOfLines = stacked ? 0 : 1
        labelView.lineBreakMode = stacked ? .byWordWrapping : .byTruncatingTail
        labelView.textAlignment = .natural

        valueView.numberOfLines = stacked ? 0 : 1
        if stacked {
            valueView.lineBreakMode = content.valueIsMonospaced ? .byCharWrapping : .byWordWrapping
            valueView.textAlignment = .natural
        } else {
            valueView.lineBreakMode = resolvedTruncation == .middle ? .byTruncatingMiddle : .byTruncatingTail
            valueView.textAlignment = effectiveUserInterfaceLayoutDirection == .rightToLeft ? .left : .right
        }
    }

    override func updateAppearance() {
        highlight?.updateAppearance()
        copyIcon.tintColor = isShowingCopiedFeedback ? RCColor.successText : RCColor.textTertiary
    }

    override func updateTypography() {
        applyTypographyLayoutMode()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory
            || traitCollection.layoutDirection != previousTraitCollection?.layoutDirection {
            invalidateLayoutCache()
            applyTypographyLayoutMode()
        }
        super.traitCollectionDidChange(previousTraitCollection)
    }

    // MARK: Copy action

    private func ensureContextMenuAttached() {
        guard copyMenuInteraction == nil else { return }
        let interaction = RCContextMenuInteraction { [weak self] in
            guard let self, self.canCopy else { return nil }
            return [RCMenuSection(items: [
                RCMenuItem("Copy", icon: .copy) { [weak self] in
                    self?.copyValue()
                },
            ])]
        }
        interaction.onWillPresent = { [weak self] in
            self?.highlight?.cancel()
        }
        interaction.attach(to: self)
        copyMenuInteraction = interaction
    }

    /// Writes the full value to the pasteboard as a local-only, expiring item
    /// and briefly replaces the copy glyph with a check.
    @discardableResult
    func copyValue() -> Bool {
        guard canCopy, let fullValue = nonEmptyValue else { return false }
        let expiration = now().addingTimeInterval(max(1, content.copyExpirationInterval))
        pasteboard.setExpiringLocalString(fullValue, expirationDate: expiration)
        if let haptic { RCHaptics.play(haptic) }
        showCopyFeedback()
        onCopy?(fullValue)
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: "Copied")
        }
        return true
    }

    private func showCopyFeedback() {
        copyFeedbackGeneration += 1
        let generation = copyFeedbackGeneration
        isShowingCopiedFeedback = true
        copyIcon.tintColor = RCColor.successText
        copyIcon.setGlyph(.check, animated: window != nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + copyFeedbackDuration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.copyFeedbackGeneration == generation else { return }
                self.resetCopyFeedback(animated: self.window != nil)
            }
        }
    }

    private func resetCopyFeedback(animated: Bool) {
        copyFeedbackGeneration += 1
        isShowingCopiedFeedback = false
        copyIcon.tintColor = RCColor.textTertiary
        copyIcon.setGlyph(.copy, animated: animated)
    }

    // MARK: Interaction

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard canCopy else { return }
        highlight?.touchesBegan(touches)
        if let haptic { RCHaptics.prepare(haptic) }
        super.touchesBegan(touches, with: event)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            highlight?.setHighlighted(isHighlighted, enabled: canCopy)
        }
    }

    private func handleTap() {
        guard canCopy else { return }
        highlight?.flashIfNeeded()
        _ = copyValue()
    }

    // MARK: Accessibility

    private func updateAccessibility() {
        accessibilityLabel = content.label
        accessibilityValue = nonEmptyValue ?? Self.emptyPlaceholder
        accessibilityTraits = canCopy ? .button : .staticText
        if let hint = accessibilityHintText {
            accessibilityHint = hint
        } else {
            accessibilityHint = canCopy ? "Double-tap to copy" : nil
        }
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard canCopy else { return nil }
            return [UIAccessibilityCustomAction(name: "Copy") { [weak self] _ in
                self?.copyValue() ?? false
            }]
        }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        guard canCopy else { return false }
        return copyValue()
    }

    // MARK: Layout

    private struct LayoutKey: Equatable {
        var width: CGFloat
        var category: UIContentSizeCategory
        var direction: UITraitEnvironmentLayoutDirection
        var isEnabled: Bool
    }

    private func invalidateLayoutCache() {
        layoutCache.removeAll(keepingCapacity: true)
    }

    func layout(forWidth width: CGFloat) -> Layout {
        let key = LayoutKey(
            width: width,
            category: traitCollection.preferredContentSizeCategory,
            direction: traitCollection.layoutDirection,
            isEnabled: isEnabled
        )
        if let hit = layoutCache.first(where: { $0.key == key }) { return hit.layout }
        let computed = Self.layout(for: content, width: width, traits: traitCollection, isEnabled: isEnabled)
        if layoutCache.count >= 6 { layoutCache.removeFirst() }
        layoutCache.append((key, computed))
        return computed
    }

    /// Computes row geometry without a view (deterministic, testable). A
    /// disabled row reserves no space for the copy glyph it does not show.
    static func layout(for content: Content, width: CGFloat, traits: UITraitCollection, isEnabled: Bool = true) -> Layout {
        let width = max(0, width)
        let hasValue = content.value?.isEmpty == false
        let displayValue = hasValue ? (content.value ?? emptyPlaceholder) : emptyPlaceholder
        let showsCopy = isEnabled && content.isCopyable && hasValue
        let valueStyle: RCTextStyle = (hasValue && content.valueIsMonospaced) ? .mono : .subheadline
        let stacked = content.wrapsValue || traits.preferredContentSizeCategory.isAccessibilityCategory

        let copyReservation = showsCopy ? copyIconSide + RCSpace.sm : 0
        let contentRight = max(insets.left, width - insets.right - copyReservation)
        let availableWidth = max(0, contentRight - insets.left)

        let labelFrame: CGRect
        let valueFrame: CGRect
        let height: CGFloat

        if stacked {
            let labelHeight = ListTextMetrics.wrappingHeight(content.label, style: .subheadline, width: availableWidth, traits: traits)
            let wrapMode: NSLineBreakMode = content.valueIsMonospaced ? .byCharWrapping : .byWordWrapping
            let valueHeight = ListTextMetrics.wrappingHeight(displayValue, style: valueStyle, width: availableWidth, traits: traits, lineBreakMode: wrapMode)
            let columnHeight = labelHeight + stackedSpacing + valueHeight
            height = max(RCLayout.minimumHitTarget, ceil(insets.top + columnHeight + insets.bottom))
            let top = ((height - columnHeight) / 2).rounded()
            labelFrame = CGRect(x: insets.left, y: top, width: availableWidth, height: labelHeight)
            valueFrame = CGRect(x: insets.left, y: labelFrame.maxY + stackedSpacing, width: availableWidth, height: valueHeight)
        } else {
            // Subheadline and mono share one line height so monospaced toggles never shift row height.
            let lineHeight = max(
                RCTypography.lineHeight(.subheadline, compatibleWith: traits),
                RCTypography.lineHeight(.mono, compatibleWith: traits)
            )
            height = max(RCLayout.minimumHitTarget, ceil(lineHeight + insets.top + insets.bottom))
            let y = ((height - lineHeight) / 2).rounded()
            let gap = RCSpace.md
            let labelNatural = ListTextMetrics.naturalWidth(content.label, style: .subheadline, traits: traits)
            let valueNatural = ListTextMetrics.naturalWidth(displayValue, style: valueStyle, traits: traits)
            let usable = max(0, availableWidth - gap)
            let maxLabel = floor(usable * inlineMaxLabelFraction)

            let labelWidth: CGFloat
            let valueWidth: CGFloat
            if labelNatural + valueNatural <= usable {
                labelWidth = labelNatural
                valueWidth = max(0, usable - labelWidth)
            } else if valueNatural <= usable - maxLabel {
                valueWidth = valueNatural
                labelWidth = max(0, usable - valueWidth)
            } else {
                labelWidth = min(labelNatural, maxLabel)
                valueWidth = max(0, usable - labelWidth)
            }

            labelFrame = CGRect(x: insets.left, y: y, width: labelWidth, height: lineHeight)
            valueFrame = CGRect(x: labelFrame.maxX + gap, y: y, width: valueWidth, height: lineHeight)
        }

        let copyIconFrame = showsCopy
            ? CGRect(
                x: width - insets.right - copyIconSide,
                y: ((height - copyIconSide) / 2).rounded(),
                width: copyIconSide,
                height: copyIconSide
            )
            : .zero

        var result = Layout(
            size: CGSize(width: width, height: height),
            isStacked: stacked,
            labelFrame: labelFrame,
            valueFrame: valueFrame,
            copyIconFrame: copyIconFrame
        )
        if traits.layoutDirection == .rightToLeft {
            func mirror(_ rect: CGRect) -> CGRect {
                rect == .zero ? rect : CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
            }
            result.labelFrame = mirror(result.labelFrame)
            result.valueFrame = mirror(result.valueFrame)
            result.copyIconFrame = mirror(result.copyIconFrame)
        }
        return result
    }

    override var intrinsicContentSize: CGSize {
        let fallbackHeight = max(RCLayout.minimumHitTarget, RCTypography.lineHeight(.subheadline, compatibleWith: traitCollection) + Self.insets.top + Self.insets.bottom)
        return CGSize(width: UIView.noIntrinsicMetric, height: bounds.width > 0 ? layout(forWidth: bounds.width).size.height : fallbackHeight)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(forWidth: size.width).size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight?.layout(in: bounds)
        let resolved = layout(forWidth: bounds.width)
        labelView.frame = resolved.labelFrame
        valueView.frame = resolved.valueFrame
        if canCopy {
            copyIcon.frame = resolved.copyIconFrame
        }
    }

#if DEBUG
    var copyGlyphForTesting: RCIconGlyph? { copyIcon.glyph }
    var valueTextForTesting: String? { valueView.text }
    var isCopyIconVisibleForTesting: Bool { !copyIcon.isHidden }
    var isHighlightVisibleForTesting: Bool { highlight?.isVisible ?? false }
#endif
}
