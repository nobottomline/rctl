import UIKit

// Building blocks specific to relay administration: the hub's area rows and
// the overview's status tiles. Frame layout with exact `sizeThatFits`,
// reconfigured in place, tokens only. Sections and key/value rows use the
// design system's `RCSection` and `RCKeyValueRow`.

extension RCSection {
    /// Shows `items`, skipping the group update when the same rows are
    /// already shown in the same order (reused rows reconfigure in place).
    func setRows(_ items: [RCListGroupView.Item], animated: Bool) {
        guard group.isTargetPlaceholder || group.targetItemIDs != items.map(\.id) else { return }
        setItems(items, animated: animated)
    }
}

/// A status figure: quiet label, prominent value, optional caption. The value
/// line keeps its height while loading, so nothing moves when data arrives.
@MainActor
final class AdminStatTileView: RCSurfaceView {
    private let titleLabel = RCLabel(style: .footnoteStrong, color: RCColor.textSecondary, lines: 2)
    private let valueLabel = RCLabel(style: .title2, color: RCColor.text, lines: 2)
    private let captionLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 2)
    private static let insets = UIEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)

    init(title: String) {
        super.init(style: .card, cornerRadius: RCRadius.lg)
        titleLabel.text = title
        valueLabel.usesMonospacedDigits = true
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityLabel = title
        for label in [titleLabel, valueLabel, captionLabel] {
            label.isAccessibilityElement = false
            contentView.addSubview(label)
        }
    }

    func configure(value: String, caption: String?) {
        valueLabel.text = value
        captionLabel.text = caption
        captionLabel.isHidden = caption?.isEmpty != false
        accessibilityValue = [value, caption].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        setNeedsLayout()
    }

    private func heights(width: CGFloat) -> (title: CGFloat, value: CGFloat, caption: CGFloat) {
        let inner = max(0, width - Self.insets.left - Self.insets.right)
        let fit = CGSize(width: inner, height: .greatestFiniteMagnitude)
        let title = ceil(titleLabel.sizeThatFits(fit).height)
        let value = max(RCTypography.lineHeight(.title2, compatibleWith: traitCollection), ceil(valueLabel.sizeThatFits(fit).height))
        let caption = captionLabel.isHidden ? 0 : ceil(captionLabel.sizeThatFits(fit).height)
        return (title, value, caption)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let measured = heights(width: size.width)
        let caption = measured.caption > 0 ? 2 + measured.caption : 0
        return CGSize(width: size.width, height: ceil(Self.insets.top + measured.title + 6 + measured.value + caption + Self.insets.bottom))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let measured = heights(width: bounds.width)
        let inner = max(0, bounds.width - Self.insets.left - Self.insets.right)
        let x = Self.insets.left
        titleLabel.frame = CGRect(x: x, y: Self.insets.top, width: inner, height: measured.title)
        valueLabel.frame = CGRect(x: x, y: titleLabel.frame.maxY + 6, width: inner, height: measured.value)
        captionLabel.frame = CGRect(x: x, y: valueLabel.frame.maxY + 2, width: inner, height: measured.caption)
    }
}

/// Tiles in two columns on phones, three when the column is wide, one at
/// accessibility text sizes; tiles in a row share the tallest height.
@MainActor
final class AdminTileGridView: UIView {
    var tiles: [AdminStatTileView] = [] {
        didSet {
            oldValue.filter { tile in !tiles.contains { $0 === tile } }.forEach { $0.removeFromSuperview() }
            tiles.forEach { if $0.superview !== self { addSubview($0) } }
            setNeedsLayout()
        }
    }

    private static let spacing: CGFloat = RCSpace.md

