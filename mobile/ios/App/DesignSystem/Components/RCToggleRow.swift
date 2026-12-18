import UIKit

/// List row with a trailing system `UISwitch` and an optional busy spinner
/// that replaces the switch without changing the row height.
///
/// Shares `RCListRow`'s metrics (optional 40 pt icon tile, title, optional
/// detail) and participates in `RCListGroupView` separator hiding and height
/// propagation. Tapping anywhere on the row or toggling the switch directly
/// fires `onChange` once.
@MainActor
final class RCToggleRow: RCControl, RCListGroupRow {
    struct Content: Equatable, Sendable {
        var title: String
        var detail: String?
        var glyph: RCIconGlyph?
        var tileTone: RCIconTile.Tone = .accent
        var isOn = false
        var isEnabled = true
        var isBusy = false

        init(
            title: String,
            detail: String? = nil,
            glyph: RCIconGlyph? = nil,
            tileTone: RCIconTile.Tone = .accent,
            isOn: Bool = false,
            isEnabled: Bool = true,
            isBusy: Bool = false
        ) {
            self.title = title
            self.detail = detail
            self.glyph = glyph
            self.tileTone = tileTone
            self.isOn = isOn
            self.isEnabled = isEnabled
            self.isBusy = isBusy
        }
    }

    /// Resolved geometry of a toggle row for one width and trait environment.
    struct Layout: Equatable {
        var size: CGSize
        var tileFrame: CGRect
        var titleFrame: CGRect
        var detailFrame: CGRect
        var switchFrame: CGRect
        var spinnerFrame: CGRect
    }

    let toggleSwitch = UISwitch()
    private(set) var content: Content
    /// Called once per user-initiated toggle (row tap, switch tap, or VoiceOver).
    var onChange: ((Bool) -> Void)?
    /// Haptic played on row-body taps (`UISwitch` provides its own when tapped directly).
    var haptic: RCHaptics.Kind? = .selection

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

    var glyph: RCIconGlyph? {
        get { content.glyph }
        set {
            var next = content
            next.glyph = newValue
            configure(next, animated: false)
        }
    }

    var tileTone: RCIconTile.Tone {
        get { content.tileTone }
        set {
            var next = content
            next.tileTone = newValue
            configure(next, animated: false)
        }
    }

    var isOn: Bool {
        get { content.isOn }
        set { setOn(newValue, animated: false) }
    }

    override var isEnabled: Bool {
        get { super.isEnabled }
        set {
            guard newValue != super.isEnabled || newValue != content.isEnabled else { return }
            super.isEnabled = newValue
            var next = content
            next.isEnabled = newValue
            configure(next, animated: false)
        }
    }

    var isBusy: Bool {
        get { content.isBusy }
        set { setBusy(newValue, animated: window != nil) }
    }

    var accessibilityHintText: String? {
        didSet { accessibilityHint = accessibilityHintText }
    }

    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    static let insets = RCListRow.insets
    static let tileSide = RCListRow.tileSide
    static let spinnerDiameter: CGFloat = 20
    private static let detailSpacing: CGFloat = 2

    private let tile: RCIconTile
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let detailLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let spinner = RCSpinner(diameter: RCToggleRow.spinnerDiameter, lineWidth: 2)
    private var highlight: RCRowHighlight?
    private var layoutCache: [(key: LayoutKey, layout: Layout)] = []
    private var hasConfigured = false

    init(
        title: String,
        detail: String? = nil,
        glyph: RCIconGlyph? = nil,
        tileTone: RCIconTile.Tone = .accent,
        isOn: Bool = false
    ) {
        let initial = Content(title: title, detail: detail, glyph: glyph, tileTone: tileTone, isOn: isOn)
        self.content = initial
        tile = RCIconTile(glyph: glyph ?? .settings, tone: tileTone, side: Self.tileSide)
        super.init(frame: .zero)
        addSubview(tile)
        configure(initial, animated: false)
    }

