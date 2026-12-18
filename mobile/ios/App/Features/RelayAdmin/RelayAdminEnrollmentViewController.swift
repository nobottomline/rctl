import RctlClient
import UIKit

/// Enrollment section (stub until the full screen lands): active tokens and history.
@MainActor
final class RelayAdminEnrollmentViewController: AdminListSectionViewController {
    private lazy var activeList = addList(title: "Active") { _ in }
    private lazy var historyList = addList(title: "History") { _ in }

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.enrollment), section: .enrollment,
                   title: RelayAdminSection.enrollment.title, presentation: presentation)
        _ = activeList
        _ = historyList
    }

    override var observedStores: [any RelayAdminStoring] { [admin.enrollment] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.enrollment.state, empty: AdminEmptyState(
            glyph: .keyRound, title: "No tokens yet", message: "Create one to pair a device."
        )) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.enrollment.state.failure != nil ? admin.enrollment.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        let now = Date()
        func row(_ token: RelayAdminEnrollment) -> AdminRowModel {
            let expiry = token.isActive
                ? (token.neverExpires ? "never expires" : "expires \(RelayAdminFormat.countdown(token.expiresAt, now: now))")
                : "created \(RelayAdminFormat.relative(token.createdAt, now: now))"
            return AdminRowModel(id: token.id, content: RCListRow.Content(
                title: token.label.isEmpty ? "Untitled token" : token.label,
                detail: "\(RelayAdminFormat.shortID(token.id, head: 12, tail: 0)) · \(expiry)",
                glyph: .keyRound, tileTone: token.isActive ? .accent : .neutral,
                trailing: .badge(text: RelayAdminFormat.humanize(token.status.rawValue), tone: token.isActive ? .success : .neutral, busy: false)
            ))
        }
        activeList.section.isHidden = admin.enrollment.active.isEmpty
        historyList.section.isHidden = admin.enrollment.history.isEmpty
        activeList.apply(admin.enrollment.active.map(row), animated: animated)
        historyList.apply(admin.enrollment.history.map(row), animated: animated)
    }
}
