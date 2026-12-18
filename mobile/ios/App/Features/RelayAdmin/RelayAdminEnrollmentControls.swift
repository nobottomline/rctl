import UIKit

/// Segmented control that supports in-place title updates (e.g. "Active 2" /
/// "History 3") without rebuilding subviews or losing VoiceOver focus.
/// Mirrors `RCSegmentedControl` tokens, geometry, spring thumb and touch tracking.
@MainActor
final class EnrollmentSegmentedControl: RCControl {
    struct Segment: Equatable {
        var title: String
        var accessibilityLabel: String
        var accessibilityIdentifier: String

        init(title: String, accessibilityLabel: String? = nil, accessibilityIdentifier: String) {
            self.title = title
            self.accessibilityLabel = accessibilityLabel ?? title
            self.accessibilityIdentifier = accessibilityIdentifier
        }
    }

    private(set) var segments: [Segment]
    private(set) var selectedIndex: Int
    var onChange: ((Int) -> Void)?

    static let trackInset: CGFloat = 3
    private static let minimumHeight: CGFloat = 40
    private static let segmentPadding: CGFloat = 12
    private static let pressedAlpha: CGFloat = 0.4
    private static let thumbPressScale: CGFloat = 0.95

    private let thumbView = UIView()
    private var labels: [RCLabel] = []
    private var elements: [EnrollmentSegmentElement] = []
    private var thumbIndex: Int
    private var isDraggingThumb = false
    private var pressedIndex: Int?
    private var appliedColors: [UIColor] = []

    init(segments: [Segment], selectedIndex: Int = 0) {
        self.segments = segments
        let initial = segments.indices.contains(selectedIndex) ? selectedIndex : 0
        self.selectedIndex = initial
        thumbIndex = initial
        super.init(frame: .zero)
        rebuildSegments()
        updateAppearance()
    }

    override func setUp() {
        isAccessibilityElement = false
        accessibilityContainerType = .semanticGroup
        thumbView.isUserInteractionEnabled = false
        addSubview(thumbView)
    }

