import UIKit

/// Four bars that follow an audio level. Driven by the owner's display link
/// only while audio is live; static under Reduce Motion (bars show presence,
/// not level).
@MainActor
final class RemoteAudioLevelMeter: RCView {
    static let size = CGSize(width: 20, height: 16)
    private static let weights: [CGFloat] = [0.55, 1, 0.75, 0.4]
    private let bars: [CALayer] = (0..<4).map { _ in CALayer() }
    private var displayed: CGFloat = 0
    var tint: UIColor = RCColor.accent { didSet { updateAppearance() } }

    override func setUp() {
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        bars.forEach(layer.addSublayer)
    }

    override func updateAppearance() {
        let color = tint.cgColor(for: self)
        bars.forEach { $0.backgroundColor = color }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize { Self.size }
    override var intrinsicContentSize: CGSize { Self.size }

    /// `level` in 0...1. Falls slowly and rises at once, like a VU meter.
    func setLevel(_ level: Float) {
        let target = CGFloat(max(0, min(1, level)))
        let next = RCMotion.reduceMotion ? (target > 0.02 ? 0.6 : 0.15) : max(target, displayed * 0.8)
        guard abs(next - displayed) > 0.01 else { return }
        displayed = next
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width: CGFloat = 3
        let gap = (bounds.width - width * CGFloat(bars.count)) / CGFloat(bars.count - 1)
        withoutImplicitAnimations {
            for (index, bar) in bars.enumerated() {
                // Square-root response: quiet speech still moves the bars.
                let amount = max(0.18, sqrt(displayed) * Self.weights[index])
                let height = max(width, bounds.height * min(1, amount))
                bar.frame = CGRect(x: CGFloat(index) * (width + gap), y: (bounds.height - height) / 2, width: width, height: height)
                bar.cornerRadius = width / 2
            }
        }
    }
}

/// A Listen lane: icon tile, title, status, live level meter, and a switch
/// that a spinner replaces while the lane starts. The meter's slot is always
/// reserved, so text never reflows when audio starts.
@MainActor
final class RemoteAudioLaneRow: RCControl {
    struct Content: Equatable {
        var title: String
        var detail: String
        var glyph: RCIconGlyph
        var isOn = false
        var isBusy = false
        var isEnabled = true
        var showsMeter = true
    }

    var onChange: ((Bool) -> Void)?
    let meter = RemoteAudioLevelMeter()
    private(set) var content: Content
    private let tile: RCIconTile
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let detailLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let toggle = UISwitch()
    private let spinner = RCSpinner(diameter: 20, lineWidth: 2)
    private static let insets = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 14)
    private static let tileSide: CGFloat = 40

    init(_ content: Content) {
        self.content = content
        tile = RCIconTile(glyph: content.glyph, tone: .accent, side: Self.tileSide)
        super.init(frame: .zero)
        addSubview(tile)
        apply(animated: false)
    }

    override func setUp() {
        isAccessibilityElement = true
        for view in [titleLabel, detailLabel] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }
        toggle.isAccessibilityElement = false
        toggle.addTarget(self, action: #selector(switchChanged), for: .valueChanged)
        addSubview(toggle)
        addSubview(meter)
        spinner.hidesWhenStopped = true
        addSubview(spinner)
        addTapAction { [weak self] in self?.toggleFromTap() }
    }

    override func updateAppearance() {
        toggle.onTintColor = RCColor.accent.resolved(for: self)
        spinner.tintColor = RCColor.textTertiary
    }

    func configure(_ next: Content) {
        guard next != content else { return }
        let reflow = next.title != content.title || next.detail != content.detail
        content = next
        apply(animated: window != nil)
        if reflow {
            invalidateIntrinsicContentSize()
            superview?.setNeedsLayout()
            setNeedsLayout()
        }
    }

    private var canInteract: Bool { content.isEnabled && !content.isBusy }

