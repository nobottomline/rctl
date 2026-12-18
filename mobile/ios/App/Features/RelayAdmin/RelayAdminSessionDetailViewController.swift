import RctlClient
import UIKit

/// One browser admin session.
@MainActor
final class RelayAdminSessionDetailViewController: AdminDetailViewController {
    let sessionID: String
    private lazy var details = addGroup("Session")

    init(environment: AppEnvironment, sessionID: String) {
        self.sessionID = sessionID
        super.init(environment: environment, route: .relayAdminSession(id: sessionID), section: nil, title: "Session", presentation: .pushed)
        _ = details
    }

    override var observedStores: [any RelayAdminStoring] { [admin.sessions] }

    private var session: RelayAdminBrowserSession? { admin.sessions.value?.first { $0.id == sessionID } }

    override func contentPhase() -> AdminContentPhase {
        if admin.sessions.hasLoaded, session == nil {
            return .empty(AdminEmptyState(glyph: .monitor, title: "Session ended", message: "This browser session is no longer signed in."))
        }
        return .from(admin.sessions.state)
    }

    override func renderContent(animated: Bool) {
        guard let session else { return }
        setScreenTitle(RelayAdminFormat.describeClient(userAgent: session.userAgent, hints: session.clientHints, touchPoints: session.touchPoints))
        let now = Date()
        details.apply([
            ("IP address", session.ip.isEmpty ? "unknown" : session.ip),
            ("Signed in", RelayAdminFormat.absolute(session.createdAt)),
            ("Last seen", RelayAdminFormat.relative(session.lastSeenAt, now: now)),
            ("Auto sign-out", RelayAdminFormat.countdown(session.expiresAt, now: now)),
        ], animated: animated)
    }
}
