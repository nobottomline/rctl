import UIKit

/// Covers the remote screen while the trackpad is on. Finger touches become
/// relative mouse gestures (see `RemoteTrackpadGestures`); a mouse or
/// trackpad attached to this iPad moves the remote cursor directly: hover is
/// motion, clicks are buttons and scrolling is the wheel (iOS 13.4+). The
/// local pointer is hidden over the stage so only the device's cursor shows.
///
/// A ring follows the finger as a cursor hint, and a one-line guide shows
/// for a few seconds when the trackpad turns on.
@MainActor
final class RemoteTrackpadOverlayView: RCView, UIGestureRecognizerDelegate {
    weak var controller: RemoteInputController?

    /// Region covered by chrome (keyboard panel); touches cannot start there.
    var inputExclusion: CGRect = .null

    private var fingerIDs: [ObjectIdentifier: Int] = [:]
    private var nextFingerID = 0
    private var indirectTouches: [ObjectIdentifier: (point: CGPoint, buttons: [RemotePointerButton])] = [:]
    private var hoverPoint: CGPoint?
    private var lastScroll: CGPoint = .zero
    private var pointerInteraction: AnyObject?

    private let ring = CAShapeLayer()
    private let guide = RCSurfaceView(style: .floating, cornerRadius: 16)
    private let guideLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 0, alignment: .center)
    private var guideHideWork: DispatchWorkItem?

    override func setUp() {
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityLabel = "Trackpad"
        accessibilityHint = "Move one finger to move the pointer, tap to click, drag two fingers to scroll."
        accessibilityTraits = .allowsDirectInteraction

        ring.fillColor = UIColor.clear.cgColor
        ring.lineWidth = 2
        ring.opacity = 0
        ring.path = UIBezierPath(ovalIn: CGRect(x: -22, y: -22, width: 44, height: 44)).cgPath
        layer.addSublayer(ring)

        guide.isUserInteractionEnabled = false
        guide.alpha = 0
        guideLabel.text = "One finger moves the pointer. Tap to click, two fingers to scroll or right-click, hold to drag."
        guide.contentView.addSubview(guideLabel)
        addSubview(guide)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.delegate = self
        addGestureRecognizer(hover)
        if #available(iOS 13.4, *) {
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
            scroll.allowedScrollTypesMask = .all
            scroll.maximumNumberOfTouches = 0
            scroll.cancelsTouchesInView = false
            scroll.delegate = self
            addGestureRecognizer(scroll)
            let interaction = UIPointerInteraction(delegate: RemoteHiddenPointer.shared)
            addInteraction(interaction)
            pointerInteraction = interaction
        }
    }

    override func updateAppearance() {
        ring.strokeColor = RCColor.accent.cgColor(for: self)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    /// Shows the guide once per activation.
    func showGuide() {
        guideHideWork?.cancel()
        RCMotion.animate(duration: 0.2) { self.guide.alpha = 1 }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                RCMotion.animate(duration: 0.3) { self.guide.alpha = 0 }
            }
        }
        guideHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    /// The trackpad turned off: forget every touch and hide hints.
    func reset() {
        guideHideWork?.cancel()
        guideHideWork = nil
        guide.alpha = 0
        fingerIDs.removeAll()
        indirectTouches.removeAll()
        hoverPoint = nil
        hideRing()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = min(bounds.width - 48, 340)
        let height = guideLabel.sizeThatFits(CGSize(width: width - 28, height: .greatestFiniteMagnitude)).height + 20
        // Centered: clear of the pills at the top and the link notice at the bottom.
        guide.frame = CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
        guideLabel.frame = CGRect(x: 14, y: 10, width: width - 28, height: height - 20)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if !inputExclusion.isNull, inputExclusion.contains(point) { return false }
        return super.point(inside: point, with: event)
    }

    // MARK: Touches

    private func isIndirect(_ touch: UITouch) -> Bool {
        if #available(iOS 13.4, *) { return touch.type == .indirectPointer }
        return false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let controller else { return }
        for touch in touches {
            let point = touch.location(in: self)
            if isIndirect(touch) {
                let buttons = Self.buttons(for: event)
                indirectTouches[ObjectIdentifier(touch)] = (point, buttons)
                buttons.forEach { controller.indirectButton($0, down: true) }
                continue
            }
            let id = nextFingerID
            nextFingerID &+= 1
            fingerIDs[ObjectIdentifier(touch)] = id
            controller.trackpadTouchBegan(id, at: point, time: touch.timestamp)
            if fingerIDs.count == 1 { showRing(at: point) }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let controller else { return }
        for touch in touches {
            let point = touch.location(in: self)
            let key = ObjectIdentifier(touch)
            if let indirect = indirectTouches[key] {
                controller.indirectMove(dx: Double(point.x - indirect.point.x), dy: Double(point.y - indirect.point.y))
                indirectTouches[key] = (point, indirect.buttons)
                continue
            }
            guard let id = fingerIDs[key] else { continue }
            controller.trackpadTouchMoved(id, to: point, time: touch.timestamp)
            if fingerIDs.count == 1 { moveRing(to: point) }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches)
    }

    private func finish(_ touches: Set<UITouch>) {
        guard let controller else { return }
        for touch in touches {
            let key = ObjectIdentifier(touch)
            if let indirect = indirectTouches.removeValue(forKey: key) {
                indirect.buttons.forEach { controller.indirectButton($0, down: false) }
                continue
            }
            guard let id = fingerIDs.removeValue(forKey: key) else { continue }
            controller.trackpadTouchEnded(id, at: touch.location(in: self), time: touch.timestamp)
        }
        if fingerIDs.isEmpty { hideRing() }
    }

    private static func buttons(for event: UIEvent?) -> [RemotePointerButton] {
        guard #available(iOS 13.4, *), let mask = event?.buttonMask else { return [.left] }
        var result: [RemotePointerButton] = []
        if mask.contains(.primary) { result.append(.left) }
        if mask.contains(.secondary) { result.append(.right) }
        if mask.contains(UIEvent.ButtonMask.button(3)) { result.append(.middle) }
        return result.isEmpty ? [.left] : result
    }

    // MARK: Attached pointing devices

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        let point = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            hoverPoint = point
        case .changed:
            if let last = hoverPoint {
                controller?.indirectMove(dx: Double(point.x - last.x), dy: Double(point.y - last.y))
            }
            hoverPoint = point
        default:
            hoverPoint = nil
        }
    }

    @objc private func handleScroll(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        switch recognizer.state {
        case .began:
            lastScroll = translation
        case .changed:
            controller?.indirectScroll(dy: Double(translation.y - lastScroll.y))
            lastScroll = translation
        default:
            lastScroll = .zero
        }
    }

    // MARK: Cursor hint

    private func showRing(at point: CGPoint) {
        withoutImplicitAnimations {
            ring.position = point
            ring.opacity = 0.9
        }
    }

    private func moveRing(to point: CGPoint) {
        withoutImplicitAnimations { ring.position = point }
    }

    private func hideRing() {
        ring.opacity = 0
    }
}

/// Hides this iPad's own pointer over the trackpad surface (iOS 13.4+).
@available(iOS 13.4, *)
@MainActor
private final class RemoteHiddenPointer: NSObject, UIPointerInteractionDelegate {
    static let shared = RemoteHiddenPointer()

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        UIPointerStyle.hidden()
    }
}
