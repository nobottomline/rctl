import UIKit

/// Chrome that floats over the video while input tools run: the activity
/// pill at the top (trackpad, recording, playback), the compatibility notice
/// under it, and the link notice in the bottom trailing corner. Touches pass
/// through everywhere except the pills' buttons, so nothing here gets in the
/// way of remote input. The link notice takes no touches at all.
@MainActor
final class RemoteStageInputLayer: RCView {
    var onExitTrackpad: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onStop: (() -> Void)?
    var onDismissCompatibility: (() -> Void)?

    private let activityPill = RemoteStageActivityPill()
    private let compatibilityNotice = RemoteStageNotice(dismissible: true)
    private let linkNotice = RemoteStageNotice(dismissible: false)

    private(set) var activity: RemoteStageActivity = .none
    private var compatibilityMessage: String?
    private var linkReason: String?
    private static let inset: CGFloat = 12

    override func setUp() {
        [activityPill, compatibilityNotice, linkNotice].forEach {
            $0.alpha = 0
            $0.isHidden = true
            addSubview($0)
        }
        linkNotice.isUserInteractionEnabled = false
        activityPill.onExit = { [weak self] in self?.onExitTrackpad?() }
        activityPill.onTogglePause = { [weak self] in self?.onTogglePause?() }
        activityPill.onStop = { [weak self] in self?.onStop?() }
        compatibilityNotice.onDismiss = { [weak self] in self?.onDismissCompatibility?() }
    }

    func apply(activity next: RemoteStageActivity, animated: Bool) {
        guard next != activity else { return }
        let wasShown = activity != .none
        let isShown = next != .none
        activity = next
        var needsLayout = wasShown != isShown
        if isShown {
            if activityPill.configure(next) {
                needsLayout = true
            }
            if !wasShown { UIAccessibility.post(notification: .layoutChanged, argument: activityPill) }
        }
        setVisible(activityPill, isShown, animated: animated)
        if needsLayout {
            setNeedsLayout()
        }
    }

    func apply(compatibility message: String?, animated: Bool) {
        guard message != compatibilityMessage else { return }
        compatibilityMessage = message
        if let message { compatibilityNotice.configure(message, icon: .triangleAlert) }
        setVisible(compatibilityNotice, message != nil, animated: animated)
        setNeedsLayout()
    }

    func apply(linkReason reason: String?, animated: Bool) {
        guard reason != linkReason else { return }
        let announce = reason != nil && linkReason == nil
        linkReason = reason
        if let reason {
            linkNotice.configure(reason, icon: .triangleAlert)
            if announce { UIAccessibility.post(notification: .announcement, argument: reason) }
        }
        setVisible(linkNotice, reason != nil, animated: animated)
        setNeedsLayout()
    }

    /// Elements VoiceOver should reach, in reading order.
    var accessibleElements: [UIView] {
        [activityPill, compatibilityNotice, linkNotice].filter { !$0.isHidden }
    }

    private func setVisible(_ view: UIView, _ visible: Bool, animated: Bool) {
        let target: CGFloat = visible ? 1 : 0
        guard view.isHidden == visible || view.alpha != target else { return }
        if visible { view.isHidden = false }
        guard animated, window != nil else {
            view.alpha = target
            view.isHidden = !visible
            return
        }
        RCMotion.animate(duration: visible ? 0.2 : 0.16, animations: { view.alpha = target }, completion: { [weak view] _ in
            guard let view, view.alpha == 0 else { return }
            view.isHidden = true
        })
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = Self.inset
        let available = max(0, bounds.width - inset * 2)
        var y = inset
        if !activityPill.isHidden {
            let size = activityPill.sizeThatFits(CGSize(width: min(available, 460), height: .greatestFiniteMagnitude))
            activityPill.frame = CGRect(x: (bounds.width - size.width) / 2, y: y, width: size.width, height: size.height)
            y += size.height + 8
        }
        if !compatibilityNotice.isHidden {
            let size = compatibilityNotice.sizeThatFits(CGSize(width: min(available, 520), height: .greatestFiniteMagnitude))
            compatibilityNotice.frame = CGRect(x: (bounds.width - size.width) / 2, y: y, width: size.width, height: size.height)
        }
        if !linkNotice.isHidden {
            let size = linkNotice.sizeThatFits(CGSize(width: min(available, 420), height: .greatestFiniteMagnitude))
            linkNotice.frame = CGRect(x: bounds.width - inset - size.width, y: bounds.height - inset - size.height,
                                      width: size.width, height: size.height)
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Only controls take touches; the rest of the layer is transparent to input.
        var view = super.hitTest(point, with: event)
        while let current = view, current !== self {
            if current is UIControl { return current }
            view = current.superview
        }
        return nil
    }
}

// MARK: - Activity pill

@MainActor
private final class RemoteStageActivityPill: RCSurfaceView {
    var onExit: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onStop: (() -> Void)?

