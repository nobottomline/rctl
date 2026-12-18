import UIKit

/// Where secret copies go; `UIPasteboard` in the app, a recorder in tests.
@MainActor
protocol SecretPasteboardWriting: AnyObject {
    func setItems(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any])
}

extension UIPasteboard: SecretPasteboardWriting {}

/// Copies one-time secrets (pairing data, tokens, invitation links) so they
/// stay on this phone (never Universal Clipboard) and expire on their own.
@MainActor
enum SecretPasteboard {
    /// Long enough to paste into another app, short enough not to linger.
    static let defaultLifetime: TimeInterval = 120
    /// UTF-8 plain text, spelled out to avoid a deprecated constant.
    static let plainTextType = "public.utf8-plain-text"

    static func copy(_ text: String, expiresAfter lifetime: TimeInterval = defaultLifetime,
                     to pasteboard: SecretPasteboardWriting = UIPasteboard.general, now: Date = Date()) {
        pasteboard.setItems([[plainTextType: text]], options: [
            .localOnly: true,
            .expirationDate: now.addingTimeInterval(lifetime),
        ])
    }
}
