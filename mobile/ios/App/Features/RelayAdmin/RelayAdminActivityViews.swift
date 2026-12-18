import UIKit

/// Copyable stacked key/value row whose value wraps onto multiple lines at all
/// text sizes. Used for long audit detail values and raw User-Agent strings
/// where truncation would hide the text the user needs to read.
@MainActor
final class RelayAdminWrappingValueRow: RCControl, RCListGroupRow {
    struct Content: Equatable, Sendable {
        var label: String?
        var value: String
        var valueIsMonospaced = true
        var isCopyable = true
        var copyExpirationInterval: TimeInterval = RCKeyValueRow.defaultCopyExpiration
    }

    private(set) var content: Content
    var accessibilityLabelOverride: String? {
        didSet { updateAccessibility() }
    }
    var onCopy: ((String) -> Void)?
    var pasteboard: RCPasteboardWriting = RCSystemPasteboard.shared
    var now: () -> Date = Date.init
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    private let labelView = RCLabel(style: .subheadline, color: RCColor.textSecondary, lines: 0)
    private let valueView = RCLabel(style: .mono, color: RCColor.text, lines: 0)
    private let copyIcon = RCIconView(.copy, pointSize: 15)
    private let highlightLayer = CALayer()
    private var contextMenu: RCContextMenuInteraction?
    private var isShowingCopied = false
    private var copyGeneration = 0

    private static let insets = RCListRow.insets
    private static let copySide: CGFloat = 15
    private static let labelGap: CGFloat = RCSpace.xs

    init(content: Content) {
        self.content = content
        super.init(frame: .zero)
        configure(content)
    }

    override func setUp() {
        isAccessibilityElement = true
        layer.addSublayer(highlightLayer)
        highlightLayer.opacity = 0
        for view in [labelView, valueView, copyIcon] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        addTapAction { [weak self] in _ = self?.copyValue() }
    }

    var canCopy: Bool {
        isEnabled && content.isCopyable && !content.value.isEmpty
    }

    func configure(_ next: Content) {
        let old = content
        content = next
        if old.value != next.value, isShowingCopied {
            resetCopied(animated: false)
        }
        labelView.text = next.label
        labelView.isHidden = next.label?.isEmpty != false
        valueView.text = next.value.isEmpty ? RCKeyValueRow.emptyPlaceholder : next.value
        valueView.style = next.valueIsMonospaced ? .mono : .subheadline
        valueView.lineBreakMode = next.valueIsMonospaced ? .byCharWrapping : .byWordWrapping
        copyIcon.isHidden = !canCopy
        if canCopy { ensureContextMenu() }
        updateAccessibility()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        if let groupSizeHandler, bounds.width > 0 {
            groupSizeHandler(self, false)
        }
    }