    init(content: Content) {
        self.content = content
        tile = RCIconTile(glyph: content.glyph ?? .settings, tone: content.tileTone, side: Self.tileSide)
        super.init(frame: .zero)
        addSubview(tile)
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

        titleLabel.lineBreakMode = .byTruncatingTail
        for view in [titleLabel, detailLabel] as [UIView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }

        toggleSwitch.isAccessibilityElement = false
        toggleSwitch.addTarget(self, action: #selector(switchValueChanged), for: .valueChanged)
        addSubview(toggleSwitch)

        spinner.hidesWhenStopped = false
        spinner.alpha = 0
        spinner.isHidden = true
        addSubview(spinner)

        addTapAction { [weak self] in self?.handleRowTap() }
    }

    // MARK: State & content

    /// Programmatically sets `isOn` without invoking `onChange`.
    func setOn(_ on: Bool, animated: Bool) {
        var next = content
        next.isOn = on
        configure(next, animated: animated)
    }

    /// Replaces the switch with an in-place spinner while keeping row height fixed.
    func setBusy(_ busy: Bool, animated: Bool) {
        var next = content
        next.isBusy = busy
        configure(next, animated: animated)
    }

    func configure(_ content: Content, animated: Bool = false) {
        let old = self.content
        guard content != old || !hasConfigured else { return }
        let animate = animated && hasConfigured && window != nil && bounds.width > 0
        let firstConfigure = !hasConfigured
        hasConfigured = true
        self.content = content
        if super.isEnabled != content.isEnabled {
            super.isEnabled = content.isEnabled
        }

        titleLabel.text = content.title
        titleLabel.color = content.isEnabled ? RCColor.text : RCColor.textSecondary
        detailLabel.text = content.detail
        detailLabel.isHidden = content.detail?.isEmpty != false
        if let glyph = content.glyph { tile.glyph = glyph }
        tile.tone = content.isEnabled ? content.tileTone : .muted
        tile.isHidden = content.glyph == nil

        if toggleSwitch.isOn != content.isOn {
            toggleSwitch.setOn(content.isOn, animated: animate)
        }
        toggleSwitch.isEnabled = canInteract
        // Kept in step with `isEnabled` on every change, not only busy ones:
        // re-enabling a row that was never busy must make the switch tappable.
        toggleSwitch.isUserInteractionEnabled = canInteract
        if firstConfigure || old.isBusy != content.isBusy {
            applyBusyState(content.isBusy, animated: animate)
        }
        if !canInteract {
            highlight?.cancel()
        }

        updateAccessibility()

        let layoutAffectsGeometry = firstConfigure
            || old.title != content.title
            || old.detail != content.detail
            || (old.glyph == nil) != (content.glyph == nil)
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

    private var canInteract: Bool {
        content.isEnabled && !content.isBusy
    }

    private func applyBusyState(_ busy: Bool, animated: Bool) {
        if busy {
            spinner.isHidden = false
            spinner.startAnimating()
        }
        let changes: @MainActor () -> Void = {
            self.toggleSwitch.alpha = busy ? 0 : 1
            self.spinner.alpha = busy ? 1 : 0
        }
        let finish: @MainActor (Bool) -> Void = { _ in
            if !self.content.isBusy {
                self.spinner.stopAnimating()
                self.spinner.isHidden = true
            }
            self.toggleSwitch.isHidden = self.content.isBusy
        }
        if animated {
            toggleSwitch.isHidden = false
            RCMotion.animate(duration: RCMotion.quickDuration, animations: changes, completion: finish)
        } else {
            toggleSwitch.isHidden = busy
            changes()
            finish(true)
        }
    }

    override func updateAppearance() {
        highlight?.updateAppearance()
        toggleSwitch.onTintColor = RCColor.accent.resolved(for: self)
        spinner.tintColor = RCColor.textTertiary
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
        guard canInteract else { return }
        highlight?.touchesBegan(touches)
        if let haptic { RCHaptics.prepare(haptic) }
        super.touchesBegan(touches, with: event)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            highlight?.setHighlighted(isHighlighted, enabled: canInteract)
        }
    }

    private func handleRowTap() {
        guard canInteract else { return }
        highlight?.flashIfNeeded()
        if let haptic { RCHaptics.play(haptic) }
        let next = !content.isOn
        content.isOn = next
        // Programmatic `setOn` on `UISwitch` does not emit `.valueChanged`, so `onChange` fires once.
        toggleSwitch.setOn(next, animated: window != nil)
        updateAccessibility()
        sendActions(for: .valueChanged)
        onChange?(next)
    }

    @objc private func switchValueChanged() {
        guard canInteract else {
            toggleSwitch.setOn(content.isOn, animated: false)
            return
        }
        let next = toggleSwitch.isOn
        content.isOn = next
        updateAccessibility()
        sendActions(for: .valueChanged)
        onChange?(next)
    }

    // MARK: Accessibility

    private func updateAccessibility() {
        if let detail = content.detail, !detail.isEmpty {
            accessibilityLabel = "\(content.title), \(detail)"
        } else {
            accessibilityLabel = content.title
        }
        accessibilityValue = content.isOn ? "On" : "Off"
        var traits: UIAccessibilityTraits = .button
        if !canInteract { traits.insert(.notEnabled) }
        if content.isBusy { traits.insert(.updatesFrequently) }
        accessibilityTraits = traits
        accessibilityHint = accessibilityHintText
    }

    override func accessibilityActivate() -> Bool {
        guard canInteract else { return false }
        handleRowTap()
        return true
    }

    // MARK: Layout

    private struct LayoutKey: Equatable {
        var width: CGFloat
        var category: UIContentSizeCategory
        var direction: UITraitEnvironmentLayoutDirection
        var switchSize: CGSize
    }

    private func invalidateLayoutCache() {
        layoutCache.removeAll(keepingCapacity: true)
    }

    private var switchSize: CGSize {
        let fitted = toggleSwitch.sizeThatFits(.zero)
        return CGSize(width: max(fitted.width, Self.spinnerDiameter), height: max(fitted.height, Self.spinnerDiameter))
    }

    func layout(forWidth width: CGFloat) -> Layout {
        let size = switchSize
        let key = LayoutKey(
            width: width,
            category: traitCollection.preferredContentSizeCategory,
            direction: traitCollection.layoutDirection,
            switchSize: size
        )
        if let hit = layoutCache.first(where: { $0.key == key }) { return hit.layout }
        let computed = Self.layout(for: content, width: width, traits: traitCollection, switchSize: size)
        if layoutCache.count >= 6 { layoutCache.removeFirst() }
        layoutCache.append((key, computed))
        return computed
    }

    /// Computes row geometry without a view (deterministic, testable).
    static func layout(
        for content: Content,
        width: CGFloat,
        traits: UITraitCollection,
        switchSize: CGSize = CGSize(width: 51, height: 31)
    ) -> Layout {
        let width = max(0, width)
        let hasTile = content.glyph != nil
        let detail = content.detail.flatMap { $0.isEmpty ? nil : $0 }
        let trailingSize = CGSize(width: max(switchSize.width, spinnerDiameter), height: max(switchSize.height, spinnerDiameter))

        let textX = insets.left + (hasTile ? tileSide + RCSpace.md : 0)
        let switchX = max(textX, width - insets.right - trailingSize.width)
        let textWidth = max(0, switchX - RCSpace.md - textX)

        let titleLineHeight = RCTypography.lineHeight(.bodyStrong, compatibleWith: traits)
        let titleLines = min(2, ListTextMetrics.lineCount(content.title, style: .bodyStrong, width: textWidth, traits: traits))
        let titleHeight = CGFloat(titleLines) * titleLineHeight
        let detailHeight = detail.map { ListTextMetrics.wrappingHeight($0, style: .footnote, width: textWidth, traits: traits) } ?? 0
        let textHeight = titleHeight + (detail == nil ? 0 : detailSpacing + detailHeight)

        let contentHeight = max(hasTile ? tileSide : 0, textHeight, trailingSize.height)
        let height = max(RCLayout.minimumHitTarget, ceil(contentHeight + insets.top + insets.bottom))

        let tileFrame = hasTile
            ? CGRect(x: insets.left, y: ((height - tileSide) / 2).rounded(), width: tileSide, height: tileSide)
            : .zero
        let textTop = ((height - textHeight) / 2).rounded()
        let titleFrame = CGRect(x: textX, y: textTop, width: textWidth, height: titleHeight)
        let detailFrame = detail != nil
            ? CGRect(x: textX, y: titleFrame.maxY + detailSpacing, width: textWidth, height: detailHeight)
            : .zero
        let switchFrame = CGRect(
            x: switchX,
            y: ((height - trailingSize.height) / 2).rounded(),
            width: trailingSize.width,
            height: trailingSize.height
        )
        let spinnerFrame = CGRect(
            x: (switchFrame.midX - spinnerDiameter / 2).rounded(),
            y: (switchFrame.midY - spinnerDiameter / 2).rounded(),
            width: spinnerDiameter,
            height: spinnerDiameter
        )

        var result = Layout(
            size: CGSize(width: width, height: height),
            tileFrame: tileFrame,
            titleFrame: titleFrame,
            detailFrame: detailFrame,
            switchFrame: switchFrame,
            spinnerFrame: spinnerFrame
        )
        if traits.layoutDirection == .rightToLeft {
            func mirror(_ rect: CGRect) -> CGRect {
                rect == .zero ? rect : CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
            }
            result.tileFrame = mirror(result.tileFrame)
            result.titleFrame = mirror(result.titleFrame)
            result.detailFrame = mirror(result.detailFrame)
            result.switchFrame = mirror(result.switchFrame)
            result.spinnerFrame = mirror(result.spinnerFrame)
        }
        return result
    }

    override var intrinsicContentSize: CGSize {
        let fallbackHeight = max(RCLayout.minimumHitTarget, switchSize.height + Self.insets.top + Self.insets.bottom)
        return CGSize(width: UIView.noIntrinsicMetric, height: bounds.width > 0 ? layout(forWidth: bounds.width).size.height : fallbackHeight)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(forWidth: size.width).size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight?.layout(in: bounds)
        let resolved = layout(forWidth: bounds.width)
        if content.glyph != nil { tile.frame = resolved.tileFrame }
        titleLabel.frame = resolved.titleFrame
        if content.detail?.isEmpty == false { detailLabel.frame = resolved.detailFrame }
        toggleSwitch.frame = resolved.switchFrame
        spinner.frame = resolved.spinnerFrame
    }
}
