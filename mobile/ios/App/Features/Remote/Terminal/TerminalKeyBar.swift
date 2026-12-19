import RctlTerminal
import UIKit

/// The keys a touch keyboard lacks, above the keyboard: Escape, Tab, sticky
/// Control and Alt, arrows, a few symbols, navigation keys and the common
/// control codes, matching the browser terminal's key row.
///
/// One row that scrolls sideways; the most used keys come first. A key acts
/// on a tap, so a finger sliding the row sends nothing. Arrows and the
/// navigation keys repeat while held. Control and Alt apply to the next key
/// from either keyboard, then release.
final class TerminalKeyBar: UIInputView {
    enum Action: Equatable {
        case key(TerminalKey)
        /// A fixed control code such as ^C, whatever the latches say.
        case controlCode(Character)
        case control
        case alt
        case hideKeyboard
    }

    struct Key: Equatable {
        let action: Action
        let title: String?
        let icon: RCIconGlyph?
        let accessibilityLabel: String
        let repeats: Bool

        init(_ action: Action, title: String? = nil, icon: RCIconGlyph? = nil, label: String, repeats: Bool = false) {
            self.action = action
            self.title = title
            self.icon = icon
            accessibilityLabel = label
            self.repeats = repeats
        }
    }

    static let keys: [Key] = [
        Key(.key(.escape), title: "esc", label: "Escape"),
        Key(.key(.tab), title: "tab", label: "Tab"),
        Key(.control, title: "ctrl", label: "Control"),
        Key(.alt, title: "alt", label: "Alt"),
        Key(.key(.left), icon: .arrowLeft, label: "Left arrow", repeats: true),
        Key(.key(.up), icon: .arrowUp, label: "Up arrow", repeats: true),
        Key(.key(.down), icon: .arrowDown, label: "Down arrow", repeats: true),
        Key(.key(.right), icon: .arrowRight, label: "Right arrow", repeats: true),
        Key(.key(.character("|")), title: "|", label: "Vertical bar"),
        Key(.key(.character("~")), title: "~", label: "Tilde"),
        Key(.key(.character("/")), title: "/", label: "Slash"),
        Key(.key(.character("-")), title: "-", label: "Hyphen"),
        Key(.key(.home), title: "home", label: "Home"),
        Key(.key(.end), title: "end", label: "End"),
        Key(.key(.pageUp), title: "pgup", label: "Page up", repeats: true),
        Key(.key(.pageDown), title: "pgdn", label: "Page down", repeats: true),
        Key(.controlCode("c"), title: "^C", label: "Control C"),
        Key(.controlCode("d"), title: "^D", label: "Control D"),
        Key(.controlCode("z"), title: "^Z", label: "Control Z"),
        Key(.controlCode("l"), title: "^L", label: "Control L"),
    ]

    var onAction: ((Action) -> Void)?

    var isControlLatched = false {
        didSet { buttons.first { $0.key.action == .control }?.isLatched = isControlLatched }
    }
    var isAltLatched = false {
        didSet { buttons.first { $0.key.action == .alt }?.isLatched = isAltLatched }
    }

    private let scrollView = UIScrollView()
    private(set) var buttons: [TerminalKeyButton] = []
    private let hideButton: TerminalKeyButton
    private let divider = UIView()

    init() {
        hideButton = TerminalKeyButton(key: Key(.hideKeyboard, icon: .keyboardOff, label: "Hide keyboard"))
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        overrideUserInterfaceStyle = .dark
        allowsSelfSizing = true
        autoresizingMask = .flexibleWidth
        accessibilityLabel = "Terminal keys"
        accessibilityContainerType = .semanticGroup

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.delaysContentTouches = false
        scrollView.canCancelContentTouches = true
        scrollView.scrollsToTop = false
        addSubview(scrollView)

        for key in Self.keys {
            let button = TerminalKeyButton(key: key)
            button.onAction = { [weak self] action in self?.onAction?(action) }
            buttons.append(button)
            scrollView.addSubview(button)
        }
        hideButton.onAction = { [weak self] action in self?.onAction?(action) }
        divider.backgroundColor = RCColor.line
        addSubview(divider)
        addSubview(hideButton)

        NotificationCenter.default.addObserver(self, selector: #selector(contentSizeChanged),
                                               name: UIContentSizeCategory.didChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    static func keyHeight(for traits: UITraitCollection) -> CGFloat {
        traits.preferredContentSizeCategory.isAccessibilityCategory ? 44 : 36
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.keyHeight(for: traitCollection) + 12)
    }

    @objc private func contentSizeChanged() {
        buttons.forEach { $0.updateFont() }
        hideButton.updateFont()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = Self.keyHeight(for: traitCollection)
        let spacing: CGFloat = 6
        let safe = safeAreaInsets
        let top = ((bounds.height - height) / 2).rounded()
        let hideWidth: CGFloat = 52
        hideButton.frame = CGRect(x: bounds.width - safe.right - hideWidth - 6, y: top, width: hideWidth, height: height)
        divider.frame = CGRect(x: hideButton.frame.minX - 6, y: top + 6, width: RCLayout.hairline, height: height - 12)
        scrollView.frame = CGRect(x: safe.left, y: 0, width: max(0, divider.frame.minX - safe.left), height: bounds.height)
        var x: CGFloat = 8
        for button in buttons {
            let width = max(button.preferredWidth(height: height), 44)
            button.frame = CGRect(x: x, y: top, width: width, height: height)
            x += width + spacing
        }
        scrollView.contentSize = CGSize(width: x + 2, height: bounds.height)
    }
}

/// One key of the bar. Acts on touch-up inside; repeating keys also act
/// while held, after a short delay.
final class TerminalKeyButton: UIControl {
    let key: TerminalKeyBar.Key
    var onAction: ((TerminalKeyBar.Action) -> Void)?
    var isLatched = false {
        didSet {
            guard isLatched != oldValue else { return }
            accessibilityValue = isLatched ? "On" : nil
            updateColors()
        }
    }