    static func columns(width: CGFloat, traits: UITraitCollection) -> Int {
        if traits.preferredContentSizeCategory.isAccessibilityCategory { return 1 }
        return width >= 540 ? 3 : 2
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            superview?.setNeedsLayout()
            setNeedsLayout()
        }
    }

    private func frames(width: CGFloat) -> [CGRect] {
        let columns = Self.columns(width: width, traits: traitCollection)
        let tileWidth = floor((width - Self.spacing * CGFloat(columns - 1)) / CGFloat(columns))
        var frames: [CGRect] = []
        var y: CGFloat = 0
        for rowStart in stride(from: 0, to: tiles.count, by: columns) {
            let row = tiles[rowStart..<min(tiles.count, rowStart + columns)]
            let height = row.map { $0.sizeThatFits(CGSize(width: tileWidth, height: .greatestFiniteMagnitude)).height }.max() ?? 0
            for (offset, _) in row.enumerated() {
                frames.append(CGRect(x: CGFloat(offset) * (tileWidth + Self.spacing), y: y, width: tileWidth, height: height))
            }
            y += height + Self.spacing
        }
        return frames
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: frames(width: size.width).map(\.maxY).max() ?? 0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        for (tile, frame) in zip(tiles, frames(width: bounds.width)) {
            tile.frame = rtl ? CGRect(x: bounds.width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
        }
    }
}

/// One administration area in the hub: tile, title, trailing count or
/// status, and a chevron (single column) or a selection highlight (sidebar).
///
/// The trailing slot reserves the width of the widest content the row is
/// expected to show (`reservedTrailing`), so a badge replacing a count never
/// narrows or rewraps the title. At accessibility sizes the trailing content
/// moves under the title, and rows that can show one keep that second line
/// even before it arrives, so the list does not grow when data loads.
@MainActor
final class AdminSectionRow: RCControl, RCListGroupRow {
    enum Trailing: Equatable {
        case none
        case value(String)
        case badge(String, RCStatusBadge.Tone)
    }

    var onTap: (() -> Void)?
    /// Sidebar rows show selection instead of a chevron.
    var showsSelection = false {
        didSet { guard showsSelection != oldValue else { return }; updateChrome(); setNeedsLayout() }
    }
    var isChosen = false {
        didSet { guard isChosen != oldValue else { return }; updateChrome() }
    }
    /// The widest trailing content this row expects (e.g. `.badge("00 pending")`).
    var reservedTrailing: Trailing = .none {
        didSet {
            guard reservedTrailing != oldValue else { return }
            if case let .badge(text, tone) = reservedTrailing { sizingBadge.configure(text: text, tone: tone) }
            sizeDidChange(animated: false)
        }
    }