    private func apply(animated: Bool) {
        titleLabel.text = content.title
        titleLabel.color = content.isEnabled ? RCColor.text : RCColor.textSecondary
        detailLabel.text = content.detail
        tile.glyph = content.glyph
        tile.tone = content.isEnabled ? .accent : .muted
        if toggle.isOn != content.isOn { toggle.setOn(content.isOn, animated: animated) }
        toggle.isEnabled = canInteract
        toggle.isHidden = content.isBusy
        if content.isBusy { spinner.startAnimating() } else { spinner.stopAnimating() }
        let meterVisible = content.showsMeter && content.isOn && !content.isBusy
        if meter.isHidden == meterVisible {
            meter.isHidden = !meterVisible
            if !meterVisible { meter.setLevel(0) }
        }
        accessibilityLabel = content.title
        accessibilityValue = content.isBusy ? "Starting" : (content.isOn ? "On" : "Off")
        accessibilityHint = content.detail
        var traits: UIAccessibilityTraits = .button
        if !canInteract { traits.insert(.notEnabled) }
        accessibilityTraits = traits
    }

    private func toggleFromTap() {
        guard canInteract else { return }
        RCHaptics.play(.selection)
        let next = !content.isOn
        toggle.setOn(next, animated: true)
        onChange?(next)
    }

    @objc private func switchChanged() {
        guard canInteract else {
            toggle.setOn(content.isOn, animated: false)
            return
        }
        onChange?(toggle.isOn)
    }

    override func accessibilityActivate() -> Bool {
        guard canInteract else { return false }
        onChange?(!content.isOn)
        return true
    }

    // MARK: Layout

    private var trailingWidth: CGFloat { max(toggle.sizeThatFits(.zero).width, 20) }

    private func textWidth(for width: CGFloat) -> CGFloat {
        let textX = Self.insets.left + Self.tileSide + RCSpace.md
        let meterSlot = content.showsMeter ? RemoteAudioLevelMeter.size.width + RCSpace.md : 0
        return max(0, width - Self.insets.right - trailingWidth - RCSpace.md - meterSlot - textX)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let width = textWidth(for: size.width)
        let title = titleLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let detail = detailLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let text = ceil(title + 2 + detail)
        return CGSize(width: size.width, height: max(Self.tileSide, text, 31) + Self.insets.top + Self.insets.bottom)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        tile.frame = CGRect(x: Self.insets.left, y: (height - Self.tileSide) / 2, width: Self.tileSide, height: Self.tileSide)
        let switchSize = toggle.sizeThatFits(.zero)
        let trailingX = bounds.width - Self.insets.right - switchSize.width
        toggle.frame = CGRect(x: trailingX, y: (height - switchSize.height) / 2, width: switchSize.width, height: switchSize.height)
        spinner.frame = CGRect(x: trailingX + (switchSize.width - 20) / 2, y: (height - 20) / 2, width: 20, height: 20)
        let meterSize = RemoteAudioLevelMeter.size
        meter.frame = CGRect(x: trailingX - RCSpace.md - meterSize.width, y: (height - meterSize.height) / 2,
                             width: meterSize.width, height: meterSize.height)
        let textX = tile.frame.maxX + RCSpace.md
        let width = textWidth(for: bounds.width)
        let titleHeight = titleLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let detailHeight = detailLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let top = (height - (titleHeight + 2 + detailHeight)) / 2
        titleLabel.frame = CGRect(x: textX, y: top, width: width, height: titleHeight)
        detailLabel.frame = CGRect(x: textX, y: titleLabel.frame.maxY + 2, width: width, height: detailHeight)
    }
}

/// Talk: a full-width button. A tap keeps Talk on until the next tap; holding
/// talks only while pressed. VoiceOver activation toggles the latched mode.
@MainActor
final class RemoteTalkButton: RCControl {
    enum Phase: Equatable {
        case idle
        case starting
        case talking(latched: Bool)

        static let longestCaption = "Tap to keep talking, or hold to talk"
    }

    /// Finger down. The owner starts Talk (hold) or arms a stop.
    var onPressBegan: (() -> Void)?
    /// Finger up or cancelled, with how long it was down.
    var onPressEnded: ((TimeInterval) -> Void)?
    /// The system took the touch (a scroll, a sheet drag, an alert). This is
    /// not a release, so it never counts as a quick tap.
    var onPressCancelled: (() -> Void)?
    var onAccessibilityToggle: (() -> Void)?
    let meter = RemoteAudioLevelMeter()

