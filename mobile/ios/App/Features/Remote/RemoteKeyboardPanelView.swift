import RctlProtocol
import UIKit

/// Text and special-key input for Control mode. Replaces the dock and rides
/// above the system keyboard. Text is sent as HID keystrokes through the
/// model; focus stays in the field after sends and key taps.
///
/// Regular: the field with Send and Close, and the special-key strip below.
/// Compact (landscape phones, where the panel overlays the video): one row
/// with a single-line field, Send, the key strip and Close.
@MainActor
final class RemoteKeyboardPanelView: RCSurfaceView, UITextViewDelegate {
    var onSendText: ((String) -> RemoteTextInputResult)?
    var onSendKey: ((RemoteKeyboardKey) -> Void)?
    var onClose: (() -> Void)?
    /// The panel's preferred height changed (text wrapped or a message appeared).
    var onHeightChange: (() -> Void)?

    var isCompact = false {
        didSet {
            guard isCompact != oldValue else { return }
            setNeedsLayout()
        }
    }

    /// The session can deliver non-ASCII text (LAN, through the device
    /// pasteboard). Otherwise the field offers an ASCII keyboard.
    var allowsUnicode = false {
        didSet {
            guard allowsUnicode != oldValue else { return }
            textView.keyboardType = allowsUnicode ? .default : .asciiCapable
            if textView.isFirstResponder { textView.reloadInputViews() }
        }
    }

    /// A send is on its way; the draft stays until it lands.
    private var sendPending = false

    private let inputWell = UIView()
    private let textView = UITextView()
    private let placeholderLabel = RCLabel("Type on the device", style: .body, color: RCColor.textQuaternary)
    private let sendButton = RCIconButton(icon: .arrowUp, variant: .stage, shape: .rounded, diameter: 44, iconSize: 20, accessibilityLabel: "Send text to the device")
    private let closeButton = RCIconButton(icon: .x, variant: .stage, shape: .rounded, diameter: 44, iconSize: 18, accessibilityLabel: "Close keyboard")
    /// Hosts the strip so its edge fades stay put while the keys scroll.
    private let keyStripContainer = UIView()
    private let keyStrip = UIScrollView()
    private let leadingFade = CAGradientLayer()
    private let trailingFade = CAGradientLayer()
    private let keycaps: [RemoteKeycapButton] = RemoteKeyboardKey.allCases.map { RemoteKeycapButton($0) }
    private let messageLabel = RCLabel(style: .caption, color: RCColor.dangerText, lines: 0)

    private static let padding: CGFloat = 10
    private static let keyHeight: CGFloat = 44
    private static let keySpacing: CGFloat = 6
    /// Width of the strip's edge fades.
    static let fadeWidth: CGFloat = 16
    private static let textInsets = UIEdgeInsets(top: 11, left: 8, bottom: 11, right: 8)
    private static let maximumLines = 3
    private var lastInputHeight: CGFloat = 0

    init() {
        super.init(style: .floating, cornerRadius: RCRadius.xl)
    }

    override func setUp() {
        super.setUp()
        inputWell.isUserInteractionEnabled = true
        contentView.addSubview(inputWell)

        textView.delegate = self
        textView.backgroundColor = .clear
        textView.textContainerInset = Self.textInsets
        textView.textContainer.lineFragmentPadding = 4
        textView.isScrollEnabled = false
        textView.keyboardType = .asciiCapable
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.spellCheckingType = .no
        textView.smartDashesType = .no
        textView.smartQuotesType = .no
        textView.smartInsertDeleteType = .no
        textView.returnKeyType = .send
        textView.keyboardAppearance = .dark
        textView.accessibilityLabel = "Text to type on the device"
        inputWell.addSubview(textView)
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        inputWell.addSubview(placeholderLabel)

        sendButton.isEnabled = false
        sendButton.haptic = nil
        sendButton.onTap = { [weak self] in self?.sendDraft() }
        closeButton.haptic = .selection
        closeButton.onTap = { [weak self] in self?.close() }
        contentView.addSubview(sendButton)
        contentView.addSubview(closeButton)

        keyStrip.showsHorizontalScrollIndicator = false
        keyStrip.alwaysBounceHorizontal = true
        keyStrip.clipsToBounds = true
        keyStrip.delegate = self
        for keycap in keycaps {
            keycap.onTap = { [weak self] key in self?.sendKey(key) }
            keyStrip.addSubview(keycap)
        }
        // Fades are opaque-fill gradients over the strip edges, not a layer
        // mask: the panel can sit over live video, and a mask would add an
        // offscreen pass to every frame.
        for fade in [leadingFade, trailingFade] {
            fade.startPoint = CGPoint(x: 0, y: 0.5)
            fade.endPoint = CGPoint(x: 1, y: 0.5)
            fade.opacity = 0
        }
        keyStripContainer.addSubview(keyStrip)
        keyStripContainer.layer.addSublayer(leadingFade)
        keyStripContainer.layer.addSublayer(trailingFade)
        contentView.addSubview(keyStripContainer)

        messageLabel.isHidden = true
        messageLabel.accessibilityTraits = .staticText
        contentView.addSubview(messageLabel)
    }

