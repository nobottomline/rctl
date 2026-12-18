import UIKit

/// Single-line search input matching `RCTextField`'s surface, border, focus
/// ring, and icon metrics.
///
/// The clear button appears whenever the field is enabled and contains text,
/// even after focus leaves the input, so users can clear an active filter in
/// one tap. VoiceOver exposes the system `.searchField` trait.
@MainActor
final class RCSearchField: RCView, UITextFieldDelegate, UIGestureRecognizerDelegate {
    let textField = UITextField()

    var placeholder: String? {
        didSet {
            guard placeholder != oldValue else { return }
            updatePlaceholder()
            updateAccessibility()
        }
    }

    var text: String {
        get { textField.text ?? "" }
        set {
            guard newValue != (textField.text ?? "") else { return }
            textField.text = newValue
            updateClearButton(animated: false)
        }
    }

    /// Called on user edits (typing, paste, dictation, clear button); not for programmatic `text` assignments.
    var onChange: ((String) -> Void)?
    /// Called when the user presses the Search return key.
    var onSubmit: ((String) -> Void)?

    var isEnabled: Bool {
        get { textField.isEnabled }
        set {
            guard newValue != textField.isEnabled else { return }
            textField.isEnabled = newValue
            if !newValue, textField.isFirstResponder { textField.resignFirstResponder() }
            alpha = newValue ? 1 : 0.5
            applyState(animated: false)
            updateClearButton(animated: false)
            updateAccessibility()
        }
    }

    /// Forwarded to `textField` so callers can set `searchField.accessibilityLabel = "Search permissions"`.
    override var accessibilityLabel: String? {
        get { customAccessibilityLabel ?? placeholder ?? "Search" }
        set {
            customAccessibilityLabel = newValue
            updateAccessibility()
        }
    }

    override var inputAccessoryView: UIView? {
        get { storedInputAccessoryView }
        set {
            storedInputAccessoryView = newValue
            textField.inputAccessoryView = newValue
        }
    }

    private var customAccessibilityLabel: String?
    private var storedInputAccessoryView: UIView?

    static let boxPadding = RCTextField.boxPadding
    static let ringWidth = RCTextField.ringWidth
    private static let baseIconSide: CGFloat = 18
    private static let maximumIconScale: CGFloat = 1.4
    private static let clearButtonSide: CGFloat = 28

    private let boxLayer = CALayer()
    private let ringLayer = CALayer()
    private let iconView = RCIconView(.search, pointSize: 18)
    private let clearButton = ClearTextButton()
    private(set) var isClearButtonShown = false

    init(placeholder: String? = "Search") {
        self.placeholder = placeholder
        super.init(frame: .zero)
        updatePlaceholder()
        updateAccessibility()
    }

