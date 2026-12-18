import RctlClient
import UIKit

/// Guest access section (stub until the full screen lands): live and ended grants.
@MainActor
final class RelayAdminGuestAccessViewController: AdminListSectionViewController {
    private lazy var liveList = addList(title: "Available") { _ in }
    private lazy var endedList = addList(title: "Ended") { _ in }

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.guests), section: .guests,
                   title: RelayAdminSection.guests.title, presentation: presentation)
        _ = liveList
        _ = endedList
    }

    /// Devices decide which grants can be created, so they load alongside.
    override var observedStores: [any RelayAdminStoring] { [admin.guests, admin.devices] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.guests.state, empty: AdminEmptyState(
            glyph: .users, title: "No temporary access", message: "A one-time link grants a guest access to one device."
        )) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.guests.state.failure != nil ? admin.guests.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        let now = Date()
        func row(_ grant: RelayAdminGuestGrant) -> AdminRowModel {
            let detail = "\(grant.deviceName) · \(RelayAdminFormat.plural(grant.permissions.count, "permission")) · "
                + (grant.status.isLive ? "expires \(RelayAdminFormat.countdown(grant.expiresAt, now: now))" : "ended")
            return AdminRowModel(id: grant.id, content: RCListRow.Content(
                title: grant.label.isEmpty ? RelayAdminChoices.defaultGuestLabel : grant.label, detail: detail,
                glyph: .user, tileTone: grant.status.isLive ? .accent : .neutral,
                trailing: .badge(text: RelayAdminFormat.humanize(grant.status.rawValue), tone: grant.status.isLive ? .success : .neutral, busy: false)
            ))
        }
        liveList.section.isHidden = admin.guests.live.isEmpty
        endedList.section.isHidden = admin.guests.ended.isEmpty
        liveList.apply(admin.guests.live.map(row), animated: animated)
        endedList.apply(admin.guests.ended.map(row), animated: animated)
    }
}