    override func updateAppearance() {
        super.updateAppearance()
        inputWell.layer.backgroundColor = RCColor.elevated.cgColor(for: self)
        inputWell.layer.borderWidth = 1
        inputWell.layer.borderColor = (messageLabel.isHidden ? RCColor.lineStrong : RCColor.danger).cgColor(for: self)
        textView.textColor = RCColor.text
        textView.tintColor = RCColor.accent
        // The panel always resolves Console tokens; the fades end in its fill.
        let fill = RCColor.surface.resolvedColor(with: UITraitCollection(traitsFrom: [traitCollection, UITraitCollection(userInterfaceStyle: .dark)]))
        withoutImplicitAnimations {
            leadingFade.colors = [fill.cgColor, fill.withAlphaComponent(0).cgColor]
            trailingFade.colors = [fill.withAlphaComponent(0).cgColor, fill.cgColor]
            // Chrome next to the video casts no shadow onto it.
            RCShadow.clear(layer)
        }
    }

    override func updateTypography() {
        super.updateTypography()
        textView.font = RCTypography.font(.body, compatibleWith: traitCollection)
    }

    // MARK: Focus

    /// Puts the caret in the text field (shows the system keyboard).
    func focus() {
        if !textView.isFirstResponder { textView.becomeFirstResponder() }
    }

    func resignFocus() {
        if textView.isFirstResponder { textView.resignFirstResponder() }
    }

    var hasFocus: Bool { textView.isFirstResponder }

    // MARK: Actions

    private var draft: String { textView.text ?? "" }

    private func sendDraft() {
        guard !draft.isEmpty, !sendPending, let onSendText else { return }
        let result = onSendText(draft)
        if result == .pending {
            sendPending = true
            updateSendButton()
        } else {
            apply(result)
        }
        focus()
    }

    /// The final result of a `.pending` send.
    func completePendingSend(_ result: RemoteTextInputResult) {
        guard sendPending, result != .pending else { return }
        sendPending = false
        apply(result)
        updateSendButton()
    }

    private func apply(_ result: RemoteTextInputResult) {
        switch result {
        case .sent:
            RCHaptics.play(.light)
            textView.text = ""
            textDidChange(enforceLimit: false)
            setMessage(nil)
        case let .rejected(message):
            RCHaptics.play(.warning)
            setMessage(message)
        case .pending:
            break
        }
    }

    private func sendKey(_ key: RemoteKeyboardKey) {
        onSendKey?(key)
        focus()
    }

    private func close() {
        resignFocus()
        onClose?()
    }