    override func setUp() {
        layer.addSublayer(ringLayer)
        layer.addSublayer(boxLayer)
        ringLayer.opacity = 0
        boxLayer.borderWidth = 1
        ringLayer.borderWidth = Self.ringWidth

        addSubview(iconView)

        textField.delegate = self
        textField.borderStyle = .none
        textField.clearButtonMode = .never
        textField.returnKeyType = .search
        textField.autocorrectionType = .no
        textField.autocapitalizationType = .none
        textField.adjustsFontForContentSizeCategory = false
        textField.addTarget(self, action: #selector(editingChanged), for: .editingChanged)
        textField.addTarget(self, action: #selector(focusChanged), for: [.editingDidBegin, .editingDidEnd])
        addSubview(textField)

        clearButton.accessibilityLabel = "Clear search"
        clearButton.alpha = 0
        clearButton.isUserInteractionEnabled = false
        clearButton.accessibilityElementsHidden = true
        clearButton.addTapAction { [weak self] in self?.clearText() }
        addSubview(clearButton)

        let tap = UITapGestureRecognizer(target: self, action: #selector(focus))
        tap.delegate = self
        addGestureRecognizer(tap)
    }

    // MARK: Focus

    override var isFirstResponder: Bool { textField.isFirstResponder }

    override func becomeFirstResponder() -> Bool {
        guard isEnabled else { return false }
        return textField.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        textField.resignFirstResponder()
    }

    @objc private func focus() {
        guard isEnabled else { return }
        _ = textField.becomeFirstResponder()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let view = touch.view, view.isDescendant(of: textField) || view.isDescendant(of: clearButton) { return false }
        return bounds.contains(touch.location(in: self))
    }

    @objc private func editingChanged() {
        updateClearButton(animated: true)
        onChange?(text)
    }

    @objc private func focusChanged() {
        applyState(animated: true)
    }

    @objc private func clearText() {
        guard isEnabled else { return }
        textField.text = ""
        // Route through `.editingChanged` so `onChange` and external targets stay consistent.
        textField.sendActions(for: .editingChanged)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onSubmit?(text)
        textField.resignFirstResponder()
        return false
    }

    // MARK: Appearance

    private var iconSide: CGFloat {
        (Self.baseIconSide * min(Self.maximumIconScale, RCTypography.scale(for: .body, compatibleWith: traitCollection))).rounded()
    }

    override func updateTypography() {
        iconView.pointSize = iconSide
        let font = RCTypography.font(.body, compatibleWith: traitCollection)
        textField.defaultTextAttributes = [
            .font: font,
            .foregroundColor: RCColor.text,
            .kern: RCTextStyle.body.spec.tracking * (font.pointSize / RCTextStyle.body.spec.size),
        ]
        textField.font = font
        textField.textColor = RCColor.text
        updatePlaceholder()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override func updateAppearance() {
        textField.textColor = RCColor.text
        textField.tintColor = RCColor.accent
        applyState(animated: false)
    }

    private func updatePlaceholder() {
        guard let placeholder else { textField.attributedPlaceholder = nil; return }
        textField.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: RCColor.textQuaternary,
            .font: RCTypography.font(.body, compatibleWith: traitCollection),
        ])
    }

    private func applyState(animated requested: Bool) {
        let animated = requested && window != nil
        let focused = textField.isFirstResponder && isEnabled
        let border: UIColor = focused ? RCColor.accent : RCColor.lineStrong
        let iconTint: UIColor = focused ? RCColor.accent : RCColor.textTertiary

        withoutImplicitAnimations {
            boxLayer.backgroundColor = RCColor.elevated.cgColor(for: self)
        }
        RCTextField.transition(boxLayer, "borderColor", to: border.cgColor(for: self), animated: animated)
        RCTextField.transition(ringLayer, "borderColor", to: RCColor.focusRing.cgColor(for: self), animated: false)
        RCTextField.transition(
            ringLayer,
            "opacity",
            to: NSNumber(value: focused ? 1 : 0),
            animated: animated,
            duration: focused ? RCMotion.quickDuration : RCMotion.releaseDuration
        )
        let ringTransform = focused || RCMotion.reduceMotion ? CATransform3DIdentity : collapsedRingTransform()
        RCTextField.transition(ringLayer, "transform", to: NSValue(caTransform3D: ringTransform), animated: animated)

        let fromTint = iconView.layer.presentation()?.value(forKey: "strokeColor")
        iconView.tintColor = iconTint
        if animated, let fromTint {
            let fade = CABasicAnimation(keyPath: "strokeColor")
            fade.fromValue = fromTint
            fade.duration = RCMotion.quickDuration
            fade.timingFunction = RCMotion.easeOut
            iconView.layer.add(fade, forKey: "rc.tint")
        }
    }

    private func collapsedRingTransform() -> CATransform3D {
        guard bounds.width > 0, bounds.height > 0 else { return CATransform3DIdentity }
        let inset = Self.ringWidth * 2
        return CATransform3DMakeScale(bounds.width / (bounds.width + inset), bounds.height / (bounds.height + inset), 1)
    }

    private func updateClearButton(animated: Bool) {
        let visible = isEnabled && !text.isEmpty
        guard visible != isClearButtonShown else { return }
        isClearButtonShown = visible
        clearButton.isUserInteractionEnabled = visible
        clearButton.accessibilityElementsHidden = !visible
        let changes: @MainActor () -> Void = {
            self.clearButton.alpha = visible ? 1 : 0
            if !RCMotion.reduceMotion {
                self.clearButton.transform = visible ? .identity : CGAffineTransform(scaleX: 0.6, y: 0.6)
            }
        }
        if animated, window != nil {
            RCMotion.animate(RCMotion.snappy, animations: changes)
        } else {
            changes()
        }
    }

    private func updateAccessibility() {
        isAccessibilityElement = false
        textField.accessibilityLabel = customAccessibilityLabel ?? placeholder ?? "Search"
        var traits: UIAccessibilityTraits = [.searchField]
        if !isEnabled { traits.insert(.notEnabled) }
        textField.accessibilityTraits = traits
    }

    override var accessibilityElements: [Any]? {
        get { isClearButtonShown ? [textField, clearButton] : [textField] }
        set {}
    }

    // MARK: Layout

    /// Height matching `RCTextField`'s input row metrics (at least 44 pt), scaling with Dynamic Type.
    static func boxHeight(compatibleWith traits: UITraitCollection) -> CGFloat {
        let value = RCTypography.lineHeight(.body, compatibleWith: traits) + 4
        return max(RCLayout.minimumHitTarget, ceil(boxPadding.top + value + boxPadding.bottom))
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.boxHeight(compatibleWith: traitCollection))
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: Self.boxHeight(compatibleWith: traitCollection))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = CGRect(x: 0, y: 0, width: bounds.width, height: Self.boxHeight(compatibleWith: traitCollection))
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }

        withoutImplicitAnimations {
            boxLayer.frame = box
            boxLayer.cornerRadius = RCRadius.md
            boxLayer.cornerCurve = .continuous
            let ringBounds = box.insetBy(dx: -Self.ringWidth, dy: -Self.ringWidth)
            ringLayer.bounds = CGRect(origin: .zero, size: ringBounds.size)
            ringLayer.position = CGPoint(x: box.midX, y: box.midY)
            ringLayer.cornerRadius = RCRadius.md + Self.ringWidth
            ringLayer.cornerCurve = .continuous
            if ringLayer.opacity == 0, !RCMotion.reduceMotion, ringLayer.animation(forKey: "transform") == nil {
                ringLayer.transform = collapsedRingTransform()
            }
        }

        let padding = Self.boxPadding
        let x = padding.left
        iconView.frame = place(CGRect(x: x, y: ((box.height - iconSide) / 2).rounded(), width: iconSide, height: iconSide))
        let textX = x + iconSide + RCSpace.md
        let clearX = box.width - 8 - Self.clearButtonSide
        clearButton.bounds = CGRect(x: 0, y: 0, width: Self.clearButtonSide, height: Self.clearButtonSide)
        let clearFrame = place(CGRect(x: clearX, y: (box.height - Self.clearButtonSide) / 2, width: Self.clearButtonSide, height: Self.clearButtonSide))
        clearButton.center = CGPoint(x: clearFrame.midX, y: clearFrame.midY)
        let valueHeight = box.height - padding.top - padding.bottom
        textField.frame = place(CGRect(x: textX, y: padding.top, width: max(0, clearX - 2 - textX), height: valueHeight))
    }

#if DEBUG
    var clearButtonForTesting: ClearTextButton { clearButton }
#endif
}