    private(set) var phase: Phase = .idle
    private let iconView = RCIconView(.mic, pointSize: 20)
    private let titleLabel = RCLabel(style: .bodyStrong, alignment: .center)
    private let captionLabel = RCLabel(style: .caption, alignment: .center)
    private let spinner = RCSpinner(diameter: 18, lineWidth: 2)
    private var pressStart: TimeInterval?
    /// Measures the longest caption, so the button never changes height.
    private let sizingCaption = RCLabel(Phase.longestCaption, style: .caption, alignment: .center)
    private static let minimumHeight: CGFloat = 64

    override func setUp() {
        isAccessibilityElement = true
        accessibilityLabel = "Talk"
        layer.cornerCurve = .continuous
        layer.cornerRadius = RCRadius.lg
        for view in [iconView, titleLabel, captionLabel, meter, spinner] as [UIView] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        spinner.hidesWhenStopped = true
        // Hidden but in the hierarchy, so it follows Dynamic Type.
        sizingCaption.isHidden = true
        addSubview(sizingCaption)
        apply()
    }

    func configure(phase: Phase, enabled: Bool) {
        guard phase != self.phase || enabled != isEnabled else { return }
        self.phase = phase
        isEnabled = enabled
        if !enabled { pressStart = nil }
        apply()
    }

    private var isTalking: Bool {
        if case .talking = phase { return true }
        return false
    }

    private func apply() {
        switch phase {
        case .idle:
            titleLabel.text = "Talk"
            captionLabel.text = Phase.longestCaption
        case .starting:
            titleLabel.text = "Starting"
            captionLabel.text = "Opening the microphone"
        case let .talking(latched):
            titleLabel.text = "Talking"
            captionLabel.text = latched ? "Tap to stop" : "Release to stop"
        }
        iconView.isHidden = phase == .starting
        if phase == .starting { spinner.startAnimating() } else { spinner.stopAnimating() }
        meter.isHidden = !isTalking
        if !isTalking { meter.setLevel(0) }
        accessibilityValue = isTalking ? "On" : (phase == .starting ? "Starting" : "Off")
        accessibilityHint = isTalking ? "Double-tap to stop talking." : "Double-tap to start talking. Double-tap again to stop."
        var traits: UIAccessibilityTraits = [.button, .startsMediaSession]
        if !isEnabled { traits.insert(.notEnabled) }
        accessibilityTraits = traits
        alpha = isEnabled ? 1 : 0.45
        withoutImplicitAnimations { updateAppearance() }
        setNeedsLayout()
    }

    override func updateAppearance() {
        let talking = isTalking
        layer.backgroundColor = (talking ? RCColor.accent : RCColor.elevated).cgColor(for: self)
        layer.borderColor = (talking ? RCColor.accent : RCColor.lineStrong).cgColor(for: self)
        layer.borderWidth = talking ? 0 : RCLayout.hairline
        let ink = talking ? RCColor.onAccent : RCColor.text
        iconView.tintColor = ink
        titleLabel.color = ink
        captionLabel.color = talking ? RCColor.onAccent.withAlphaComponent(0.8) : RCColor.textSecondary
        meter.tint = ink
        spinner.tintColor = RCColor.textSecondary
    }

