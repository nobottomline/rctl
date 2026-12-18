import UIKit

// Views private to the guest access screens. Frame layout with exact
// `sizeThatFits`, reconfigured in place, tokens only.

extension RelayAdminGuestTone {
    var badgeTone: RCStatusBadge.Tone {
        switch self {
        case .accent: .attention
        case .success: .success
        case .neutral: .neutral
        }
    }
}

// MARK: - Grant row

/// One guest grant: link tile, label, status badge, device and counts, and
/// when it stops working. Three lines, because the expiry matters as much as
/// the device and the RCListRow detail keeps to one line. Tapping opens the
/// row's actions; VoiceOver gets them as custom actions.
@MainActor
final class RelayAdminGuestGrantRow: RCControl, RCListGroupRow {
    var onTap: (() -> Void)?
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    private(set) var row: RelayAdminGuestListState.Row?
    private let tile = RCIconTile(glyph: .link, tone: .accent, side: RCListRow.tileSide)
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let badge = RCStatusBadge()
    // Long device names and accessibility sizes wrap instead of hiding the expiry.
    private let detailLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 3)
    private let timingLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 2)
    private let moreIcon = RCIconView(.ellipsis, pointSize: 16)
    private var highlight: RCRowHighlight?
    private var isBusy = false

    private static let insets = RCListRow.insets
    private static let iconSide: CGFloat = 16

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = "Shows actions for this access."
        let highlight = RCRowHighlight(host: self)
        highlight.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            self.groupHighlightHandler?(self, visible)
        }
        self.highlight = highlight
        titleLabel.lineBreakMode = .byTruncatingTail
        timingLabel.usesMonospacedDigits = true
        timingLabel.lineBreakMode = .byTruncatingTail
        detailLabel.lineBreakMode = .byTruncatingTail
        for view in [tile, titleLabel, badge, detailLabel, timingLabel, moreIcon] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        addTapAction { [weak self] in
            guard let self else { return }
            self.highlight?.flashIfNeeded()
            RCHaptics.play(.light)
            self.onTap?()
        }
    }

    func configure(_ row: RelayAdminGuestListState.Row, busy: Bool, animated: Bool) {
        guard row != self.row || busy != isBusy else { return }
        let heightBefore = bounds.width > 0 ? sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height : 0
        self.row = row
        isBusy = busy
        titleLabel.text = row.title
        detailLabel.text = row.detail
        timingLabel.text = row.timing
        badge.configure(text: row.status, tone: row.tone.badgeTone, busy: busy, animated: animated && window != nil)
        tile.tone = row.isLive ? .accent : .muted
        titleLabel.color = row.isLive ? RCColor.text : RCColor.textSecondary
        accessibilityLabel = row.title
        accessibilityValue = [row.status, row.detail, row.timing].joined(separator: ", ")
        setNeedsLayout()
        guard bounds.width > 0 else { return }
        let heightAfter = sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
        if abs(heightAfter - heightBefore) > 0.5 {
            groupSizeHandler?(self, animated && window != nil)
        }
    }

    override func updateAppearance() {
        highlight?.updateAppearance()
        moreIcon.tintColor = RCColor.textQuaternary
    }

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

    private struct Layout {
        var tile: CGRect
        var title: CGRect
        var badge: CGRect
        var detail: CGRect
        var timing: CGRect
        var more: CGRect
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let insets = Self.insets
        let textX = insets.left + RCListRow.tileSide + RCSpace.md
        let right = width - insets.right - Self.iconSide - RCSpace.sm
        let textWidth = max(0, right - textX)
        let badgeSize = badge.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude))
        let titleLine = RCTypography.lineHeight(.bodyStrong, compatibleWith: traitCollection)
        let inlineTitleWidth = textWidth - badgeSize.width - RCSpace.sm
        let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory || inlineTitleWidth < RCListRow.minimumInlineTextWidth
        let titleWidth = stacked ? textWidth : inlineTitleWidth
        let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: titleWidth, height: .greatestFiniteMagnitude)).height)
        var y = insets.top
        let title = CGRect(x: textX, y: y, width: titleWidth, height: titleHeight)
        let badgeFrame: CGRect
        if stacked {
            y = title.maxY + 4
            badgeFrame = CGRect(x: textX, y: y, width: min(badgeSize.width, textWidth), height: badgeSize.height)
            y = badgeFrame.maxY
        } else {
            badgeFrame = CGRect(x: right - badgeSize.width, y: insets.top + (titleLine - badgeSize.height) / 2,
                                width: badgeSize.width, height: badgeSize.height)
            y = title.maxY
        }
        let detailHeight = ceil(detailLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let detail = CGRect(x: textX, y: y + 2, width: textWidth, height: detailHeight)
        let timingHeight = ceil(timingLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let timing = CGRect(x: textX, y: detail.maxY + 2, width: textWidth, height: timingHeight)
        let height = max(insets.top + RCListRow.tileSide + insets.bottom, timing.maxY + insets.bottom)
        let tile = CGRect(x: insets.left, y: insets.top, width: RCListRow.tileSide, height: RCListRow.tileSide)
        let more = CGRect(x: width - insets.right - Self.iconSide, y: (height - Self.iconSide) / 2, width: Self.iconSide, height: Self.iconSide)
        return Layout(tile: tile, title: title, badge: badgeFrame, detail: detail, timing: timing, more: more, height: height)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: ceil(makeLayout(width: size.width).height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = makeLayout(width: bounds.width)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            RCLayout.pixelAligned(rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        tile.frame = place(layout.tile)
        titleLabel.frame = place(layout.title)
        badge.frame = place(layout.badge)
        detailLabel.frame = place(layout.detail)
        timingLabel.frame = place(layout.timing)
        moreIcon.frame = place(layout.more)
        highlight?.layout(in: bounds)
    }
}

// MARK: - Category row

/// A permission category. Narrow layouts expand it in place (a disclosure
/// chevron in the checkbox column, so the rows below line up with it); wide
/// layouts select it to fill the permissions column beside the list.
@MainActor
final class RelayAdminGuestCategoryRow: RCControl, RCListGroupRow {
    enum Style: Equatable {
        case disclosure(expanded: Bool)
        case selectable(selected: Bool)
    }

    var onTap: (() -> Void)?
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    private(set) var category: RelayAdminGuestPickerState.Category?
    private(set) var style: Style = .disclosure(expanded: false)
    private let chevron = RCIconView(.chevronRight, pointSize: 16)
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let summaryLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 1)
    private let countLabel = RCLabel(style: .footnoteStrong, color: RCColor.textTertiary, alignment: .right)
    private let selectionLayer = CALayer()
    private var highlight: RCRowHighlight?

    private static let insets = RCListRow.insets

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .button
        layer.insertSublayer(selectionLayer, at: 0)
        selectionLayer.opacity = 0
        let highlight = RCRowHighlight(host: self)
        highlight.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            self.groupHighlightHandler?(self, visible)
        }
        self.highlight = highlight
        countLabel.usesMonospacedDigits = true
        summaryLabel.lineBreakMode = .byTruncatingTail
        for view in [chevron, titleLabel, summaryLabel, countLabel] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        addTapAction { [weak self] in
            guard let self else { return }
            self.highlight?.flashIfNeeded()
            RCHaptics.play(.selection)
            self.onTap?()
        }
    }

    func configure(_ category: RelayAdminGuestPickerState.Category, style: Style, animated: Bool) {
        guard category != self.category || style != self.style else { return }
        let heightBefore = bounds.width > 0 ? sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height : 0
        let previous = self.style
        self.category = category
        self.style = style
        titleLabel.text = category.title
        summaryLabel.text = category.summary
        countLabel.text = category.count
        let selected: Bool
        switch style {
        case let .disclosure(expanded):
            selected = false
            // The count already says "none"; a summary only names what is chosen.
            summaryLabel.isHidden = category.selected == 0
            chevron.isHidden = false
            let angle: CGFloat = expanded ? .pi / 2 : 0
            let transform = CGAffineTransform(rotationAngle: effectiveUserInterfaceLayoutDirection == .rightToLeft ? -angle : angle)
            if animated, window != nil, previous != style {
                RCMotion.animate(RCMotion.snappy) { [chevron] in chevron.transform = transform }
            } else {
                chevron.transform = transform
            }
            accessibilityValue = "\(category.accessibilityValue), \(expanded ? "expanded" : "collapsed")"
            accessibilityHint = expanded ? "Hides its permissions." : "Shows its permissions."
        case let .selectable(isSelected):
            selected = isSelected
            summaryLabel.isHidden = true
            chevron.isHidden = true
            accessibilityValue = category.accessibilityValue
            accessibilityHint = nil
        }
        if selected { accessibilityTraits.insert(.selected) } else { accessibilityTraits.remove(.selected) }
        titleLabel.color = selected ? RCColor.accentText : RCColor.text
        countLabel.color = category.selected > 0 || selected ? RCColor.accentText : RCColor.textTertiary
        withoutImplicitAnimations { selectionLayer.opacity = selected ? 1 : 0 }
        setNeedsLayout()
        guard bounds.width > 0 else { return }
        let heightAfter = sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
        if abs(heightAfter - heightBefore) > 0.5 {
            groupSizeHandler?(self, animated && window != nil)
        }
    }

    override func updateAppearance() {
        highlight?.updateAppearance()
        chevron.tintColor = RCColor.textTertiary
        withoutImplicitAnimations { selectionLayer.backgroundColor = RCColor.accentSoft.cgColor(for: self) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        highlight?.touchesBegan(touches)
        RCHaptics.prepare(.selection)
        super.touchesBegan(touches, with: event)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            highlight?.setHighlighted(isHighlighted, enabled: isEnabled)
        }
    }

    private struct Layout {
        var chevron: CGRect
        var title: CGRect
        var summary: CGRect
        var count: CGRect
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let insets = Self.insets
        let disclosure = if case .disclosure = style { true } else { false }
        let textX = disclosure ? RCCheckRow.textLeadingInset : insets.left + 4
        let countWidth = ceil(countLabel.sizeThatFits(CGSize(width: width / 3, height: .greatestFiniteMagnitude)).width)
        let countX = width - insets.right - countWidth
        let textWidth = max(0, countX - RCSpace.sm - textX)
        let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let summaryHeight = summaryLabel.isHidden ? 0 : ceil(summaryLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let contentHeight = titleHeight + (summaryHeight > 0 ? 2 + summaryHeight : 0)
        let height = max(RCLayout.minimumHitTarget + (disclosure ? 12 : 4), insets.top + contentHeight + insets.bottom)
        let top = (height - contentHeight) / 2
        let title = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
        let summary = CGRect(x: textX, y: title.maxY + 2, width: textWidth, height: summaryHeight)
        let countLine = RCTypography.lineHeight(.footnoteStrong, compatibleWith: traitCollection)
        let count = CGRect(x: countX, y: (height - countLine) / 2, width: countWidth, height: countLine)
        let side: CGFloat = 16
        let column = RCCheckRow.checkBoxSide
        let chevron = CGRect(x: insets.left + (column - side) / 2, y: (height - side) / 2, width: side, height: side)
        return Layout(chevron: chevron, title: title, summary: summary, count: count, height: height)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: ceil(makeLayout(width: size.width).height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = makeLayout(width: bounds.width)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            RCLayout.pixelAligned(rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        let transform = chevron.transform
        chevron.transform = .identity
        chevron.frame = place(layout.chevron)
        chevron.transform = transform
        titleLabel.frame = place(layout.title)
        summaryLabel.frame = place(layout.summary)
        countLabel.frame = place(layout.count)
        highlight?.layout(in: bounds)
        withoutImplicitAnimations {
            selectionLayer.frame = bounds.insetBy(dx: 4, dy: 2)
            selectionLayer.cornerRadius = RCRadius.md
            selectionLayer.cornerCurve = .continuous
        }
    }
}

// MARK: - Footer bar

/// The commit bar under a permission form: what is selected (or what blocks
/// saving) and the primary action. It stays in reach of the thumb while the
/// long permission list scrolls, and rides above the keyboard.
@MainActor
final class RelayAdminGuestFooterBar: RCView {
    let button: RCButton
    private let summaryLabel = RCLabel(style: .subheadlineStrong, lines: 0)
    private let problemLabel = RCLabel(style: .footnote, color: RCColor.dangerText, lines: 0)
    private let hairline = CALayer()
    private var state: RelayAdminGuestFooterState?

    /// Inset of the content column from each edge, set by the screen.
    var columnInsets: (left: CGFloat, right: CGFloat) = (RCLayout.gutter, RCLayout.gutter) {
        didSet { setNeedsLayout() }
    }
    /// Home indicator or keyboard clearance below the content.
    var bottomInset: CGFloat = 0 {
        didSet { if bottomInset != oldValue { setNeedsLayout() } }
    }

    init(buttonTitle: String, icon: RCIconGlyph?) {
        button = RCButton(title: buttonTitle, icon: icon, variant: .accent, size: .large)
        super.init(frame: .zero)
        addSubview(button)
    }

    override func setUp() {
        layer.addSublayer(hairline)
        summaryLabel.usesMonospacedDigits = true
        summaryLabel.accessibilityIdentifier = "guest-selection-summary"
        problemLabel.isHidden = true
        addSubview(summaryLabel)
        addSubview(problemLabel)
    }

    func configure(_ state: RelayAdminGuestFooterState, isBusy: Bool, animated: Bool) {
        let changed = state != self.state
        self.state = state
        if changed {
            summaryLabel.text = state.summary
            problemLabel.text = state.note
            problemLabel.color = state.noteIsProblem ? RCColor.dangerText : RCColor.textTertiary
            problemLabel.isHidden = state.note == nil
            setNeedsLayout()
        }
        button.isEnabled = state.canSubmit || isBusy
        button.setLoading(isBusy, animated: animated && window != nil)
    }

    override func updateAppearance() {
        backgroundColor = RCColor.background
        withoutImplicitAnimations { hairline.backgroundColor = RCColor.line.cgColor(for: self) }
    }

    private struct Layout {
        var summary: CGRect
        var problem: CGRect
        var button: CGRect
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let left = columnInsets.left
        let inner = max(0, width - columnInsets.left - columnInsets.right)
        let top: CGFloat = RCSpace.md
        let buttonNatural = button.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude))
        let buttonWidth = max(150, ceil(buttonNatural.width))
        let textWidth = inner - buttonWidth - RCSpace.lg
        let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory || textWidth < 140
        let labelsWidth = stacked ? inner : textWidth
        let summaryHeight = ceil(summaryLabel.sizeThatFits(CGSize(width: labelsWidth, height: .greatestFiniteMagnitude)).height)
        let problemHeight = problemLabel.isHidden ? 0 : ceil(problemLabel.sizeThatFits(CGSize(width: labelsWidth, height: .greatestFiniteMagnitude)).height)
        let labelsHeight = summaryHeight + (problemHeight > 0 ? 2 + problemHeight : 0)
        if stacked {
            let summary = CGRect(x: left, y: top, width: inner, height: summaryHeight)
            let problem = CGRect(x: left, y: summary.maxY + 2, width: inner, height: problemHeight)
            let buttonHeight = max(RCButton.Size.large.height, ceil(button.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height))
            let buttonFrame = CGRect(x: left, y: top + labelsHeight + RCSpace.md, width: inner, height: buttonHeight)
            return Layout(summary: summary, problem: problem, button: buttonFrame, height: buttonFrame.maxY + RCSpace.md + bottomInset)
        }
        let rowHeight = max(RCButton.Size.large.height, labelsHeight)
        let labelsTop = top + (rowHeight - labelsHeight) / 2
        let summary = CGRect(x: left, y: labelsTop, width: textWidth, height: summaryHeight)
        let problem = CGRect(x: left, y: summary.maxY + 2, width: textWidth, height: problemHeight)
        let buttonFrame = CGRect(x: left + inner - buttonWidth, y: top + (rowHeight - RCButton.Size.large.height) / 2,
                                 width: buttonWidth, height: RCButton.Size.large.height)
        return Layout(summary: summary, problem: problem, button: buttonFrame, height: top + rowHeight + RCSpace.md + bottomInset)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: ceil(makeLayout(width: size.width).height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = makeLayout(width: bounds.width)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            RCLayout.pixelAligned(rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        summaryLabel.frame = place(layout.summary)
        problemLabel.frame = place(layout.problem)
        button.frame = place(layout.button)
        withoutImplicitAnimations { hairline.frame = CGRect(x: 0, y: 0, width: bounds.width, height: RCLayout.hairline) }
    }
}

// MARK: - Note

/// A quiet line of guidance with a leading glyph.
@MainActor
final class RelayAdminGuestNoteView: RCView {
    private let icon: RCIconView
    private let label = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private static let iconSide: CGFloat = 16

    var text: String? {
        get { label.text }
        set {
            label.text = newValue
            accessibilityLabel = newValue
            setNeedsLayout()
        }
    }

    init(icon: RCIconGlyph, text: String? = nil) {
        self.icon = RCIconView(icon, pointSize: Self.iconSide)
        super.init(frame: .zero)
        addSubview(self.icon)
        self.text = text
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        label.isAccessibilityElement = false
        addSubview(label)
    }

    override func updateAppearance() {
        icon.tintColor = RCColor.textTertiary
    }

    private var textX: CGFloat { Self.iconSide + RCSpace.sm }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let height = ceil(label.sizeThatFits(CGSize(width: max(0, size.width - textX), height: .greatestFiniteMagnitude)).height)
        return CGSize(width: size.width, height: max(Self.iconSide, height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let width = max(0, bounds.width - textX)
        let height = ceil(label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let line = RCTypography.lineHeight(.footnote, compatibleWith: traitCollection)
        let iconY = max(0, (line - Self.iconSide) / 2)
        icon.frame = RCLayout.pixelAligned(CGRect(x: rtl ? bounds.width - Self.iconSide : 0, y: iconY, width: Self.iconSide, height: Self.iconSide))
        label.frame = RCLayout.pixelAligned(CGRect(x: rtl ? 0 : textX, y: 0, width: width, height: height))
    }
}

// MARK: - Link block

/// The invitation URL in full, monospaced and selectable, on an inset well.
/// Selection lets the owner copy part of it or use the system Share menu.
@MainActor
final class RelayAdminGuestLinkBlock: RCSurfaceView {
    let textView = RelayAdminGuestSecretTextView()
    private static let padding: CGFloat = 14

    init() {
        super.init(style: .inset, cornerRadius: RCRadius.md)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.dataDetectorTypes = []
        textView.autocorrectionType = .no
        textView.smartInsertDeleteType = .no
        textView.accessibilityLabel = "Invitation link"
        textView.accessibilityIdentifier = "guest-invitation-url"
        contentView.addSubview(textView)
        updateFont()
    }

    var text: String? {
        get { textView.text }
        set {
            textView.text = newValue
            updateFont()
            setNeedsLayout()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory { updateFont() }
    }

    private func updateFont() {
        textView.font = RCTypography.font(.mono, compatibleWith: traitCollection)
        textView.textColor = RCColor.text
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = max(0, size.width - Self.padding * 2)
        let height = ceil(textView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        return CGSize(width: size.width, height: height + Self.padding * 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inner = max(0, bounds.width - Self.padding * 2)
        let height = ceil(textView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        textView.frame = CGRect(x: Self.padding, y: Self.padding, width: inner, height: height)
    }
}

/// Selectable text whose Copy goes through the local-only, expiring
/// pasteboard. Only selection and Copy are offered: Share, Look Up and
/// Translate would hand the secret to other services.
@MainActor
final class RelayAdminGuestSecretTextView: UITextView {
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(copy(_:)) || action == #selector(select(_:)) || action == #selector(selectAll(_:))
    }

    override func copy(_ sender: Any?) {
        let whole = text ?? ""
        let range = selectedRange
        let selected = range.length > 0 ? (whole as NSString).substring(with: range) : whole
        guard !selected.isEmpty else { return }
        SecretPasteboard.copy(selected)
    }
}
