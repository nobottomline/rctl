import UIKit

/// Covers a secret-bearing screen while the scene is inactive, so the app
/// switcher snapshot and screen recording during a system prompt never show
/// a pairing code, token or invitation. Attach it to the screen's view; it
/// only acts while that view is in a window.
@MainActor
final class SecretSnapshotShield: NSObject {
    private weak var protectedView: UIView?
    private var cover: UIView?
    private var isActive = true

    init(protecting view: UIView) {
        protectedView = view
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willDeactivate(_:)), name: UIScene.willDeactivateNotification, object: nil)
        center.addObserver(self, selector: #selector(didActivate(_:)), name: UIScene.didActivateNotification, object: nil)
    }

    var isCovering: Bool { cover != nil }

    /// Ends protection now (the secret screen closed).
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
        guard isActive, cover == nil, let window = protectedView?.window, scene == nil || window.windowScene === scene else { return }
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

/// Opaque canvas with a lock glyph and one line of text. No blur: the
/// snapshot must not reveal anything underneath.
@MainActor
private final class SecretSnapshotCoverView: RCView {
    private let icon = RCIconView(.lock, pointSize: 28)
    private let label = RCLabel("Hidden while rctl is inactive", style: .callout, color: RCColor.textSecondary, alignment: .center)

    override func setUp() {
        accessibilityViewIsModal = true
        isAccessibilityElement = true
        accessibilityLabel = "Hidden while rctl is inactive"
        icon.isAccessibilityElement = false
        label.isAccessibilityElement = false
        addSubview(icon)
        addSubview(label)
    }

    override func updateAppearance() {
        backgroundColor = RCColor.background
        icon.tintColor = RCColor.textTertiary
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = icon.pointSize
        let labelHeight = RCTypography.lineHeight(.callout, compatibleWith: traitCollection)
        let total = side + RCSpace.md + labelHeight
        let top = (bounds.height - total) / 2
        icon.frame = RCLayout.pixelAligned(CGRect(x: (bounds.width - side) / 2, y: top, width: side, height: side))
        label.frame = RCLayout.pixelAligned(CGRect(x: RCLayout.gutter, y: top + side + RCSpace.md,
                                                   width: max(0, bounds.width - RCLayout.gutter * 2), height: labelHeight))
    }
}