    /// Set by `RCListGroupView` to hide separators beside a pressed row.
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    /// Set by `RCListGroupView` to animate its height when the row's changes.
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    private let tile: RCIconTile
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 0)
    private let valueLabel = RCLabel(style: .callout, color: RCColor.textSecondary)
    private let badge = RCStatusBadge()
    /// Never shown: measures `reservedTrailing` badges with the row's traits.
    private let sizingBadge = RCStatusBadge()
    private let chevron = RCIconView(.chevronRight, pointSize: 16)
    private let selectionLayer = CALayer()
    private let pressLayer = CALayer()
    private(set) var trailing: Trailing = .none
    /// Same geometry as `RCListRow`, so tiles and separators line up with neighboring groups.
    private static let insets = RCListRow.insets
    private static let tileSide = RCListRow.tileSide
    private static let stackedSpacing: CGFloat = 6
    private static let chevronSide: CGFloat = 16

    init(section: RelayAdminSection) {
        tile = RCIconTile(glyph: section.glyph, tone: .neutral, side: Self.tileSide)
        super.init(frame: .zero)
        titleLabel.text = section.title
        accessibilityLabel = section.title
        accessibilityIdentifier = section.accessibilityIdentifier
        addSubview(tile)
        updateChrome()
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .button
        layer.insertSublayer(selectionLayer, at: 0)
        layer.insertSublayer(pressLayer, above: selectionLayer)
        pressLayer.opacity = 0
        valueLabel.usesMonospacedDigits = true
        for view in [titleLabel, valueLabel, badge, chevron, sizingBadge] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        badge.isHidden = true
        sizingBadge.isHidden = true
        addTapAction { [weak self] in
            RCHaptics.play(.selection)
            self?.onTap?()
        }
        if #available(iOS 13.4, *) {
            addInteraction(UIPointerInteraction(delegate: nil))
        }
    }

    override func updateAppearance() {
        withoutImplicitAnimations {
            selectionLayer.backgroundColor = RCColor.accentSoft.cgColor(for: self)
            pressLayer.backgroundColor = RCColor.pressWash.cgColor(for: self)
        }
        chevron.tintColor = RCColor.textQuaternary
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory
            || traitCollection.layoutDirection != previousTraitCollection?.layoutDirection {
            sizeDidChange(animated: false)
        }
    }

    func setTrailing(_ trailing: Trailing, animated: Bool) {
        guard trailing != self.trailing else { return }
        self.trailing = trailing
        switch trailing {
        case .none:
            valueLabel.text = nil
            badge.isHidden = true
            accessibilityValue = nil
        case let .value(text):
            if animated, window != nil { crossfade(valueLabel) }
            valueLabel.text = text
            badge.isHidden = true
            accessibilityValue = text
        case let .badge(text, tone):
            valueLabel.text = nil
            badge.configure(text: text, tone: tone, animated: animated && !badge.isHidden)
            badge.isHidden = false
            accessibilityValue = text
        }
        sizeDidChange(animated: animated)
    }

    /// Lets the enclosing group follow a height change (badge wider than its
    /// reservation, Dynamic Type), animated with it when asked.
    private func sizeDidChange(animated: Bool) {
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        guard bounds.width > 0 else { return }
        if let groupSizeHandler {
            groupSizeHandler(self, animated && window != nil)
        } else if abs(makeLayout(width: bounds.width).height - bounds.height) > 0.5 {
            superview?.setNeedsLayout()
        }
    }

    private func crossfade(_ view: UIView) {
        let transition = CATransition()
        transition.type = .fade
        transition.duration = RCMotion.quickDuration
        view.layer.add(transition, forKey: "rc.crossfade")
    }

    private func updateChrome() {
        chevron.isHidden = showsSelection
        let chosen = showsSelection && isChosen
        withoutImplicitAnimations { selectionLayer.opacity = chosen ? 1 : 0 }
        tile.tone = chosen ? .accent : .neutral
        titleLabel.color = chosen ? RCColor.accentText : RCColor.text
        if chosen { accessibilityTraits.insert(.selected) } else { accessibilityTraits.remove(.selected) }
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            withoutImplicitAnimations { pressLayer.opacity = isHighlighted ? 1 : 0 }
            groupHighlightHandler?(self, isHighlighted)
        }
    }

    // MARK: Layout

    /// Width for counts up to three digits, the least any row reserves.
    private var minimumTrailingWidth: CGFloat {
        ListTextMetrics.naturalWidth("000", style: .callout, traits: traitCollection, monospacedDigits: true)
    }

    private var valueLineHeight: CGFloat { RCTypography.lineHeight(.callout, compatibleWith: traitCollection) }

    private func size(of trailing: Trailing, measuringWith badgeView: RCStatusBadge) -> CGSize {
        switch trailing {
        case .none:
            return .zero
        case let .value(text):
            return CGSize(width: ListTextMetrics.naturalWidth(text, style: .callout, traits: traitCollection, monospacedDigits: true),
                          height: valueLineHeight)
        case .badge:
            return badgeView.sizeThatFits(.zero)
        }
    }

    /// The trailing content sits under the title at the current width.
    var isStacked: Bool { isStacked(width: bounds.width) }

    /// Under the title at accessibility sizes, and whenever the title would
    /// not fit on one line beside the reserved slot (a narrow column, a long
    /// area name at a large text size): the slot is kept only while it costs
    /// the title nothing.
    func isStacked(width: CGFloat) -> Bool {
        guard trailing != .none || reservedTrailing != .none else { return false }
        if traitCollection.preferredContentSizeCategory.isAccessibilityCategory { return true }
        guard width > 0 else { return false }
        let chevronWidth: CGFloat = showsSelection ? 0 : Self.chevronSide + RCSpace.sm
        let textX = Self.insets.left + Self.tileSide + RCSpace.md
        let content = size(of: trailing, measuringWith: badge)
        let reserved = size(of: reservedTrailing, measuringWith: sizingBadge)
        let slotWidth = min(width / 2, max(minimumTrailingWidth, reserved.width, content.width))
        let textWidth = width - Self.insets.right - chevronWidth - slotWidth - RCSpace.sm - textX
        let titleWidth = ListTextMetrics.naturalWidth(titleLabel.text ?? "", style: .bodyStrong, traits: traitCollection)
        return titleWidth > textWidth
    }

    struct Layout: Equatable {
        var tile: CGRect
        var title: CGRect
        var trailing: CGRect
        var chevron: CGRect
        var height: CGFloat
    }

    func makeLayout(width: CGFloat) -> Layout {
        let insets = Self.insets
        let chevronWidth: CGFloat = showsSelection ? 0 : Self.chevronSide + RCSpace.sm
        let textX = insets.left + Self.tileSide + RCSpace.md
        let content = size(of: trailing, measuringWith: badge)
        let chevronFrame = { (height: CGFloat) in
            CGRect(x: width - insets.right - Self.chevronSide, y: (height - Self.chevronSide) / 2, width: Self.chevronSide, height: Self.chevronSide)
        }
        if isStacked(width: width) {
            let textWidth = max(0, width - insets.right - chevronWidth - textX)
            let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
            // The second line keeps its height while nothing is shown yet.
            let reserved = size(of: reservedTrailing, measuringWith: sizingBadge)
            let lineHeight = max(content.height, reserved.height, valueLineHeight)
            let column = titleHeight + Self.stackedSpacing + lineHeight
            let height = max(RCLayout.minimumHitTarget + 8, insets.top + max(Self.tileSide, column) + insets.bottom)
            let top = (height - max(Self.tileSide, column)) / 2
            let tile = CGRect(x: insets.left, y: top, width: Self.tileSide, height: Self.tileSide)
            let title = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
            let trailingWidth = min(textWidth, content.width)
            let trailingFrame = CGRect(x: textX, y: title.maxY + Self.stackedSpacing + (lineHeight - content.height) / 2,
                                       width: trailingWidth, height: content.height)
            return Layout(tile: tile, title: title, trailing: trailingFrame, chevron: chevronFrame(height), height: height)
        }
        // The slot is as wide as the widest expected content, so the title's
        // width does not change when the content does.
        let reserved = size(of: reservedTrailing, measuringWith: sizingBadge)
        let slotWidth = min(width / 2, max(minimumTrailingWidth, reserved.width, content.width))
        let textRight = width - insets.right - chevronWidth - slotWidth - RCSpace.sm
        let textWidth = max(0, textRight - textX)
        let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let height = max(RCLayout.minimumHitTarget + 8, insets.top + max(Self.tileSide, titleHeight, content.height) + insets.bottom)
        let tile = CGRect(x: insets.left, y: (height - Self.tileSide) / 2, width: Self.tileSide, height: Self.tileSide)
        let title = CGRect(x: textX, y: (height - titleHeight) / 2, width: textWidth, height: titleHeight)
        let contentWidth = min(slotWidth, content.width)
        let trailingX = width - insets.right - chevronWidth - contentWidth
        let trailingFrame = CGRect(x: trailingX, y: (height - content.height) / 2, width: contentWidth, height: content.height)
        return Layout(tile: tile, title: title, trailing: trailingFrame, chevron: chevronFrame(height), height: height)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: ceil(makeLayout(width: size.width).height))
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: bounds.width > 0 ? ceil(makeLayout(width: bounds.width).height) : RCLayout.minimumHitTarget + 8)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = makeLayout(width: bounds.width)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            RCLayout.pixelAligned(rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        // Counts hug the trailing edge beside the title and start the line under it.
        valueLabel.textAlignment = isStacked ? .natural : (rtl ? .left : .right)
        tile.frame = place(layout.tile)
        titleLabel.frame = place(layout.title)
        valueLabel.frame = place(layout.trailing)
        badge.frame = place(layout.trailing)
        chevron.frame = place(layout.chevron)
        let highlight = bounds.insetBy(dx: 4, dy: 2)
        withoutImplicitAnimations {
            for layer in [selectionLayer, pressLayer] {
                layer.frame = highlight
                layer.cornerRadius = RCRadius.md
                layer.cornerCurve = .continuous
            }
        }
    }