    func updateSegments(_ next: [Segment]) {
        guard next != segments else { return }
        let countChanged = next.count != segments.count
        segments = next
        if countChanged {
            if !segments.indices.contains(selectedIndex) {
                selectedIndex = 0
                thumbIndex = 0
            }
            rebuildSegments()
            updateAppearance()
        } else {
            for (index, segment) in segments.enumerated() {
                labels[index].text = segment.title
            }
            updateAccessibilityElements()
        }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func setSelectedIndex(_ index: Int, animated: Bool) {
        guard segments.indices.contains(index), index != selectedIndex || thumbIndex != index else { return }
        selectedIndex = index
        thumbIndex = index
        if animated, window != nil {
            RCMotion.animate(RCMotion.snappy) { self.layoutThumb() }
            applySelectionAppearance(animated: true)
        } else {
            setNeedsLayout()
            applySelectionAppearance(animated: false)
        }
        updateAccessibilityElements()
    }

    private func rebuildSegments() {
        labels.forEach { $0.removeFromSuperview() }
        labels = segments.map { segment in
            let label = RCLabel(segment.title, style: .footnoteStrong, alignment: .center)
            label.usesMonospacedDigits = true
            label.isUserInteractionEnabled = false
            label.isAccessibilityElement = false
            addSubview(label)
            return label
        }
        elements = segments.indices.map { index in
            let element = EnrollmentSegmentElement(accessibilityContainer: self)
            element.onActivate = { [weak self] in self?.activateFromAccessibility(index) ?? false }
            return element
        }
        appliedColors = []
        updateAccessibilityElements()
    }

    // MARK: Appearance

    override func updateAppearance() {
        withoutImplicitAnimations {
            layer.backgroundColor = RCColor.surfaceSunken.cgColor(for: self)
            layer.borderColor = RCColor.line.cgColor(for: self)
            layer.borderWidth = RCLayout.hairline
            thumbView.layer.borderWidth = RCLayout.hairline
            thumbView.layer.borderColor = RCColor.line.cgColor(for: self)
            thumbView.backgroundColor = RCColor.elevated
        }
        applySelectionAppearance(animated: false)
        applyThumbShadow()
    }

    private func applySelectionAppearance(animated requested: Bool) {
        guard labels.count == segments.count else { return }
        let animated = requested && window != nil
        var colors: [UIColor] = []
        for index in segments.indices {
            let color: UIColor = index == thumbIndex ? RCColor.text : RCColor.textTertiary
            colors.append(color)
            let changed = appliedColors.count != segments.count || appliedColors[index] != color
            guard changed else { continue }
            let label = labels[index]
            if animated {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = RCMotion.quickDuration
                label.layer.add(fade, forKey: "rc.crossfade")
            }
            label.color = color
        }
        appliedColors = colors
    }

    private func applyThumbShadow() {
        guard thumbView.bounds.width > 0 else { return }
        let path = UIBezierPath.continuousRoundedRect(thumbView.bounds, radius: thumbCornerRadius).cgPath
        withoutImplicitAnimations {
            RCShadow.contact.apply(to: thumbView.layer, path: path, traits: traitCollection)
        }
    }

    // MARK: Layout

    private var trackHeight: CGFloat {
        max(Self.minimumHeight, ceil(RCTypography.lineHeight(.footnoteStrong, compatibleWith: traitCollection) + 14))
    }

    private var thumbCornerRadius: CGFloat { RCRadius.md - Self.trackInset }

    override var intrinsicContentSize: CGSize { sizeThatFits(.zero) }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let naturalWidths = labels.map {
            max(RCLayout.minimumHitTarget, ceil($0.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: trackHeight)).width + Self.segmentPadding * 2))
        }
        let natural = ceil((naturalWidths.max() ?? 0) * CGFloat(segments.count) + Self.trackInset * 2)
        let width = size.width > 0 && size.width < .greatestFiniteMagnitude / 2 ? size.width : natural
        return CGSize(width: width, height: trackHeight)
    }

    private func segmentFrame(at index: Int) -> CGRect {
        let count = max(1, segments.count)
        let width = (bounds.width - Self.trackInset * 2) / CGFloat(count)
        let slot = effectiveUserInterfaceLayoutDirection == .rightToLeft ? count - 1 - index : index
        return CGRect(x: Self.trackInset + CGFloat(slot) * width, y: Self.trackInset, width: width, height: bounds.height - Self.trackInset * 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyCornerRadius(RCRadius.md)
        for index in segments.indices {
            let frame = segmentFrame(at: index)
            let label = labels[index]
            let maxLabelWidth = max(0, frame.width - 12)
            let labelSize = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: frame.height))
            let labelWidth = min(labelSize.width, maxLabelWidth)
            label.frame = RCLayout.pixelAligned(CGRect(
                x: frame.midX - labelWidth / 2,
                y: frame.midY - labelSize.height / 2,
                width: labelWidth,
                height: labelSize.height
            ))
            elements[index].accessibilityFrameInContainerSpace = frame.insetBy(dx: 0, dy: -Self.trackInset)
        }
        let previousThumbSize = thumbView.bounds.size
        layoutThumb()
        withoutImplicitAnimations { thumbView.layer.cornerRadius = thumbCornerRadius }
        thumbView.layer.cornerCurve = .continuous
        if thumbView.bounds.size != previousThumbSize { applyThumbShadow() }
    }

    private func layoutThumb() {
        guard segments.indices.contains(thumbIndex) else { return }
        let frame = segmentFrame(at: thumbIndex)
        thumbView.bounds = CGRect(origin: .zero, size: frame.size)
        thumbView.center = CGPoint(x: frame.midX, y: frame.midY)
    }

    // MARK: Tracking

    private func index(for touch: UITouch) -> Int {
        RCSegmentedControl.segmentIndex(
            atX: touch.location(in: self).x,
            width: bounds.width,
            count: segments.count,
            rightToLeft: effectiveUserInterfaceLayoutDirection == .rightToLeft
        ) ?? 0
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled, !segments.isEmpty else { return false }
        RCHaptics.prepare(.selection)
        let index = index(for: touch)
        if index == selectedIndex {
            isDraggingThumb = true
            setThumbPressed(true)
        } else {
            isDraggingThumb = false
            setPressedIndex(index)
        }
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let index = index(for: touch)
        if isDraggingThumb {
            if index != thumbIndex { slideThumb(to: index) }
        } else {
            setPressedIndex(isTouchInside ? index : nil)
        }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if isDraggingThumb {
            isDraggingThumb = false
            setThumbPressed(false)
            if thumbIndex != selectedIndex { commit(thumbIndex, playHaptic: false) }
        } else {
            setPressedIndex(nil)
            if let touch, isTouchInside {
                let index = index(for: touch)
                if index != selectedIndex { commit(index, playHaptic: true) }
            }
        }
    }

    override func cancelTracking(with event: UIEvent?) {
        setPressedIndex(nil)
        if isDraggingThumb {
            isDraggingThumb = false
            setThumbPressed(false)
            if thumbIndex != selectedIndex {
                thumbIndex = selectedIndex
                RCMotion.animate(RCMotion.snappy) { self.layoutThumb() }
                applySelectionAppearance(animated: true)
            }
        }
    }

    private func slideThumb(to index: Int) {
        thumbIndex = index
        RCHaptics.play(.selection)
        RCMotion.animate(RCMotion.snappy) { self.layoutThumb() }
        applySelectionAppearance(animated: true)
    }

    private func commit(_ index: Int, playHaptic: Bool) {
        if playHaptic { RCHaptics.play(.selection) }
        setSelectedIndex(index, animated: true)
        sendActions(for: .valueChanged)
        onChange?(index)
    }

    private func setThumbPressed(_ pressed: Bool) {
        guard !RCMotion.reduceMotion else { return }
        RCMotion.animate(RCMotion.snappy) {
            self.thumbView.transform = pressed ? CGAffineTransform(scaleX: Self.thumbPressScale, y: Self.thumbPressScale) : .identity
        }
    }

    private func setPressedIndex(_ index: Int?) {
        guard index != pressedIndex else { return }
        let previous = pressedIndex
        pressedIndex = index
        RCMotion.animate(duration: index == nil ? RCMotion.releaseDuration : RCMotion.pressDuration) {
            if let previous, self.labels.indices.contains(previous) {
                self.labels[previous].alpha = 1
            }
            if let index, self.labels.indices.contains(index) {
                self.labels[index].alpha = Self.pressedAlpha
            }
        }
    }

    // MARK: Accessibility

    override var accessibilityElements: [Any]? {
        get { elements }
        set {}
    }

    private func updateAccessibilityElements() {
        for (index, element) in elements.enumerated() where segments.indices.contains(index) {
            element.accessibilityLabel = segments[index].accessibilityLabel
            element.accessibilityIdentifier = segments[index].accessibilityIdentifier
            var traits: UIAccessibilityTraits = .button
            if index == selectedIndex { traits.insert(.selected) }
            if !isEnabled { traits.insert(.notEnabled) }
            element.accessibilityTraits = traits
        }
    }

    private func activateFromAccessibility(_ index: Int) -> Bool {
        guard isEnabled, segments.indices.contains(index) else { return false }
        if index != selectedIndex { commit(index, playHaptic: true) }
        return true
    }
}

