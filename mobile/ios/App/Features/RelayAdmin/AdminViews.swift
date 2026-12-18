import UIKit

// Building blocks private to relay administration. Frame layout with exact
// `sizeThatFits`, reconfigured in place, tokens only.
//
// Integration note: `AdminGroupSectionView` and `AdminKeyValueRowView` stand
// in for the shared section wrapper and key/value row being added to the
// design system; swap them when those land. `AdminSectionRow` and
// `AdminStatTileView` are specific to the hub and the overview.

/// Overline header, grouped rows and an optional footnote.
@MainActor
final class AdminGroupSectionView: RCView {
    let header: RCSectionHeader
    let group = RCListGroupView()
    private let footnote = RCLabel(style: .caption, color: RCColor.textTertiary, lines: 0)
    private static let headerGap: CGFloat = RCSpace.sm
    private static let footnoteGap: CGFloat = RCSpace.sm + 2

    init(title: String) {
        header = RCSectionHeader(title: title)
        super.init(frame: .zero)
        addSubview(header)
        addSubview(group)
        addSubview(footnote)
        footnote.isHidden = true
    }

    var footnoteText: String? {
        get { footnote.text }
        set {
            footnote.text = newValue
            footnote.isHidden = newValue?.isEmpty != false
            setNeedsLayout()
        }
    }

    func setRows(_ items: [RCListGroupView.Item], animated: Bool) {
        guard group.isTargetPlaceholder || group.targetItemIDs != items.map(\.id) else { return }
        group.setItems(items, animated: animated)
    }

    private func heights(width: CGFloat) -> (header: CGFloat, group: CGFloat, footnote: CGFloat) {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let footnoteWidth = max(0, width - 12)
        let footnoteHeight = footnote.isHidden ? 0 : ceil(footnote.sizeThatFits(CGSize(width: footnoteWidth, height: .greatestFiniteMagnitude)).height)
        return (header.sizeThatFits(fit).height, group.sizeThatFits(fit).height, footnoteHeight)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let measured = heights(width: size.width)
        let footnote = measured.footnote > 0 ? Self.footnoteGap + measured.footnote : 0
        return CGSize(width: size.width, height: ceil(measured.header + Self.headerGap + measured.group + footnote))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let measured = heights(width: bounds.width)
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: measured.header)
        group.frame = CGRect(x: 0, y: measured.header + Self.headerGap, width: bounds.width, height: measured.group)
        footnote.frame = CGRect(x: 6, y: group.frame.maxY + Self.footnoteGap, width: max(0, bounds.width - 12), height: measured.footnote)
        UIView.performWithoutAnimation { header.layoutIfNeeded() }
        group.layoutIfNeeded()
    }
}

/// A label and its value on one line, wrapping onto two at large text sizes.
/// VoiceOver reads it as one element with the full value.
@MainActor
final class AdminKeyValueRowView: RCView {
    private let keyLabel = RCLabel(style: .callout, color: RCColor.textSecondary)
    private let valueLabel = RCLabel(style: .callout, color: RCColor.text, lines: 0, alignment: .natural)
    private static let insets = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
    private static let gap: CGFloat = RCSpace.md

    var isMonospaced = false {
        didSet { valueLabel.style = isMonospaced ? .mono : .callout }
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        keyLabel.isAccessibilityElement = false
        valueLabel.isAccessibilityElement = false
        addSubview(keyLabel)
        addSubview(valueLabel)
    }

    func configure(key: String, value: String) {
        keyLabel.text = key
        valueLabel.text = value
        accessibilityLabel = key
        accessibilityValue = value
        setNeedsLayout()
    }

