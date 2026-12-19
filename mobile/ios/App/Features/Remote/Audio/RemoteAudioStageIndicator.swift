import Combine
import UIKit

/// The session screen hosts the stage indicator. Adopted by the session
/// screen; the Audio tool attaches its controller on first open, so sessions
/// that never use audio create nothing.
@MainActor
protocol RemoteAudioStageHosting: AnyObject {
    func attachAudioIndicator(_ controller: RemoteAudioController)
}

/// A small opaque pill at the top corner of the video while Listen, the room
/// microphone or Talk runs: one glyph per live lane and a stop button. Tap
/// the glyphs to open Audio; Stop ends every lane at once. Hidden (and
/// inert) when nothing is live, so the stage stays clear.
///
/// It also shows stop explanations (connection lost, interruption) as a
/// toast while the Audio sheet is closed.
@MainActor
final class RemoteAudioStageIndicator: RCView {
    var onOpen: (() -> Void)?

    private(set) weak var controller: RemoteAudioController?
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private var noticeObservation: AnyCancellable?
    private let openControl = UIControl()
    private let glyphs: [RCIconView] = (0..<3).map { _ in RCIconView(pointSize: 15, strokeWidth: 2.2) }
    private let divider = CALayer()
    private let stopButton = RCIconButton(icon: .square, variant: .ghost, diameter: 32, iconSize: 12,
                                          accessibilityLabel: "Stop audio")
    private var sources: [RemoteAudioSource] = []
    private var shown = false

    static let height: CGFloat = 36

    override func setUp() {
        alpha = 0
        isHidden = true
        accessibilityElementsHidden = true
        layer.addSublayer(divider)
        openControl.isAccessibilityElement = true
        openControl.accessibilityTraits = .button
        openControl.accessibilityHint = "Opens Audio."
        openControl.addTarget(self, action: #selector(openTapped), for: .touchUpInside)
        addSubview(openControl)
        glyphs.forEach { glyph in
            glyph.isUserInteractionEnabled = false
            openControl.addSubview(glyph)
        }
        stopButton.haptic = .medium
        stopButton.onTap = { [weak self] in self?.controller?.stopAll() }
        addSubview(stopButton)
    }

    func bind(_ controller: RemoteAudioController) {
        guard controller !== self.controller else { return }
        self.controller = controller
        renderer.observe(controller)
        noticeObservation = controller.stopNotices.sink { [weak self, weak controller] notice in
            MainActor.assumeIsolated {
                guard let self, let controller, !controller.isSheetVisible, self.window != nil else { return }
                RCToast.show(notice, tone: .warning, icon: .volumeX, duration: 4)
            }
        }
        renderer.renderNow()
    }

    override func updateAppearance() {
        layer.backgroundColor = RCColor.surface.cgColor(for: self)
        layer.borderColor = RCColor.line.cgColor(for: self)
        layer.borderWidth = RCLayout.hairline
        divider.backgroundColor = RCColor.line.cgColor(for: self)
        applyGlyphColors()
    }

    private func render() {
        guard let controller else { return }
        let next = controller.liveSources
        if next != sources {
            sources = next
            for (index, glyph) in glyphs.enumerated() {
                glyph.isHidden = index >= next.count
                if index < next.count { glyph.glyph = Self.glyph(for: next[index]) }
            }
            openControl.accessibilityLabel = next.isEmpty ? nil : "Audio live: " + next.map(Self.name(for:)).joined(separator: ", ")
            invalidateIntrinsicContentSize()
            superview?.setNeedsLayout()
            setNeedsLayout()
        }
        applyGlyphColors()
        setShown(!next.isEmpty)
    }

    private func applyGlyphColors() {
        guard let controller else { return }
        for (index, source) in sources.enumerated() where index < glyphs.count {
            let live = controller.state(of: source) == .on
            let color = source == .talk ? RCColor.dangerText : RCColor.accentText
            glyphs[index].tintColor = live ? color : RCColor.textTertiary
        }
    }

    private func setShown(_ visible: Bool) {
        guard visible != shown else { return }
        shown = visible
        accessibilityElementsHidden = !visible
        isUserInteractionEnabled = visible
        if visible { isHidden = false }
        let animate = window != nil && !RCMotion.reduceMotion
        let changes: @MainActor () -> Void = {
            self.alpha = visible ? 1 : 0
        }
        let finish: @MainActor (Bool) -> Void = { [weak self] _ in
            guard let self, !self.shown else { return }
            self.isHidden = true
        }
        if animate {
            RCMotion.animate(duration: RCMotion.quickDuration, animations: changes, completion: finish)
        } else {
            changes()
            finish(true)
        }
        if visible { UIAccessibility.post(notification: .layoutChanged, argument: nil) }
    }

    @objc private func openTapped() {
        RCHaptics.play(.selection)
        onOpen?()
    }

    private static func glyph(for source: RemoteAudioSource) -> RCIconGlyph {
        switch source {
        case .listen: .headphones
        case .roomMicrophone: .ear
        case .talk: .mic
        }
    }

    private static func name(for source: RemoteAudioSource) -> String {
        switch source {
        case .listen: "device audio"
        case .roomMicrophone: "room microphone"
        case .talk: "Talk"
        }
    }

    // MARK: Layout

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let count = CGFloat(max(1, sources.count))
        return CGSize(width: 12 + count * 15 + (count - 1) * 8 + 10 + 1 + 34, height: Self.height)
    }

    override var intrinsicContentSize: CGSize { sizeThatFits(.zero) }

    override func layoutSubviews() {
        super.layoutSubviews()
        withoutImplicitAnimations {
            layer.cornerRadius = bounds.height / 2
            layer.cornerCurve = .continuous
        }
        let stopX = bounds.width - 34
        openControl.frame = CGRect(x: 0, y: 0, width: stopX, height: bounds.height)
        var x: CGFloat = 12
        for glyph in glyphs where !glyph.isHidden {
            glyph.frame = CGRect(x: x, y: (bounds.height - 15) / 2, width: 15, height: 15)
            x += 15 + 8
        }
        withoutImplicitAnimations {
            divider.frame = CGRect(x: stopX, y: 8, width: RCLayout.hairline, height: bounds.height - 16)
        }
        stopButton.frame = CGRect(x: stopX + 1, y: (bounds.height - 32) / 2, width: 32, height: 32)
    }

    /// Nothing to read or activate while no audio is live.
    override var accessibilityElements: [Any]? {
        get { shown ? [openControl, stopButton] : [] }
        set {}
    }

    /// Generous touch area around a small pill on the video.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard shown else { return false }
        return bounds.insetBy(dx: -4, dy: -6).contains(point)
    }
}