@MainActor
private final class EnrollmentSegmentElement: UIAccessibilityElement {
    var onActivate: (() -> Bool)?

    override func accessibilityActivate() -> Bool {
        onActivate?() ?? false
    }
}

/// Non-dismissible sheet for determinate-free package downloads with Cancel.
/// `RCDialog.presentProgress` has no cancel button, so package downloads use this.
@MainActor
final class EnrollmentDownloadProgressViewController: UIViewController {
    private let spinner = RCSpinner(diameter: 24, lineWidth: 2.5)
    private let titleLabel = RCLabel(style: .headline, lines: 0)
    private let messageLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary, lines: 0)
    private let cancelButton = RCButton(title: "Cancel", variant: .secondary, size: .medium)
    private let titleText: String
    private let messageText: String
    private let onCancel: @MainActor () -> Void

    private static let padding = UIEdgeInsets(top: 24, left: 20, bottom: 20, right: 20)
    private static let spinnerSide: CGFloat = 24
    private static let spinnerGap: CGFloat = 14
    private static let buttonGap: CGFloat = 20

    init(title: String, message: String, onCancel: @escaping @MainActor () -> Void) {
        titleText = title
        messageText = message
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        spinner.tintColor = RCColor.accent
        spinner.hidesWhenStopped = false
        spinner.startAnimating()
        titleLabel.text = titleText
        titleLabel.accessibilityTraits = .header
        messageLabel.text = messageText
        cancelButton.accessibilityIdentifier = "admin-enrollment-cancel-download"
        cancelButton.onTap = { [weak self] in self?.onCancel() }
        [spinner, titleLabel, messageLabel, cancelButton].forEach(view.addSubview)
        updatePreferredContentSize(width: 340)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        spinner.startAnimating()
    }

    override func accessibilityPerformEscape() -> Bool {
        onCancel()
        return true
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        guard width > 0 else { return }
        let layout = makeLayout(width: width, bottomSafe: view.safeAreaInsets.bottom)
        spinner.frame = layout.spinner
        titleLabel.frame = layout.title
        messageLabel.frame = layout.message
        cancelButton.frame = layout.cancel
        updatePreferredContentSize(width: width)
    }

    private func updatePreferredContentSize(width: CGFloat) {
        let fitted = makeLayout(width: width, bottomSafe: 0)
        let target = CGSize(width: width, height: ceil(fitted.contentHeight))
        if abs(preferredContentSize.height - target.height) > 0.5 || preferredContentSize.width == 0 {
            preferredContentSize = target
        }
    }

    private struct Layout {
        var spinner: CGRect
        var title: CGRect
        var message: CGRect
        var cancel: CGRect
        var contentHeight: CGFloat
    }

    private func makeLayout(width: CGFloat, bottomSafe: CGFloat) -> Layout {
        let inner = max(0, width - Self.padding.left - Self.padding.right)
        let textX = Self.padding.left + Self.spinnerSide + Self.spinnerGap
        let textWidth = max(0, width - textX - Self.padding.right)
        let titleHeight = ceil(titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let messageHeight = ceil(messageLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let top = Self.padding.top
        let firstLine = RCTypography.lineHeight(.headline, compatibleWith: traitCollection)
        let spinnerFrame = CGRect(
            x: Self.padding.left,
            y: top + (firstLine - Self.spinnerSide) / 2,
            width: Self.spinnerSide,
            height: Self.spinnerSide
        )
        let titleFrame = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
        let messageFrame = CGRect(x: textX, y: titleFrame.maxY + 4, width: textWidth, height: messageHeight)
        let headerBottom = max(spinnerFrame.maxY, messageFrame.maxY)
        let buttonHeight = max(RCButton.Size.medium.height, ceil(cancelButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height))
        let cancelFrame = CGRect(x: Self.padding.left, y: headerBottom + Self.buttonGap, width: inner, height: buttonHeight)
        let contentHeight = cancelFrame.maxY + Self.padding.bottom + bottomSafe
        return Layout(spinner: spinnerFrame, title: titleFrame, message: messageFrame, cancel: cancelFrame, contentHeight: contentHeight)
    }
}

/// Monospaced `relay.env` card with selectable text and visually emphasized token.
@MainActor
final class EnrollmentEnvBlockView: RCSurfaceView {
    private let headerIcon = RCIconView(.keyRound, pointSize: 14)
    private let headerLabel = RCLabel("relay.env", style: .monoSmall, color: RCColor.textTertiary)
    private let separator = RCSeparator()
    let textView = UITextView()

    private var relayURL = ""
    private var token = ""

    private static let headerInsets = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
    private static let bodyInsets = UIEdgeInsets(top: 12, left: 14, bottom: 14, right: 14)
    private static let iconGap: CGFloat = 6

    init() {
        super.init(style: .card, cornerRadius: RCRadius.lg)
    }

    override func setUp() {
        super.setUp()
        headerIcon.isAccessibilityElement = false
        headerLabel.accessibilityTraits = .header
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.dataDetectorTypes = []
        textView.accessibilityIdentifier = "admin-enrollment-token-env"
        textView.accessibilityLabel = "relay.env configuration"
        [headerIcon, headerLabel, separator, textView].forEach(contentView.addSubview)
    }

    func configure(relayURL: String, token: String) {
        self.relayURL = relayURL
        self.token = token
        rebuildAttributedText()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    /// Removes the secret from memory and the view when the screen closes.
    func clearSecret() {
        relayURL = ""
        token = ""
        textView.attributedText = nil
        textView.text = ""
    }

    override func updateAppearance() {
        super.updateAppearance()
        headerIcon.tintColor = RCColor.textTertiary
        rebuildAttributedText()
    }

    override func updateTypography() {
        super.updateTypography()
        rebuildAttributedText()
    }

    private func rebuildAttributedText() {
        guard !relayURL.isEmpty || !token.isEmpty else {
            textView.attributedText = nil
            return
        }
        let regularFont = RCTypography.font(.mono, compatibleWith: traitCollection)
        let emphasizedFont = emphasizedMonoFont()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.lineSpacing = 4
        paragraph.paragraphSpacing = 4

        let keyAttrs: [NSAttributedString.Key: Any] = [
            .font: regularFont,
            .foregroundColor: RCColor.textTertiary,
            .paragraphStyle: paragraph,
        ]
        let urlAttrs: [NSAttributedString.Key: Any] = [
            .font: regularFont,
            .foregroundColor: RCColor.text,
            .paragraphStyle: paragraph,
        ]
        let tokenAttrs: [NSAttributedString.Key: Any] = [
            .font: emphasizedFont,
            .foregroundColor: RCColor.accentText,
            .paragraphStyle: paragraph,
        ]

        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: "RELAY_URL=", attributes: keyAttrs))
        result.append(NSAttributedString(string: relayURL, attributes: urlAttrs))
        result.append(NSAttributedString(string: "\n", attributes: keyAttrs))
        result.append(NSAttributedString(string: "ENROLL_TOKEN=", attributes: keyAttrs))
        result.append(NSAttributedString(string: token, attributes: tokenAttrs))
        textView.attributedText = result
    }

    private func emphasizedMonoFont() -> UIFont {
        let spec = RCTextStyle.mono.spec
        let weight: UIFont.Weight = traitCollection.legibilityWeight == .bold ? .bold : .semibold
        let base = UIFont.monospacedSystemFont(ofSize: spec.size, weight: weight)
        let category = traitCollection.preferredContentSizeCategory == .unspecified
            ? UIScreen.main.traitCollection.preferredContentSizeCategory
            : traitCollection.preferredContentSizeCategory
        return UIFontMetrics(forTextStyle: spec.textStyle).scaledFont(
            for: base,
            maximumPointSize: spec.maximumSize,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category == .unspecified ? .large : category)
        )
    }

    private func headerHeight(width: CGFloat) -> CGFloat {
        let iconSide = headerIcon.pointSize
        let labelWidth = max(0, width - Self.headerInsets.left - iconSide - Self.iconGap - Self.headerInsets.right)
        let labelHeight = ceil(headerLabel.sizeThatFits(CGSize(width: labelWidth, height: .greatestFiniteMagnitude)).height)
        return Self.headerInsets.top + max(iconSide, labelHeight) + Self.headerInsets.bottom
    }

    private func bodyHeight(width: CGFloat) -> CGFloat {
        let inner = max(0, width - Self.bodyInsets.left - Self.bodyInsets.right)
        let textHeight = ceil(textView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        return Self.bodyInsets.top + textHeight + Self.bodyInsets.bottom
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let width = max(0, size.width)
        let height = headerHeight(width: width) + RCLayout.hairline + bodyHeight(width: width)
        return CGSize(width: width, height: ceil(height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        let headerH = headerHeight(width: width)
        let iconSide = headerIcon.pointSize
        let labelX = Self.headerInsets.left + iconSide + Self.iconGap
        let labelWidth = max(0, width - labelX - Self.headerInsets.right)
        let labelHeight = ceil(headerLabel.sizeThatFits(CGSize(width: labelWidth, height: .greatestFiniteMagnitude)).height)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            RCLayout.pixelAligned(rtl ? CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        headerIcon.frame = place(CGRect(x: Self.headerInsets.left, y: (headerH - iconSide) / 2, width: iconSide, height: iconSide))
        headerLabel.frame = place(CGRect(x: labelX, y: (headerH - labelHeight) / 2, width: labelWidth, height: labelHeight))
        separator.frame = CGRect(x: 0, y: headerH, width: width, height: RCLayout.hairline)
        let bodyY = separator.frame.maxY + Self.bodyInsets.top
        let inner = max(0, width - Self.bodyInsets.left - Self.bodyInsets.right)
        let textHeight = ceil(textView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        textView.frame = CGRect(x: Self.bodyInsets.left, y: bodyY, width: inner, height: textHeight)
    }
}