    // MARK: Touch

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled else { return false }
        pressStart = touch.timestamp
        RCHaptics.play(.light)
        setPressed(true)
        onPressBegan?()
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        finishPress(at: touch?.timestamp)
    }

    override func cancelTracking(with event: UIEvent?) {
        setPressed(false)
        guard pressStart != nil else { return }
        pressStart = nil
        onPressCancelled?()
    }

    private func finishPress(at timestamp: TimeInterval?) {
        setPressed(false)
        guard let start = pressStart else { return }
        pressStart = nil
        let end = timestamp ?? ProcessInfo.processInfo.systemUptime
        onPressEnded?(max(0, end - start))
    }

    private func setPressed(_ pressed: Bool) {
        let scale: CGFloat = pressed && !RCMotion.reduceMotion ? 0.98 : 1
        RCMotion.animate(duration: RCMotion.quickDuration) { self.transform = CGAffineTransform(scaleX: scale, y: scale) }
    }

    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        onAccessibilityToggle?()
        return true
    }

    // MARK: Layout

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let title = RCTypography.lineHeight(.bodyStrong, compatibleWith: traitCollection)
        let captionWidth = max(0, size.width - 32)
        let caption = sizingCaption.sizeThatFits(CGSize(width: captionWidth, height: .greatestFiniteMagnitude)).height
        return CGSize(width: size.width, height: max(Self.minimumHeight, ceil(title + 2 + caption + 22)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let title = RCTypography.lineHeight(.bodyStrong, compatibleWith: traitCollection)
        let captionWidth = max(0, bounds.width - 32)
        let caption = captionLabel.sizeThatFits(CGSize(width: captionWidth, height: .greatestFiniteMagnitude)).height
        let top = (bounds.height - (title + 2 + caption)) / 2
        let titleWidth = min(titleLabel.sizeThatFits(CGSize(width: bounds.width, height: title)).width, max(0, bounds.width - 120))
        let groupWidth = 20 + 8 + titleWidth + 8 + RemoteAudioLevelMeter.size.width
        let groupX = (bounds.width - groupWidth) / 2
        iconView.frame = CGRect(x: groupX, y: top + (title - 20) / 2, width: 20, height: 20)
        spinner.frame = CGRect(x: groupX + 1, y: top + (title - 18) / 2, width: 18, height: 18)
        titleLabel.frame = CGRect(x: groupX + 28, y: top, width: titleWidth, height: title)
        meter.frame = CGRect(x: titleLabel.frame.maxX + 8, y: top + (title - RemoteAudioLevelMeter.size.height) / 2,
                             width: RemoteAudioLevelMeter.size.width, height: RemoteAudioLevelMeter.size.height)
        captionLabel.frame = CGRect(x: 16, y: top + title + 2, width: captionWidth, height: caption)
    }
}

/// The device-side recording: status line and its actions. The card keeps
/// one height across idle, recording and finished states.
@MainActor
final class RemoteAudioRecordingView: RCView {
    enum Action { case record, stop, save, delete }

    struct Content: Equatable {
        var title: String
        var detail: String
        var glyph: RCIconGlyph
        var live: Bool
        var actions: [Action]
        var busy: Action?
        var isEnabled: Bool
    }