    private struct Layout {
        var key: CGRect
        var value: CGRect
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let insets = Self.insets
        let inner = max(0, width - insets.left - insets.right)
        let keyLine = RCTypography.lineHeight(.callout, compatibleWith: traitCollection)
        let keyWidth = min(inner, ceil(keyLabel.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: keyLine)).width))
        let valueNatural = ceil(valueLabel.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: keyLine)).width)
        let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory || keyWidth + Self.gap + valueNatural > inner
        if stacked {
            valueLabel.textAlignment = .natural
            let valueHeight = ceil(valueLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            let key = CGRect(x: insets.left, y: insets.top, width: inner, height: keyLine)
            let value = CGRect(x: insets.left, y: key.maxY + 2, width: inner, height: valueHeight)
            return Layout(key: key, value: value, height: value.maxY + insets.bottom)
        }
        valueLabel.textAlignment = effectiveUserInterfaceLayoutDirection == .rightToLeft ? .left : .right
        let valueWidth = inner - keyWidth - Self.gap
        return Layout(key: CGRect(x: insets.left, y: insets.top, width: keyWidth, height: keyLine),
                      value: CGRect(x: insets.left + keyWidth + Self.gap, y: insets.top, width: valueWidth, height: keyLine),
                      height: insets.top + keyLine + insets.bottom)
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
        keyLabel.frame = place(layout.key)
        valueLabel.frame = place(layout.value)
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

/// Tiles in two columns on phones, three when the column is wide; tiles in
/// a row share the tallest height.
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

    private func frames(width: CGFloat) -> [CGRect] {
        let columns = width >= 540 ? 3 : 2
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
/// The trailing slot keeps a fixed minimum width, so values arriving or
/// changing never move the title.
@MainActor
final class AdminSectionRow: RCControl {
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

    private let tile: RCIconTile
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let valueLabel = RCLabel(style: .callout, color: RCColor.textSecondary, alignment: .right)
    private let badge = RCStatusBadge()
    private let chevron = RCIconView(.chevronRight, pointSize: 16)
    private let selectionLayer = CALayer()
    private let pressLayer = CALayer()
    private var trailing: Trailing = .none
    /// Same geometry as `RCListRow`, so tiles and separators line up with neighboring groups.
    private static let insets = RCListRow.insets
    private static let tileSide = RCListRow.tileSide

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
        for view in [titleLabel, valueLabel, badge, chevron] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        badge.isHidden = true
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
        setNeedsLayout()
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
        }
    }

    /// Reserved width for counts up to three digits.
    private var reservedTrailingWidth: CGFloat {
        let digit = RCTypography.font(.callout, compatibleWith: traitCollection, monospacedDigits: true)
        return ceil(("000" as NSString).size(withAttributes: [.font: digit]).width)
    }

    private struct Layout {
        var tile: CGRect
        var title: CGRect
        var trailing: CGRect
        var chevron: CGRect
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let insets = Self.insets
        let chevronWidth: CGFloat = showsSelection ? 0 : 16 + RCSpace.sm
        let trailingSize: CGSize
        switch trailing {
        case .badge:
            trailingSize = badge.sizeThatFits(CGSize(width: width / 2, height: .greatestFiniteMagnitude))
        case .value, .none:
            let natural = ceil(valueLabel.sizeThatFits(CGSize(width: width / 3, height: .greatestFiniteMagnitude)).width)
            trailingSize = CGSize(width: max(reservedTrailingWidth, min(width / 3, natural)),
                                  height: RCTypography.lineHeight(.callout, compatibleWith: traitCollection))
        }
        let textX = insets.left + Self.tileSide + RCSpace.md
        let textRight = width - insets.right - chevronWidth - trailingSize.width - RCSpace.sm
        let textWidth = max(0, textRight - textX)
        let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let height = max(RCLayout.minimumHitTarget + 8, insets.top + max(Self.tileSide, titleHeight) + insets.bottom)
        let tile = CGRect(x: insets.left, y: (height - Self.tileSide) / 2, width: Self.tileSide, height: Self.tileSide)
        let title = CGRect(x: textX, y: (height - titleHeight) / 2, width: textWidth, height: titleHeight)
        let trailingX = width - insets.right - chevronWidth - trailingSize.width
        let trailingFrame = CGRect(x: trailingX, y: (height - trailingSize.height) / 2, width: trailingSize.width, height: trailingSize.height)
        let chevron = CGRect(x: width - insets.right - 16, y: (height - 16) / 2, width: 16, height: 16)
        return Layout(tile: tile, title: title, trailing: trailingFrame, chevron: chevron, height: height)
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
}