    // MARK: UITextViewDelegate

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        // The return key sends; pasted newlines are kept.
        guard text == "\n" else { return true }
        sendDraft()
        return false
    }

    func textViewDidChange(_ textView: UITextView) {
        textDidChange(enforceLimit: true)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === keyStrip else { return }
        updateStripFades()
    }

    /// Each fade shows only while keys continue past that edge, easing in over
    /// the first points of scroll so it never pops.
    private func updateStripFades() {
        let offset = keyStrip.contentOffset.x
        let remaining = keyStrip.contentSize.width - keyStrip.bounds.width - offset
        let leading = Float(min(max(offset / Self.fadeWidth, 0), 1))
        let trailing = Float(min(max(remaining / Self.fadeWidth, 0), 1))
        guard leadingFade.opacity != leading || trailingFade.opacity != trailing else { return }
        withoutImplicitAnimations {
            leadingFade.opacity = leading
            trailingFade.opacity = trailing
        }
    }

    private func textDidChange(enforceLimit: Bool) {
        if enforceLimit {
            let limit = HIDKeyboard.maximumTextCharacters
            if draft.count > limit {
                textView.text = String(draft.prefix(limit))
                setMessage("Text is limited to \(limit) characters per send.")
            } else {
                setMessage(nil)
            }
        }
        placeholderLabel.isHidden = !draft.isEmpty
        updateSendButton()
        if abs(inputHeight(for: bounds.width) - lastInputHeight) > 0.5 {
            onHeightChange?()
        }
    }

    private func updateSendButton() {
        let enabled = !draft.isEmpty && !sendPending
        guard sendButton.isEnabled != enabled else { return }
        sendButton.isEnabled = enabled
        sendButton.variant = enabled ? .accent : .stage
    }

    private func setMessage(_ message: String?) {
        guard message != messageLabel.text || (message == nil) != messageLabel.isHidden else { return }
        messageLabel.text = message
        messageLabel.isHidden = message == nil
        withoutImplicitAnimations { updateAppearance() }
        if let message {
            UIAccessibility.post(notification: .announcement, argument: message)
        }
        onHeightChange?()
    }

    // MARK: Layout

    private var maximumLines: Int { isCompact ? 1 : Self.maximumLines }

    /// Width of the text field in the single compact row.
    private func compactInputWidth(for width: CGFloat) -> CGFloat {
        let flexible = max(0, width - Self.padding * 2 - 44 * 2 - 8 * 3)
        return min(max(flexible * 0.42, 150), 300)
    }

    private func inputHeight(for width: CGFloat) -> CGFloat {
        let textWidth = isCompact
            ? max(1, compactInputWidth(for: width))
            : max(1, width - Self.padding * 2 - 44 * 2 - 8 * 2)
        let font = textView.font ?? RCTypography.font(.body, compatibleWith: traitCollection)
        let lineHeight = font.lineHeight
        let minimum = ceil(lineHeight + Self.textInsets.top + Self.textInsets.bottom)
        let maximum = ceil(lineHeight * CGFloat(maximumLines) + Self.textInsets.top + Self.textInsets.bottom)
        let fitted = ceil(textView.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        return min(max(max(44, minimum), fitted), maximum)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let input = inputHeight(for: size.width)
        var height = isCompact
            ? Self.padding + max(input, Self.keyHeight) + Self.padding
            : Self.padding + input + 8 + Self.keyHeight + Self.padding
        if !messageLabel.isHidden {
            height += 6 + messageLabel.sizeThatFits(CGSize(width: size.width - Self.padding * 2 - 4, height: .greatestFiniteMagnitude)).height
        }
        return CGSize(width: size.width, height: ceil(height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let padding = Self.padding
        let inputHeight = inputHeight(for: bounds.width)
        lastInputHeight = inputHeight
        var y: CGFloat
        if isCompact {
            let rowHeight = max(inputHeight, Self.keyHeight)
            let rowMid = padding + rowHeight / 2
            inputWell.frame = CGRect(x: padding, y: rowMid - inputHeight / 2, width: compactInputWidth(for: bounds.width), height: inputHeight)
            sendButton.frame = CGRect(x: inputWell.frame.maxX + 8, y: rowMid - 22, width: 44, height: 44)
            closeButton.frame = CGRect(x: bounds.width - padding - 44, y: rowMid - 22, width: 44, height: 44)
            let stripX = sendButton.frame.maxX + 8
            keyStripContainer.frame = CGRect(x: stripX, y: rowMid - Self.keyHeight / 2, width: max(0, closeButton.frame.minX - 8 - stripX), height: Self.keyHeight)
            y = padding + rowHeight
        } else {
            closeButton.frame = CGRect(x: bounds.width - padding - 44, y: padding + inputHeight - 44, width: 44, height: 44)
            sendButton.frame = CGRect(x: closeButton.frame.minX - 8 - 44, y: closeButton.frame.minY, width: 44, height: 44)
            inputWell.frame = CGRect(x: padding, y: padding, width: max(0, sendButton.frame.minX - 8 - padding), height: inputHeight)
            // Aligned with the field and Close, so the fade and the cut sit on the panel's inner edge.
            keyStripContainer.frame = CGRect(x: padding, y: padding + inputHeight + 8, width: max(0, bounds.width - padding * 2), height: Self.keyHeight)
            y = keyStripContainer.frame.maxY
        }
        inputWell.applyCornerRadius(RCRadius.md)
        textView.frame = inputWell.bounds
        textView.isScrollEnabled = textView.contentSize.height > inputHeight + 1
        let placeholderHeight = RCTypography.lineHeight(.body, compatibleWith: traitCollection)
        placeholderLabel.frame = CGRect(
            x: Self.textInsets.left + textView.textContainer.lineFragmentPadding,
            y: Self.textInsets.top + ((textView.font?.lineHeight ?? placeholderHeight) - placeholderHeight) / 2,
            width: max(0, inputWell.bounds.width - Self.textInsets.left - Self.textInsets.right),
            height: placeholderHeight
        )
        layoutKeyStrip()

        if !messageLabel.isHidden {
            let width = bounds.width - padding * 2 - 4
            let height = messageLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            messageLabel.frame = CGRect(x: padding + 2, y: y + 6, width: width, height: height)
        }
    }

    private func layoutKeyStrip() {
        let size = keyStripContainer.bounds.size
        keyStrip.frame = CGRect(origin: .zero, size: size)
        var x: CGFloat = 0
        for keycap in keycaps {
            let width = keycap.sizeThatFits(CGSize(width: 0, height: Self.keyHeight)).width
            keycap.frame = CGRect(x: x, y: 0, width: width, height: Self.keyHeight)
            x += width + Self.keySpacing
        }
        // Fades appear only while keys continue past an edge, so the last key
        // lands on the edge, fully clear, when scrolled to the end.
        keyStrip.contentSize = CGSize(width: max(0, x - Self.keySpacing), height: Self.keyHeight)
        withoutImplicitAnimations {
            let fade = Self.fadeWidth
            leadingFade.frame = CGRect(x: 0, y: 0, width: fade, height: size.height)
            trailingFade.frame = CGRect(x: max(0, size.width - fade), y: 0, width: fade, height: size.height)
        }
        updateStripFades()
    }
}

/// Keycap for the special-key strip. Does not take first responder, so the
/// text field keeps focus.
@MainActor
private final class RemoteKeycapButton: RCControl {
    let key: RemoteKeyboardKey
    var onTap: ((RemoteKeyboardKey) -> Void)?

    private let label = RCLabel(style: .footnoteStrong, color: RCColor.text)
    private let iconView = RCIconView(pointSize: 18)

    init(_ key: RemoteKeyboardKey) {
        self.key = key
        super.init(frame: .zero)
        switch key.face {
        case let .text(text):
            label.text = text
            iconView.isHidden = true
        case let .glyph(glyph, mirrored):
            iconView.glyph = glyph
            iconView.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
            label.isHidden = true
        }
        accessibilityLabel = key.accessibilityLabel
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = [.button, .keyboardKey]
        addSubview(label)
        addSubview(iconView)
        addTapAction { [weak self] in self?.handleTap() }
    }

    override func updateAppearance() {
        layer.backgroundColor = RCColor.elevated.cgColor(for: self)
        layer.borderColor = RCColor.line.cgColor(for: self)
        layer.borderWidth = 1
        iconView.tintColor = RCColor.text
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if isHighlighted { RCHaptics.prepare(.light) }
            let highlighted = isHighlighted
            RCMotion.animate(duration: highlighted ? RCMotion.pressDuration : RCMotion.releaseDuration) {
                self.transform = highlighted && !RCMotion.reduceMotion ? CGAffineTransform(scaleX: 0.94, y: 0.94) : .identity
                self.layer.backgroundColor = (highlighted ? RCColor.lineStrong : RCColor.elevated).cgColor(for: self)
            }
        }
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let content = label.isHidden ? 18 : label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 44)).width
        return CGSize(width: max(52, ceil(content + 28)), height: 44)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyCornerRadius(RCRadius.sm)
        let transform = iconView.transform
        iconView.transform = .identity
        iconView.frame = bounds
        iconView.transform = transform
        let labelSize = label.sizeThatFits(bounds.size)
        label.frame = CGRect(x: (bounds.width - labelSize.width) / 2, y: (bounds.height - labelSize.height) / 2, width: labelSize.width, height: labelSize.height)
    }

    @objc private func handleTap() {
        RCHaptics.play(.light)
        onTap?(key)
    }
}

private extension RemoteKeyboardKey {
    enum Face {
        case text(String)
        case glyph(RCIconGlyph, mirrored: Bool)
    }

    var face: Face {
        switch self {
        case .escape: .text("esc")
        case .tab: .text("tab")
        case .enter: .glyph(.cornerDownLeft, mirrored: false)
        case .backspace: .glyph(.delete, mirrored: false)
        case .deleteForward: .glyph(.delete, mirrored: true)
        case .left: .glyph(.arrowLeft, mirrored: false)
        case .up: .glyph(.arrowUp, mirrored: false)
        case .down: .glyph(.arrowDown, mirrored: false)
        case .right: .glyph(.arrowRight, mirrored: false)
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .escape: "Escape"
        case .tab: "Tab"
        case .enter: "Return"
        case .backspace: "Backspace"
        case .deleteForward: "Forward delete"
        case .left: "Left arrow"
        case .up: "Up arrow"
        case .down: "Down arrow"
        case .right: "Right arrow"
        }
    }
}
