import RctlClient
import UIKit

/// Browser admin sessions (stub until the full screen lands).
@MainActor
final class RelayAdminSessionsViewController: AdminListSectionViewController {
    private lazy var list = addList(title: "Browser sessions") { [weak self] id in self?.open(.relayAdminSession(id: id)) }

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.sessions), section: .sessions,
                   title: RelayAdminSection.sessions.title, presentation: presentation)
        _ = list
    }

    override var observedStores: [any RelayAdminStoring] { [admin.sessions] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.sessions.state, empty: AdminEmptyState(
            glyph: .monitor, title: "No browser sessions", message: "Nobody is signed in to the browser admin."
        )) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.sessions.state.failure != nil ? admin.sessions.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        let now = Date()
        list.apply((admin.sessions.value ?? []).map { session in
            AdminRowModel(id: session.id, content: RCListRow.Content(
                title: RelayAdminFormat.describeClient(userAgent: session.userAgent, hints: session.clientHints, touchPoints: session.touchPoints),
                detail: "\(session.ip.isEmpty ? "unknown IP" : session.ip) · seen \(RelayAdminFormat.relative(session.lastSeenAt, now: now))",
                glyph: .monitor, tileTone: .neutral, trailing: .chevron
            ))
        }, animated: animated)
    }
}
