import UIKit

/// Covers a secret-bearing screen while the scene is inactive, so the app
/// switcher snapshot and screen recording during a system prompt never show
/// a pairing code, token or invitation. Attach it to the screen's view; it
/// only acts while that view is in a window.
///
/// The owning screen keeps the shield while it is visible and calls
/// `invalidate()` from `viewDidDisappear`. The cover never outlives its
/// purpose even without that call: it removes itself when the scene becomes
/// active again, and when the shield is released.
@MainActor
final class SecretSnapshotShield: NSObject {
    private weak var protectedView: UIView?
    /// Held by the window; gone once the cover removed itself.
    private weak var cover: SecretSnapshotCoverView?
    private var isActive = true

    init(protecting view: UIView) {
        protectedView = view
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willDeactivate(_:)), name: UIScene.willDeactivateNotification, object: nil)
        center.addObserver(self, selector: #selector(didActivate(_:)), name: UIScene.didActivateNotification, object: nil)
    }

    deinit {
        // A cover left by a shield released while the scene was inactive
        // would block the whole window (it is accessibility-modal).
        let cover = cover
        Task { @MainActor in cover?.removeFromSuperview() }
    }

    var isCovering: Bool { cover?.superview != nil }

    /// Ends protection now (the secret screen closed). Call it from the
    /// secret screen's `viewDidDisappear`.
    func invalidate() {
        isActive = false
        cover?.removeFromSuperview()
        cover = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func willDeactivate(_ notification: Notification) {
        sceneWillDeactivate(notification.object as? UIScene)
    }

    @objc private func didActivate(_ notification: Notification) {
        sceneDidActivate(notification.object as? UIScene)
    }

    func sceneWillDeactivate(_ scene: UIScene?) {
        guard isActive, !isCovering, let window = protectedView?.window, scene == nil || window.windowScene === scene else { return }
        let cover = SecretSnapshotCoverView(frame: window.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(cover)
        self.cover = cover
    }

    func sceneDidActivate(_ scene: UIScene?) {
        guard let cover, scene == nil || cover.window?.windowScene === scene else { return }
        cover.removeFromSuperview()
        self.cover = nil
    }
}

/// Opaque canvas with a lock glyph and a line of text that wraps at large
/// sizes. No blur: the snapshot must not reveal anything underneath. It
/// removes itself when its scene becomes active, whatever happened to the
/// shield that placed it.
@MainActor
final class SecretSnapshotCoverView: RCView {
    static let message = "Hidden while rctl is inactive"
    private let icon = RCIconView(.lock, pointSize: 28)
    private let label = RCLabel(SecretSnapshotCoverView.message, style: .callout, color: RCColor.textSecondary, lines: 0, alignment: .center)

    override func setUp() {
        accessibilityViewIsModal = true
        isAccessibilityElement = true
        accessibilityLabel = Self.message
        icon.isAccessibilityElement = false
        label.isAccessibilityElement = false
        addSubview(icon)
        addSubview(label)
        NotificationCenter.default.addObserver(self, selector: #selector(sceneDidActivate(_:)),
                                               name: UIScene.didActivateNotification, object: nil)
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, let window else {
            removeFromSuperview()
            return
        }
        if window.windowScene === scene { removeFromSuperview() }
    }

    override func updateAppearance() {
        backgroundColor = RCColor.background
        icon.tintColor = RCColor.textTertiary
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = icon.pointSize
        let width = max(0, bounds.width - RCLayout.gutter * 2)
        let labelHeight = ceil(label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let total = side + RCSpace.md + labelHeight
        let top = max(0, (bounds.height - total) / 2)
        icon.frame = RCLayout.pixelAligned(CGRect(x: (bounds.width - side) / 2, y: top, width: side, height: side))
        label.frame = RCLayout.pixelAligned(CGRect(x: RCLayout.gutter, y: top + side + RCSpace.md, width: width, height: labelHeight))
    }

#if DEBUG
    var labelFrameForTesting: CGRect { label.frame }
    var labelLineLimitForTesting: Int { label.numberOfLines }
#endif
}