    private let iconView = RCIconView(pointSize: 16, strokeWidth: 2)
    private let titleLabel = RCLabel(style: .subheadlineStrong)
    private let detailLabel = RCLabel(style: .mono, color: RCColor.textSecondary)
    private let pauseButton = RCIconButton(icon: .pause, variant: .stage, diameter: 36, iconSize: 15, accessibilityLabel: "Pause")
    private let stopButton = RCIconButton(icon: .square, variant: .stage, diameter: 36, iconSize: 14, accessibilityLabel: "Stop")
    private let exitButton = RCIconButton(icon: .x, variant: .stage, diameter: 36, iconSize: 15, accessibilityLabel: "Exit trackpad")
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private var progress: CGFloat?
    private var lastTitle: String?
    private var lastDetail: String?
    private var lastIcon: RCIconGlyph?
    private var lastPauseIcon: RCIconGlyph?
    private var lastDetailStyle: RCTextStyle?
    private var lastButtonMask: UInt8 = 0
    private var lastLaidOutBounds: CGRect = .zero

    init() {
        super.init(style: .floating, cornerRadius: 26)
    }

    override func setUp() {
        super.setUp()
        isAccessibilityElement = false
        detailLabel.usesMonospacedDigits = true
        progressTrack.isUserInteractionEnabled = false
        progressFill.isUserInteractionEnabled = false
        progressTrack.addSubview(progressFill)
        [iconView, titleLabel, detailLabel, progressTrack, pauseButton, stopButton, exitButton].forEach(contentView.addSubview)
        pauseButton.onTap = { [weak self] in self?.onTogglePause?() }
        stopButton.onTap = { [weak self] in self?.onStop?() }
        exitButton.onTap = { [weak self] in self?.onExit?() }
        titleLabel.isAccessibilityElement = true
        titleLabel.accessibilityTraits = [.staticText, .updatesFrequently]
    }

    override func updateAppearance() {
        super.updateAppearance()
        progressTrack.backgroundColor = RCColor.line
        progressFill.backgroundColor = RCColor.accent
    }

