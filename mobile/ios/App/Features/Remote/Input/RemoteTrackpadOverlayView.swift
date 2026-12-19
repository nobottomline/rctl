import UIKit

/// Covers the remote screen while the trackpad is on. Finger touches become
/// relative mouse gestures (see `RemoteTrackpadGestures`); a mouse or
/// trackpad attached to this iPad moves the remote cursor directly: hover is
/// motion, clicks are buttons and scrolling is the wheel (iOS 13.4+). The
/// local pointer is hidden over the stage so only the device's cursor shows.
///
/// A ring follows the finger as a cursor hint, and a one-line guide shows
/// for a few seconds when the trackpad turns on.
/// What the overlay drives; `RemoteInputController` in the app.
@MainActor
protocol RemoteTrackpadInput: AnyObject {
    func trackpadTouchBegan(_ id: Int, at point: CGPoint, time: TimeInterval)
    func trackpadTouchMoved(_ id: Int, to point: CGPoint, time: TimeInterval)
    func trackpadTouchEnded(_ id: Int, at point: CGPoint, time: TimeInterval)
    func trackpadTouchesCancelled()
    func indirectMove(dx: Double, dy: Double)
    func indirectButton(_ button: RemotePointerButton, down: Bool)
    func indirectScroll(dy: Double)
}

extension RemoteInputController: RemoteTrackpadInput {}

@MainActor
final class RemoteTrackpadOverlayView: RCView, UIGestureRecognizerDelegate {
    weak var controller: (any RemoteTrackpadInput)?

    /// One touch as the overlay tracks it (a `UITouch`, or a test stand-in).
    struct TouchSample {
        let key: ObjectIdentifier
        let point: CGPoint
        let time: TimeInterval
        let isIndirect: Bool
    }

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

    private func samples(_ touches: Set<UITouch>) -> [TouchSample] {
        touches.map { TouchSample(key: ObjectIdentifier($0), point: $0.location(in: self), time: $0.timestamp,
                                  isIndirect: isIndirect($0)) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        began(samples(touches), buttons: Self.buttons(for: event))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        moved(samples(touches))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        ended(samples(touches))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelled(samples(touches))
    }

    func began(_ touches: [TouchSample], buttons: [RemotePointerButton]) {
        guard let controller else { return }
        for touch in touches {
            if touch.isIndirect {
                indirectTouches[touch.key] = (touch.point, buttons)
                buttons.forEach { controller.indirectButton($0, down: true) }
                continue
            }
            let id = nextFingerID
            nextFingerID &+= 1
            fingerIDs[touch.key] = id
            controller.trackpadTouchBegan(id, at: touch.point, time: touch.time)
            if fingerIDs.count == 1 { showRing(at: touch.point) }
        }
    }

    func moved(_ touches: [TouchSample]) {
        guard let controller else { return }
        for touch in touches {
            if let indirect = indirectTouches[touch.key] {
                controller.indirectMove(dx: Double(touch.point.x - indirect.point.x), dy: Double(touch.point.y - indirect.point.y))
                indirectTouches[touch.key] = (touch.point, indirect.buttons)
                continue
            }
            guard let id = fingerIDs[touch.key] else { continue }
            controller.trackpadTouchMoved(id, to: touch.point, time: touch.time)
            if fingerIDs.count == 1 { moveRing(to: touch.point) }
        }
    }

    func ended(_ touches: [TouchSample]) {
        guard let controller else { return }
        for touch in touches {
            if let indirect = indirectTouches.removeValue(forKey: touch.key) {
                indirect.buttons.forEach { controller.indirectButton($0, down: false) }
                continue
            }
            guard let id = fingerIDs.removeValue(forKey: touch.key) else { continue }
            controller.trackpadTouchEnded(id, at: touch.point, time: touch.time)
        }
        if fingerIDs.isEmpty { hideRing() }
    }

    /// The system took the touches (an alert, a system gesture). That is not
    /// a lift, so it must never read as a tap: the finger gesture is
    /// abandoned as a whole and held buttons are released without a click.
    func cancelled(_ touches: [TouchSample]) {
        guard let controller else { return }
        var cancelledFinger = false
        for touch in touches {
            if let indirect = indirectTouches.removeValue(forKey: touch.key) {
                indirect.buttons.forEach { controller.indirectButton($0, down: false) }
                continue
            }
            if fingerIDs.removeValue(forKey: touch.key) != nil { cancelledFinger = true }
        }
        if cancelledFinger {
            // Fingers still down cannot finish a gesture that lost one of its
            // fingers; they are ignored until they lift.
            fingerIDs.removeAll()
            controller.trackpadTouchesCancelled()
        }
        if fingerIDs.isEmpty { hideRing() }
    }

    var isRingVisibleForTesting: Bool { ring.opacity > 0 }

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