    override func updateAppearance() {
        withoutImplicitAnimations {
            highlightLayer.backgroundColor = RCColor.pressWash.cgColor(for: self)
        }
        copyIcon.tintColor = isShowingCopied ? RCColor.successText : RCColor.textTertiary
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let visible = isHighlighted && canCopy
            withoutImplicitAnimations { highlightLayer.opacity = visible ? 1 : 0 }
            groupHighlightHandler?(self, visible)
        }
    }

    @discardableResult
    func copyValue() -> Bool {
        guard canCopy else { return false }
        let expiration = now().addingTimeInterval(max(1, content.copyExpirationInterval))
        pasteboard.setExpiringLocalString(content.value, expirationDate: expiration)
        RCHaptics.play(.success)
        showCopied()
        onCopy?(content.value)
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: "Copied")
        }
        return true
    }

    private func ensureContextMenu() {
        guard contextMenu == nil else { return }
        let interaction = RCContextMenuInteraction { [weak self] in
            guard let self, self.canCopy else { return nil }
            return [RCMenuSection(items: [
                RCMenuItem("Copy", icon: .copy) { [weak self] in _ = self?.copyValue() },
            ])]
        }
        interaction.attach(to: self)
        accessibilityCustomActions = nil
        contextMenu = interaction
    }

    private func showCopied() {
        copyGeneration += 1
        let generation = copyGeneration
        isShowingCopied = true
        copyIcon.tintColor = RCColor.successText
        copyIcon.setGlyph(.check, animated: window != nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.copyGeneration == generation else { return }
                self.resetCopied(animated: self.window != nil)
            }
        }
    }

    private func resetCopied(animated: Bool) {
        copyGeneration += 1
        isShowingCopied = false
        copyIcon.tintColor = RCColor.textTertiary
        copyIcon.setGlyph(.copy, animated: animated)
    }

    private func updateAccessibility() {
        accessibilityLabel = content.label ?? accessibilityLabelOverride ?? "Value"
        accessibilityValue = content.value.isEmpty ? RCKeyValueRow.emptyPlaceholder : content.value
        accessibilityTraits = canCopy ? .button : .staticText
        accessibilityHint = canCopy ? "Double-tap to copy" : nil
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
        canCopy ? copyValue() : false
    }

    private struct Layout {
        var labelFrame: CGRect
        var valueFrame: CGRect
        var copyFrame: CGRect
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let insets = Self.insets
        let copyReserve = canCopy ? Self.copySide + RCSpace.sm : 0
        let textWidth = max(0, width - insets.left - insets.right - copyReserve)
        let fit = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        var y = insets.top
        var labelFrame = CGRect.zero
        if !labelView.isHidden {
            let labelHeight = ceil(labelView.sizeThatFits(fit).height)
            labelFrame = CGRect(x: insets.left, y: y, width: textWidth, height: labelHeight)
            y = labelFrame.maxY + Self.labelGap
        }
        let valueHeight = ceil(valueView.sizeThatFits(fit).height)
        let valueFrame = CGRect(x: insets.left, y: y, width: textWidth, height: valueHeight)
        let height = max(RCLayout.minimumHitTarget, ceil(valueFrame.maxY + insets.bottom))
        let copyY = labelView.isHidden ? insets.top + 2 : labelFrame.minY + 2
        let copyFrame = canCopy
            ? CGRect(x: width - insets.right - Self.copySide, y: copyY, width: Self.copySide, height: Self.copySide)
            : .zero
        return Layout(labelFrame: labelFrame, valueFrame: valueFrame, copyFrame: copyFrame, height: height)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: makeLayout(width: size.width).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        withoutImplicitAnimations {
            highlightLayer.frame = bounds.insetBy(dx: 4, dy: 2)
            highlightLayer.cornerRadius = RCRadius.md
            highlightLayer.cornerCurve = .continuous
        }
        let layout = makeLayout(width: bounds.width)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            RCLayout.pixelAligned(rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        if !labelView.isHidden { labelView.frame = place(layout.labelFrame) }
        valueView.frame = place(layout.valueFrame)
        if canCopy { copyIcon.frame = place(layout.copyFrame) }
    }
}

/// Compact dropdown or action chip used in the Activity filter strip.
/// Keeps a stable height and 44 pt hit target via `RCControl`.
@MainActor
final class RelayAdminFilterChipControl: RCControl {
    var title: String {
        didSet {
            guard title != oldValue else { return }
            label.text = title
            updateAccessibility()
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }
    }

    var filterKindName: String {
        didSet { updateAccessibility() }
    }