    @discardableResult
    func configure(_ activity: RemoteStageActivity) -> Bool {
        let icon: RCIconGlyph
        let iconColor: UIColor
        let title: String
        let detail: String
        let detailStyle: RCTextStyle
        let spoken: String
        let showPause: Bool
        let showStop: Bool
        let showExit: Bool
        let pauseGlyph: RCIconGlyph?
        let pauseA11y: String?
        let stopA11y: String?
        let nextProgress: CGFloat?

        switch activity {
        case .none:
            return false
        case let .trackpad(status):
            icon = .mousePointer
            iconColor = RCColor.accent
            title = "Trackpad"
            detail = switch status.mode {
            case .connecting: "Connecting to the device"
            case .active: "Tap to click"
            case .idle, .error: "Off"
            }
            detailStyle = .footnote
            spoken = "Trackpad, \(status.mode == .active ? "on" : detail.lowercased())"
            showPause = false; showStop = false; showExit = true
            pauseGlyph = nil; pauseA11y = nil; stopA11y = nil
            nextProgress = nil
        case let .recording(elapsed, paused, events):
            icon = paused ? .circlePause : .circleDot
            iconColor = paused ? RCColor.textSecondary : RCColor.danger
            title = paused ? "Paused" : "Recording"
            detail = Self.clock(elapsed)
            detailStyle = .mono
            spoken = "\(paused ? "Recording paused" : "Recording"), \(Self.spokenClock(elapsed)), \(events) inputs"
            showPause = true; showStop = true; showExit = false
            pauseGlyph = paused ? .circleDot : .pause
            pauseA11y = paused ? "Resume recording" : "Pause recording"
            stopA11y = "Stop recording"
            nextProgress = nil
        case let .playing(name, elapsed, duration, paused, loops):
            icon = loops ? .repeat : .play
            iconColor = RCColor.accent
            title = name
            detail = "\(Self.clock(elapsed)) / \(Self.clock(duration))"
            detailStyle = .mono
            spoken = "Playing \(name), \(Self.spokenClock(elapsed)) of \(Self.spokenClock(duration))\(paused ? ", paused" : "")"
            showPause = true; showStop = true; showExit = false
            pauseGlyph = paused ? .play : .pause
            pauseA11y = paused ? "Resume playback" : "Pause playback"
            stopA11y = "Stop playback"
            nextProgress = duration > 0 ? CGFloat(min(max(elapsed / duration, 0), 1)) : 0
        }

        var layoutChanged = lastLaidOutBounds.isEmpty
        if lastIcon != icon {
            lastIcon = icon
            iconView.glyph = icon
        }
        iconView.tintColor = iconColor
        if lastTitle != title {
            lastTitle = title
            titleLabel.text = title
            layoutChanged = true
        }
        if lastDetailStyle != detailStyle {
            lastDetailStyle = detailStyle
            detailLabel.style = detailStyle
            layoutChanged = true
        }
        if lastDetail != detail {
            lastDetail = detail
            detailLabel.text = detail
            layoutChanged = true
        }
        titleLabel.accessibilityLabel = spoken

        let buttonMask: UInt8 = (showPause ? 1 : 0) | (showStop ? 2 : 0) | (showExit ? 4 : 0)
        if buttonMask != lastButtonMask {
            lastButtonMask = buttonMask
            show(pause: showPause, stop: showStop, exit: showExit)
            layoutChanged = true
        }
        if let pauseGlyph, lastPauseIcon != pauseGlyph {
            lastPauseIcon = pauseGlyph
            pauseButton.icon = pauseGlyph
        }
        if let pauseA11y { pauseButton.accessibilityLabel = pauseA11y }
        if let stopA11y { stopButton.accessibilityLabel = stopA11y }

        let progressVisibilityChanged = (progress == nil) != (nextProgress == nil)
        progress = nextProgress
        if progressVisibilityChanged {
            progressTrack.isHidden = nextProgress == nil
            layoutChanged = true
        }

        if layoutChanged {
            setNeedsLayout()
        } else if let progress, !progressTrack.isHidden {
            let trackWidth = progressTrack.bounds.width
            progressFill.frame = CGRect(x: 0, y: 0, width: trackWidth * progress, height: 2)
        }
        return layoutChanged
    }

    private func show(pause: Bool, stop: Bool, exit: Bool) {
        pauseButton.isHidden = !pause
        stopButton.isHidden = !stop
        exitButton.isHidden = !exit
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let minutes = total / 60
        let secs = total % 60
        return secs < 10 ? "\(minutes):0\(secs)" : "\(minutes):\(secs)"
    }

    static func spokenClock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return total < 60 ? "\(total) seconds" : "\(total / 60) minutes \(total % 60) seconds"
    }

