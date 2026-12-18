import UIKit

/// What the terminal screen tells the person about the connection.
enum TerminalStatus: Equatable {
    case connecting
    case live
    /// Ended: by the person, by the shell, or because the app went to the background.
    case closed(String)
    case failed(String)
    case unavailable(String)

    var title: String {
        switch self {
        case .connecting: "Connecting"
        case .live: "Connected"
        case .closed: "Disconnected"
        case .failed: "Could not connect"
        case .unavailable: "Terminal unavailable"
        }
    }

    var message: String? {
        switch self {
        case .connecting, .live: nil
        case let .closed(message), let .failed(message), let .unavailable(message): message
        }
    }

    var actionTitle: String? {
        switch self {
        case .closed: "Reconnect"
        case .failed: "Try again"
        case .connecting, .live, .unavailable: nil
        }
    }
}

/// A floating card over the bottom of the terminal while it is not live. It
/// overlays the output instead of pushing it, so nothing moves when it
/// appears or goes away.
final class TerminalStatusView: RCSurfaceView {
    var onAction: (() -> Void)?

    private let spinner = RCSpinner(diameter: 16, lineWidth: 2)
    private let icon = RCIconView(.circleAlert, pointSize: 18)
    private let titleLabel = RCLabel(style: .subheadlineStrong, color: RCColor.text)
    private let messageLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 0)
    private let button = RCButton(title: "Reconnect", variant: .primary, size: .small)
    private(set) var status: TerminalStatus = .connecting

    init() {
        super.init(style: .floating, cornerRadius: RCRadius.lg)
        contentInsets = UIEdgeInsets(top: 12, left: 14, bottom: 12, right: 12)
        icon.tintColor = RCColor.textSecondary
        contentView.addSubview(spinner)
        contentView.addSubview(icon)
        contentView.addSubview(titleLabel)
        contentView.addSubview(messageLabel)
        contentView.addSubview(button)
        button.onTap = { [weak self] in self?.onAction?() }
        isAccessibilityElement = false
        apply(.connecting)
    }

    func apply(_ next: TerminalStatus) {
        status = next
        titleLabel.text = next.title
        messageLabel.text = next.message
        messageLabel.isHidden = next.message == nil
        button.title = next.actionTitle
        button.isHidden = next.actionTitle == nil
        let connecting = next == .connecting
        spinner.isHidden = !connecting
        if connecting { spinner.startAnimating() } else { spinner.stopAnimating() }
        icon.isHidden = connecting
        icon.glyph = if case .failed = next { .circleAlert } else if case .unavailable = next { .wifiOff } else { .unplug }
        // VoiceOver reads only what is shown.
        accessibilityElements = [titleLabel, messageLabel, button].filter { !$0.isHidden }
        setNeedsLayout()
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let layout = arrange(width: size.width)
        return CGSize(width: size.width, height: layout.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        _ = arrange(width: bounds.width, apply: true)
    }

    /// Lays out the card for `width`. The button sits beside the text when
    /// it fits and below it at large text sizes.
    private func arrange(width: CGFloat, apply: Bool = false) -> (height: CGFloat, Void) {
        let insets = contentInsets
        let inner = max(0, width - insets.left - insets.right)
        let glyph: CGFloat = 18
        let gap: CGFloat = 10
        let buttonSize = button.isHidden ? .zero : button.sizeThatFits(CGSize(width: inner, height: 44))
        let besideWidth = inner - glyph - gap - (button.isHidden ? 0 : buttonSize.width + gap)
        let stacked = !button.isHidden && (besideWidth < 160 || traitCollection.preferredContentSizeCategory.isAccessibilityCategory)
        let textWidth = max(0, stacked ? inner - glyph - gap : besideWidth)
        let titleHeight = titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let messageHeight = messageLabel.isHidden ? 0 : messageLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let textHeight = titleHeight + (messageLabel.isHidden ? 0 : 2 + messageHeight)
        var height = max(textHeight, button.isHidden || stacked ? glyph : buttonSize.height)
        if stacked { height = textHeight + 10 + buttonSize.height }
        if apply {
            let textX = glyph + gap
            let firstLineCenter = titleHeight / 2
            let glyphFrame = CGRect(x: 0, y: (firstLineCenter - glyph / 2).rounded(), width: glyph, height: glyph)
            spinner.frame = glyphFrame
            icon.frame = glyphFrame
            titleLabel.frame = CGRect(x: textX, y: 0, width: textWidth, height: titleHeight)
            messageLabel.frame = CGRect(x: textX, y: titleHeight + 2, width: textWidth, height: messageHeight)
            if stacked {
                button.frame = CGRect(x: textX, y: textHeight + 10, width: buttonSize.width, height: buttonSize.height)
            } else {
                button.frame = CGRect(x: inner - buttonSize.width, y: ((height - buttonSize.height) / 2).rounded(),
                                      width: buttonSize.width, height: buttonSize.height)
            }
        }
        return (ceil(height + insets.top + insets.bottom), ())
    }
}