#if DEBUG
    var valueAlignmentForTesting: NSTextAlignment { valueLabel.textAlignment }
    var valueFrameForTesting: CGRect { valueLabel.frame }
#endif
}

/// Status badges under an item's name ("Approved", "Online", "This phone"),
/// wrapping onto more lines when they do not fit. VoiceOver reads them as one
/// sentence. Shared by the device and controller details.
@MainActor
final class AdminBadgeStripView: RCView {
    struct Badge: Equatable {
        var text: String
        var tone: RCStatusBadge.Tone
    }

    private var badges: [RCStatusBadge] = []
    private var values: [Badge] = []

    private static let spacing: CGFloat = RCSpace.sm

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    func configure(_ next: [Badge], animated: Bool) {
        guard next != values else { return }
        values = next
        while badges.count < next.count {
            let badge = RCStatusBadge()
            badge.isAccessibilityElement = false
            badges.append(badge)
            addSubview(badge)
        }
        for (index, badge) in badges.enumerated() {
            badge.isHidden = index >= next.count
            guard index < next.count else { continue }
            badge.configure(text: next[index].text, tone: next[index].tone, animated: animated && window != nil)
        }
        accessibilityLabel = next.map(\.text).joined(separator: ", ")
        setNeedsLayout()
    }

    private func frames(width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var frames: [CGRect] = []
        for badge in badges where !badge.isHidden {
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
        for (badge, frame) in zip(badges.filter { !$0.isHidden }, frames(width: bounds.width)) {
            badge.frame = rtl ? CGRect(x: bounds.width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
        }
    }
}

/// One sentence in a list card where rows would be: an empty segment, why
/// live info is missing, or that a read failed.
@MainActor
final class AdminNoticeRow: RCView, RCListGroupRow {
    enum Tone: Equatable { case neutral, danger }

    private let label = RCLabel(style: .subheadline, color: RCColor.textSecondary, lines: 0)
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    private static let insets = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)

    var text: String? { label.text }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        label.isAccessibilityElement = false
        addSubview(label)
    }