    private var buttons: [RCIconButton] { [pauseButton, stopButton, exitButton].filter { !$0.isHidden } }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let height = max(52, ceil(RCTypography.lineHeight(.subheadlineStrong, compatibleWith: traitCollection) +
            RCTypography.lineHeight(.mono, compatibleWith: traitCollection) + 18))
        let buttonsWidth = CGFloat(buttons.count) * 36 + CGFloat(max(buttons.count - 1, 0)) * 6
        let text = max(titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 40)).width,
                       detailLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 40)).width)
        let width = 16 + 16 + 10 + ceil(text) + 12 + buttonsWidth + 8
        return CGSize(width: min(size.width, max(width, 180)), height: height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        lastLaidOutBounds = bounds
        cornerRadius = bounds.height / 2
        let height = bounds.height
        var trailing = bounds.width - 8
        for button in buttons.reversed() {
            trailing -= 36
            button.frame = CGRect(x: trailing, y: (height - 36) / 2, width: 36, height: 36)
            trailing -= 6
        }
        iconView.frame = CGRect(x: 16, y: (height - 16) / 2, width: 16, height: 16)
        let textX: CGFloat = 16 + 16 + 10
        let textWidth = max(0, trailing - textX - 6)
        let titleHeight = RCTypography.lineHeight(.subheadlineStrong, compatibleWith: traitCollection)
        let detailHeight = RCTypography.lineHeight(detailLabel.style, compatibleWith: traitCollection)
        let top = (height - titleHeight - detailHeight) / 2
        titleLabel.frame = CGRect(x: textX, y: top, width: textWidth, height: titleHeight)
        detailLabel.frame = CGRect(x: textX, y: top + titleHeight, width: textWidth, height: detailHeight)
        if let progress {
            let trackWidth = max(0, bounds.width - height)
            progressTrack.frame = CGRect(x: height / 2, y: height - 3, width: trackWidth, height: 2)
            progressTrack.layer.cornerRadius = 1
            progressFill.frame = CGRect(x: 0, y: 0, width: trackWidth * progress, height: 2)
        }
    }
}

// MARK: - Notice

/// One line of amber text on stage material: the link notice and the
/// dismissible compatibility notice.
@MainActor
private final class RemoteStageNotice: RCSurfaceView {
    var onDismiss: (() -> Void)?

    private let iconView = RCIconView(pointSize: 14, strokeWidth: 2.2)
    private let label = RCLabel(style: .footnoteStrong, color: RCColor.accentText, lines: 0)
    private let dismissButton: RCIconButton?

    init(dismissible: Bool) {
        dismissButton = dismissible ? RCIconButton(icon: .x, variant: .ghost, diameter: 32, iconSize: 13, accessibilityLabel: "Dismiss") : nil
        super.init(style: .floating, cornerRadius: 18)
    }

    override func setUp() {
        super.setUp()
        isAccessibilityElement = false
        label.isAccessibilityElement = true
        label.accessibilityTraits = .staticText
        contentView.addSubview(iconView)
        contentView.addSubview(label)
        if let dismissButton {
            dismissButton.onTap = { [weak self] in self?.onDismiss?() }
            contentView.addSubview(dismissButton)
        }
    }

    override func updateAppearance() {
        super.updateAppearance()
        iconView.tintColor = RCColor.accentText
    }

    func configure(_ text: String, icon: RCIconGlyph) {
        iconView.glyph = icon
        label.text = text
        setNeedsLayout()
    }

    private var trailingSpace: CGFloat { dismissButton == nil ? 14 : 6 + 32 + 4 }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let textWidth = max(0, size.width - 12 - 14 - 8 - trailingSpace)
        let textSize = label.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude))
        let height = max(dismissButton == nil ? 32 : 40, ceil(textSize.height + 14))
        return CGSize(width: min(size.width, ceil(12 + 14 + 8 + textSize.width + trailingSpace)), height: height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cornerRadius = min(bounds.height / 2, 18)
        let textX: CGFloat = 12 + 14 + 8
        let textWidth = max(0, bounds.width - textX - trailingSpace)
        let textHeight = label.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        iconView.frame = CGRect(x: 12, y: (bounds.height - 14) / 2, width: 14, height: 14)
        label.frame = CGRect(x: textX, y: (bounds.height - textHeight) / 2, width: textWidth, height: textHeight)
        dismissButton?.frame = CGRect(x: bounds.width - 4 - 32, y: (bounds.height - 32) / 2, width: 32, height: 32)
    }
}