    var isFilterActive = false {
        didSet {
            guard isFilterActive != oldValue else { return }
            updateAppearance()
            updateAccessibility()
        }
    }

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            alpha = isEnabled ? 1 : 0.45
            updateAccessibility()
        }
    }

    var maximumWidth: CGFloat = 210 {
        didSet {
            guard maximumWidth != oldValue else { return }
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }
    }

    private let showsChevron: Bool
    private let leadingIcon: RCIconView
    private let label = RCLabel(style: .footnoteStrong, color: RCColor.textSecondary)
    private let chevronIcon: RCIconView?
    private let surfaceLayer = CALayer()
    private let pressLayer = CALayer()

    private static let horizontalPadding: CGFloat = 11
    private static let verticalPadding: CGFloat = 8
    private static let iconGap: CGFloat = 6
    private static let baseLeadingIcon: CGFloat = 14
    private static let baseChevron: CGFloat = 13

    init(filterKindName: String, title: String, icon: RCIconGlyph, showsChevron: Bool = true) {
        self.filterKindName = filterKindName
        self.title = title
        self.showsChevron = showsChevron
        leadingIcon = RCIconView(icon, pointSize: Self.baseLeadingIcon)
        chevronIcon = showsChevron ? RCIconView(.chevronDown, pointSize: Self.baseChevron) : nil
        super.init(frame: .zero)
        label.text = title
        label.lineBreakMode = .byTruncatingTail
        addSubview(leadingIcon)
        addSubview(label)
        if let chevronIcon { addSubview(chevronIcon) }
        updateAppearance()
        updateTypography()
        updateAccessibility()
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .button
        layer.insertSublayer(surfaceLayer, at: 0)
        layer.insertSublayer(pressLayer, above: surfaceLayer)
        pressLayer.opacity = 0
        surfaceLayer.borderWidth = 1
        if #available(iOS 13.4, *) {
            addInteraction(UIPointerInteraction(delegate: nil))
        }
    }

    override func updateAppearance() {
        let fill: UIColor = isFilterActive ? RCColor.accentSoft : RCColor.elevated
        let border: UIColor = isFilterActive ? RCColor.accent.resolved(for: self).withAlphaComponent(0.35) : RCColor.lineStrong
        let foreground: UIColor = isFilterActive ? RCColor.accentText : RCColor.textSecondary
        label.color = foreground
        leadingIcon.tintColor = foreground
        chevronIcon?.tintColor = isFilterActive ? RCColor.accentText : RCColor.textTertiary
        withoutImplicitAnimations {
            surfaceLayer.backgroundColor = fill.cgColor(for: self)
            surfaceLayer.borderColor = border.cgColor(for: self)
            pressLayer.backgroundColor = RCColor.pressWash.cgColor(for: self)
        }
    }

    override func updateTypography() {
        let scale = min(RCTypography.scale(for: .footnoteStrong, compatibleWith: traitCollection), 1.4)
        leadingIcon.pointSize = (Self.baseLeadingIcon * scale).rounded()
        chevronIcon?.pointSize = (Self.baseChevron * scale).rounded()
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            withoutImplicitAnimations { pressLayer.opacity = (isHighlighted && isEnabled) ? 1 : 0 }
        }
    }

    private func updateAccessibility() {
        accessibilityLabel = showsChevron ? filterKindName : title
        accessibilityValue = showsChevron ? title : nil
        accessibilityHint = showsChevron ? "Opens \(filterKindName.lowercased()) options" : "Resets all activity filters"
        var traits: UIAccessibilityTraits = .button
        if isFilterActive { traits.insert(.selected) }
        if !isEnabled { traits.insert(.notEnabled) }
        accessibilityTraits = traits
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let lineHeight = RCTypography.lineHeight(.footnoteStrong, compatibleWith: traitCollection)
        let height = max(36, ceil(lineHeight + Self.verticalPadding * 2))
        let leading = leadingIcon.pointSize
        let chevron = chevronIcon?.pointSize ?? 0
        let fixedWidth = Self.horizontalPadding * 2 + leading + Self.iconGap + (showsChevron ? Self.iconGap + chevron : 0)
        let naturalText = ceil(label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: lineHeight)).width)
        let maxTotal = min(maximumWidth, size.width > 0 ? size.width : maximumWidth)
        let totalWidth = min(maxTotal, ceil(fixedWidth + naturalText))
        return CGSize(width: max(totalWidth, 44), height: height)
    }

    override var intrinsicContentSize: CGSize {
        sizeThatFits(CGSize(width: maximumWidth, height: CGFloat.greatestFiniteMagnitude))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = min(RCRadius.sm + 2, bounds.height / 2)
        withoutImplicitAnimations {
            for layer in [surfaceLayer, pressLayer] {
                layer.frame = bounds
                layer.cornerRadius = radius
                layer.cornerCurve = .continuous
            }
        }
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            RCLayout.pixelAligned(rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        let midY = bounds.height / 2
        let leadingSide = leadingIcon.pointSize
        let leadingFrame = CGRect(x: Self.horizontalPadding, y: midY - leadingSide / 2, width: leadingSide, height: leadingSide)
        var textRight = bounds.width - Self.horizontalPadding
        if let chevronIcon {
            let chevronSide = chevronIcon.pointSize
            let chevronX = bounds.width - Self.horizontalPadding - chevronSide
            chevronIcon.frame = place(CGRect(x: chevronX, y: midY - chevronSide / 2, width: chevronSide, height: chevronSide))
            textRight = chevronX - Self.iconGap
        }
        let textX = leadingFrame.maxX + Self.iconGap
        let lineHeight = RCTypography.lineHeight(.footnoteStrong, compatibleWith: traitCollection)
        label.frame = place(CGRect(x: textX, y: midY - lineHeight / 2, width: max(0, textRight - textX), height: lineHeight))
        leadingIcon.frame = place(leadingFrame)
    }
}