    func configure(text: String, tone: Tone = .neutral, hint: String? = nil) {
        let changed = label.text != text
        label.text = text
        label.color = tone == .danger ? RCColor.dangerText : RCColor.textSecondary
        accessibilityLabel = text
        accessibilityHint = hint
        guard changed, bounds.width > 0 else { return }
        if let groupSizeHandler {
            groupSizeHandler(self, window != nil)
        } else {
            superview?.setNeedsLayout()
        }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let width = max(0, size.width - Self.insets.left - Self.insets.right)
        let height = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: size.width, height: max(RCLayout.minimumHitTarget, ceil(height + Self.insets.top + Self.insets.bottom)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: Self.insets)
    }
}

/// Selectable text whose Copy goes through the local-only, expiring
/// pasteboard. Only selection and Copy are offered: Share, Look Up and
/// Translate would hand the secret to other services. Used wherever a secret
/// is shown as text (guest links, the enrollment configuration).
@MainActor
final class AdminSecretTextView: UITextView {
    /// Where Copy writes; tests record it.
    var pasteboard: SecretPasteboardWriting = UIPasteboard.general

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        // Dragging selected text hands it to other apps (and to a Mac through
        // Universal Control) without the local, expiring pasteboard.
        textDragInteraction?.isEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(copy(_:)) || action == #selector(select(_:)) || action == #selector(selectAll(_:))
    }

    override func copy(_ sender: Any?) {
        let whole = text ?? ""
        let range = selectedRange
        let selected = range.length > 0 ? (whole as NSString).substring(with: range) : whole
        guard !selected.isEmpty else { return }
        SecretPasteboard.copy(selected, to: pasteboard)
    }
}