    private let label = UILabel()
    private let icon: RCIconView?
    private let repeatTimer = RepeatTimerHolder()
    private var didRepeat = false

    init(key: TerminalKeyBar.Key) {
        self.key = key
        icon = key.icon.map { RCIconView($0, pointSize: 17) }
        super.init(frame: .zero)
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        isAccessibilityElement = true
        accessibilityLabel = key.accessibilityLabel
        accessibilityTraits = .keyboardKey
        label.text = key.title
        label.textAlignment = .center
        label.isUserInteractionEnabled = false
        addSubview(label)
        if let icon {
            icon.isUserInteractionEnabled = false
            addSubview(icon)
        }
        updateFont()
        updateColors()
        addTarget(self, action: #selector(touchDown), for: .touchDown)
        addTarget(self, action: #selector(touchUpInside), for: .touchUpInside)
        addTarget(self, action: #selector(touchEnded), for: [.touchUpOutside, .touchCancel, .touchDragExit])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        repeatTimer.invalidate()
    }

    func updateFont() {
        let base = UIFont.monospacedSystemFont(ofSize: 14, weight: .medium)
        label.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: base, maximumPointSize: 22, compatibleWith: traitCollection)
        setNeedsLayout()
    }

    func preferredWidth(height: CGFloat) -> CGFloat {
        if icon != nil { return height + 8 }
        let text = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: height)).width
        return ceil(text) + 20
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { updateColors() } }
    }

    private func updateColors() {
        let fill: UIColor
        let ink: UIColor
        if isLatched {
            fill = RCColor.accent
            ink = RCColor.onAccent
        } else {
            fill = isHighlighted ? RCColor.lineStrong : RCColor.elevated
            ink = RCColor.text
        }
        backgroundColor = fill
        label.textColor = ink
        icon?.tintColor = ink
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory { updateFont() }
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) { updateColors() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds
        if let icon {
            let side: CGFloat = 20
            icon.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        }
    }

    override func accessibilityActivate() -> Bool {
        fire()
        return true
    }

    @objc private func touchDown() {
        didRepeat = false
        guard key.repeats else { return }
        repeatTimer.set(Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.startRepeating() }
        })
    }

    private func startRepeating() {
        guard isTracking, window != nil else {
            stopRepeating()
            return
        }
        didRepeat = true
        fire()
        repeatTimer.set(Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isTracking, self.window != nil else {
                    self?.stopRepeating()
                    return
                }
                self.fire()
            }
        })
    }

    @objc private func touchUpInside() {
        stopRepeating()
        if !didRepeat { fire() }
    }

    @objc private func touchEnded() {
        stopRepeating()
    }

    private func stopRepeating() {
        repeatTimer.invalidate()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopRepeating() }
    }

    override func removeFromSuperview() {
        stopRepeating()
        super.removeFromSuperview()
    }

    private func fire() {
        RCHaptics.play(.selection)
        onAction?(key.action)
    }
}

/// Ensures key-repeat timers are always invalidated on `deinit`.
private final class RepeatTimerHolder: @unchecked Sendable {
    // Accessed only on the main thread (UIControl events + deinit).
    private var timer: Timer?

    func set(_ next: Timer) {
        timer?.invalidate()
        timer = next
    }

    func invalidate() {
        timer?.invalidate()
        timer = nil
    }

    deinit {
        timer?.invalidate()
    }
}