/// Scrolling header hosted at the top of `RelayAdminActivityViewController`'s
/// collection view: large title, optional stale notice, search field, fixed-row
/// horizontal filter chip bar, and local filter status strip.
@MainActor
final class RelayAdminActivityHeaderView: RCView {
    let largeTitle = RCLargeTitleView(title: RelayAdminSection.activity.title)
    let staleNotice = RCCallout(text: "", icon: .history, tone: .neutral)
    let searchField = RCSearchField(placeholder: "Search activity…")
    let chipScrollView = UIScrollView()
    let eventChip = RelayAdminFilterChipControl(filterKindName: "Event filter", title: "All events", icon: .zap)
    let actorChip = RelayAdminFilterChipControl(filterKindName: "Actor filter", title: "Everyone", icon: .user)
    let timeChip = RelayAdminFilterChipControl(filterKindName: "Time filter", title: "All time", icon: .history)
    let clearChip = RelayAdminFilterChipControl(filterKindName: "Clear filters", title: "Clear", icon: .x, showsChevron: false)
    let statusLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    let loadOlderButton = RCButton(title: "Load older events", icon: .history, variant: .secondary, size: .small)
    let loadMoreErrorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)

    private static let chipSpacing: CGFloat = RCSpace.sm

    override func setUp() {
        staleNotice.isHidden = true
        staleNotice.accessibilityIdentifier = "admin-stale-notice"

        searchField.accessibilityIdentifier = "admin-activity-search"
        eventChip.accessibilityIdentifier = "admin-activity-filter-event"
        actorChip.accessibilityIdentifier = "admin-activity-filter-actor"
        timeChip.accessibilityIdentifier = "admin-activity-filter-time"
        clearChip.accessibilityIdentifier = "admin-activity-filter-clear"
        clearChip.isHidden = true

        chipScrollView.showsHorizontalScrollIndicator = false
        chipScrollView.showsVerticalScrollIndicator = false
        chipScrollView.alwaysBounceHorizontal = false
        chipScrollView.clipsToBounds = true
        [eventChip, actorChip, timeChip, clearChip].forEach(chipScrollView.addSubview)

        statusLabel.accessibilityIdentifier = "admin-activity-status"
        loadOlderButton.accessibilityIdentifier = "admin-activity-load-more"
        loadOlderButton.isHidden = true

        loadMoreErrorCallout.isHidden = true
        loadMoreErrorCallout.accessibilityIdentifier = "admin-activity-load-more-error"

        [largeTitle, staleNotice, searchField, chipScrollView, statusLabel, loadOlderButton, loadMoreErrorCallout].forEach(addSubview)
    }

    func setFiltersEnabled(_ enabled: Bool) {
        searchField.isEnabled = enabled
        eventChip.isEnabled = enabled
        actorChip.isEnabled = enabled
        timeChip.isEnabled = enabled
        clearChip.isEnabled = enabled
    }

    private struct Layout {
        var titleFrame: CGRect
        var staleFrame: CGRect
        var searchFrame: CGRect
        var chipScrollFrame: CGRect
        var chipFrames: [CGRect]
        var chipContentWidth: CGFloat
        var statusFrame: CGRect
        var loadOlderFrame: CGRect
        var errorFrame: CGRect
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let width = max(0, width)
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y: CGFloat = RCSpace.xs

        let titleHeight = ceil(largeTitle.sizeThatFits(fit).height)
        let titleFrame = CGRect(x: 0, y: y, width: width, height: titleHeight)
        y = titleFrame.maxY + RCSpace.lg

        var staleFrame = CGRect.zero
        if !staleNotice.isHidden {
            let staleHeight = ceil(staleNotice.sizeThatFits(fit).height)
            staleFrame = CGRect(x: 0, y: y, width: width, height: staleHeight)
            y = staleFrame.maxY + RCSpace.md
        }

        let searchHeight = ceil(searchField.sizeThatFits(fit).height)
        let searchFrame = CGRect(x: 0, y: y, width: width, height: searchHeight)
        y = searchFrame.maxY + RCSpace.sm + 2

        let visibleChips: [RelayAdminFilterChipControl] = clearChip.isHidden
            ? [eventChip, actorChip, timeChip]
            : [eventChip, actorChip, timeChip, clearChip]
        let chipLimit = CGSize(width: min(220, max(120, width - RCSpace.xl)), height: CGFloat.greatestFiniteMagnitude)
        let chipSizes = visibleChips.map { $0.sizeThatFits(chipLimit) }
        let maxChipHeight = chipSizes.map(\.height).max() ?? 36
        let stripHeight = max(RCLayout.minimumHitTarget, maxChipHeight)
        let chipScrollFrame = CGRect(x: 0, y: y, width: width, height: stripHeight)
        var chipX: CGFloat = 0
        var chipFrames: [CGRect] = []
        for size in chipSizes {
            chipFrames.append(CGRect(x: chipX, y: ((stripHeight - size.height) / 2).rounded(), width: size.width, height: size.height))
            chipX += size.width + Self.chipSpacing
        }
        let chipContentWidth = max(width, max(0, chipX - Self.chipSpacing))
        y = chipScrollFrame.maxY + RCSpace.xs + 2

        var statusFrame = CGRect.zero
        var loadOlderFrame = CGRect.zero
        let hasStatus = !(statusLabel.text?.isEmpty ?? true)
        let showsButton = !loadOlderButton.isHidden
        if hasStatus || showsButton {
            if showsButton {
                let buttonSize = loadOlderButton.sizeThatFits(fit)
                let inlineStatusWidth = width - buttonSize.width - RCSpace.md
                let statusNatural = ceil(statusLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 100)).width)
                let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
                    || inlineStatusWidth < 120
                    || statusNatural > inlineStatusWidth
                if stacked {
                    let statusHeight = hasStatus ? ceil(statusLabel.sizeThatFits(fit).height) : 0
                    statusFrame = CGRect(x: 4, y: y, width: max(0, width - 8), height: statusHeight)
                    let buttonY = hasStatus ? statusFrame.maxY + RCSpace.sm : y
                    loadOlderFrame = CGRect(x: 0, y: buttonY, width: min(width, buttonSize.width), height: buttonSize.height)
                    y = loadOlderFrame.maxY
                } else {
                    let statusHeight = ceil(statusLabel.sizeThatFits(CGSize(width: inlineStatusWidth, height: .greatestFiniteMagnitude)).height)
                    let rowHeight = max(statusHeight, buttonSize.height)
                    statusFrame = CGRect(x: 4, y: y + ((rowHeight - statusHeight) / 2).rounded(), width: max(0, inlineStatusWidth - 4), height: statusHeight)
                    loadOlderFrame = CGRect(x: width - buttonSize.width, y: y + ((rowHeight - buttonSize.height) / 2).rounded(), width: buttonSize.width, height: buttonSize.height)
                    y += rowHeight
                }
            } else {
                let statusHeight = ceil(statusLabel.sizeThatFits(CGSize(width: max(0, width - 8), height: .greatestFiniteMagnitude)).height)
                statusFrame = CGRect(x: 4, y: y, width: max(0, width - 8), height: statusHeight)
                y = statusFrame.maxY
            }
            y += RCSpace.sm
        }

        var errorFrame = CGRect.zero
        if !loadMoreErrorCallout.isHidden {
            let errorHeight = ceil(loadMoreErrorCallout.sizeThatFits(fit).height)
            errorFrame = CGRect(x: 0, y: y, width: width, height: errorHeight)
            y = errorFrame.maxY + RCSpace.sm
        }

        return Layout(
            titleFrame: titleFrame,
            staleFrame: staleFrame,
            searchFrame: searchFrame,
            chipScrollFrame: chipScrollFrame,
            chipFrames: chipFrames,
            chipContentWidth: chipContentWidth,
            statusFrame: statusFrame,
            loadOlderFrame: loadOlderFrame,
            errorFrame: errorFrame,
            height: ceil(y + RCSpace.xs)
        )
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: makeLayout(width: size.width).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = makeLayout(width: bounds.width)
        largeTitle.frame = layout.titleFrame
        if !staleNotice.isHidden { staleNotice.frame = layout.staleFrame }
        searchField.frame = layout.searchFrame
        chipScrollView.frame = layout.chipScrollFrame
        chipScrollView.contentSize = CGSize(width: layout.chipContentWidth, height: layout.chipScrollFrame.height)
        let visibleChips: [RelayAdminFilterChipControl] = clearChip.isHidden
            ? [eventChip, actorChip, timeChip]
            : [eventChip, actorChip, timeChip, clearChip]
        for (chip, frame) in zip(visibleChips, layout.chipFrames) {
            chip.frame = RCLayout.pixelAligned(frame)
        }
        statusLabel.frame = RCLayout.pixelAligned(layout.statusFrame)
        if !loadOlderButton.isHidden {
            loadOlderButton.frame = RCLayout.pixelAligned(layout.loadOlderFrame)
        }
        if !loadMoreErrorCallout.isHidden {
            loadMoreErrorCallout.frame = layout.errorFrame
        }
    }
}