    var onAction: ((Action) -> Void)?
    private(set) var content: Content?
    /// Every title and detail the card can show; its height fits the
    /// tallest, so changing state never moves the rows around it.
    var reservedTexts: [(title: String, detail: String)] = [] {
        didSet {
            cachedReservedWidth = -1
            setNeedsLayout()
        }
    }
    private var cachedReservedWidth: CGFloat = -1
    private var cachedReservedCategory: UIContentSizeCategory?
    private var cachedReservedHeight: CGFloat = 0
    private let sizingTitle = RCLabel(style: .bodyStrong, lines: 2)
    private let sizingDetail = RCLabel(style: .footnote, lines: 0)
    private let tile = RCIconTile(glyph: .mic, tone: .accent, side: 40)
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 2)
    private let detailLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let primary = RCButton(variant: .secondary, size: .small)
    private let secondary = RCButton(variant: .ghost, size: .small)
    private var primaryAction: Action?
    private var secondaryAction: Action?

    override func setUp() {
        [tile, titleLabel, detailLabel, primary, secondary].forEach(addSubview)
        // Hidden but in the hierarchy, so they follow Dynamic Type.
        for label in [sizingTitle, sizingDetail] {
            label.isHidden = true
            addSubview(label)
        }
        primary.onTap = { [weak self] in self?.primaryAction.map { self?.onAction?($0) } }
        secondary.onTap = { [weak self] in self?.secondaryAction.map { self?.onAction?($0) } }
    }

    func configure(_ next: Content) {
        guard next != content else { return }
        let reflow = next.title != content?.title || next.detail != content?.detail || next.actions != content?.actions
        content = next
        titleLabel.text = next.title
        titleLabel.color = next.isEnabled ? RCColor.text : RCColor.textSecondary
        detailLabel.text = next.detail
        tile.glyph = next.glyph
        tile.tone = !next.isEnabled ? .muted : (next.live ? .danger : .accent)
        primaryAction = next.actions.first
        secondaryAction = next.actions.dropFirst().first
        configure(primary, primaryAction, next)
        configure(secondary, secondaryAction, next)
        if reflow { setNeedsLayout() }
    }

    private func configure(_ button: RCButton, _ action: Action?, _ content: Content) {
        button.isHidden = action == nil
        guard let action else { return }
        switch action {
        case .record:
            button.title = "Record"
            button.icon = .circleDot
            button.variant = .secondary
        case .stop:
            button.title = "Stop"
            button.icon = .square
            button.variant = .destructiveSoft
        case .save:
            button.title = "Save"
            button.icon = .share
            button.variant = .secondary
        case .delete:
            button.title = "Delete"
            button.icon = .trash2
            button.variant = .ghost
        }
        button.isEnabled = content.isEnabled && content.busy == nil
        button.setLoading(content.busy == action, animated: window != nil)
    }

    private var stacksButtons: Bool { traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(width: size.width, apply: false))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        _ = layout(width: bounds.width, apply: true)
    }

    private func layout(width: CGFloat, apply: Bool) -> CGFloat {
        let inset: CGFloat = 12
        let textX = inset + 40 + RCSpace.md
        let textWidth = max(0, width - textX - 14)
        let fit = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        let titleHeight = titleLabel.sizeThatFits(fit).height
        let detailHeight = detailLabel.sizeThatFits(fit).height
        let textHeight = titleHeight + 2 + detailHeight
        let category = traitCollection.preferredContentSizeCategory
        if cachedReservedWidth != textWidth || cachedReservedCategory != category {
            var measured: CGFloat = 0
            for text in reservedTexts {
                sizingTitle.text = text.title
                sizingDetail.text = text.detail
                measured = max(measured, sizingTitle.sizeThatFits(fit).height + 2 + sizingDetail.sizeThatFits(fit).height)
            }
            cachedReservedWidth = textWidth
            cachedReservedCategory = category
            cachedReservedHeight = measured
        }
        let reserved = max(textHeight, cachedReservedHeight)
        let headerHeight = max(40, reserved)
        var y = inset
        if apply {
            tile.frame = CGRect(x: inset, y: y + (headerHeight - 40) / 2, width: 40, height: 40)
            titleLabel.frame = CGRect(x: textX, y: y + (headerHeight - textHeight) / 2, width: textWidth, height: titleHeight)
            detailLabel.frame = CGRect(x: textX, y: titleLabel.frame.maxY + 2, width: textWidth, height: detailHeight)
        }
        y += headerHeight + RCSpace.md
        let buttonsX = textX
        let buttonsWidth = max(0, width - buttonsX - 14)
        let visible = [primary, secondary].filter { !$0.isHidden }
        if stacksButtons {
            for button in visible {
                let height = ceil(button.sizeThatFits(CGSize(width: buttonsWidth, height: .greatestFiniteMagnitude)).height)
                if apply { button.frame = CGRect(x: buttonsX, y: y, width: buttonsWidth, height: height) }
                y += height + RCSpace.sm
            }
            y -= visible.isEmpty ? 0 : RCSpace.sm
        } else {
            var x = buttonsX
            var rowHeight: CGFloat = RCButton.Size.small.height
            for button in visible {
                let size = button.sizeThatFits(CGSize(width: buttonsWidth, height: .greatestFiniteMagnitude))
                let buttonWidth = min(ceil(max(size.width, 96)), buttonsWidth)
                rowHeight = max(rowHeight, ceil(size.height))
                if apply { button.frame = CGRect(x: x, y: y, width: buttonWidth, height: ceil(size.height)) }
                x += buttonWidth + RCSpace.sm
            }
            y += rowHeight
        }
        return ceil(y + inset)
    }
}
