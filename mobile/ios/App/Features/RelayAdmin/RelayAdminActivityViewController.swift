import RctlClient
import UIKit

/// Activity section (stub until the full screen lands): the newest events.
/// The full screen pages with `admin.activity.loadMore()` in a recycling list.
@MainActor
final class RelayAdminActivityViewController: AdminListSectionViewController {
    private static let visibleLimit = 40
    private lazy var list = addList(title: "Recent events") { _ in }

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.activity), section: .activity,
                   title: RelayAdminSection.activity.title, presentation: presentation)
        _ = list
    }

    /// Sessions and controllers name the actors.
    override var observedStores: [any RelayAdminStoring] { [admin.activity, admin.controllers, admin.sessions] }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.activity.state, empty: AdminEmptyState(
            glyph: .history, title: "No activity yet", message: "Administrative actions and connections appear here."
        )) { $0.entries.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.activity.state.failure != nil ? admin.activity.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        let now = Date()
        let context = RelayAdminActivityFormat.Context(sessions: admin.sessions.value ?? [], controllers: admin.controllers.value ?? [])
        list.apply(admin.activity.entries.prefix(Self.visibleLimit).map { entry in
            let actor = RelayAdminActivityFormat.actor(for: entry, context: context)
            let summary = RelayAdminActivityFormat.summary(for: entry)
            let detail = [actor?.label, summary.isEmpty ? nil : summary, RelayAdminFormat.relative(entry.timestamp, now: now)]
                .compactMap { $0 }.joined(separator: " · ")
            let tone: RCIconTile.Tone = switch RelayAdminActivityFormat.tone(for: entry.event) {
            case .positive: .success
            case .danger: .danger
            case .signal: .accent
            case .muted: .neutral
            }
            return AdminRowModel(id: String(entry.id), content: RCListRow.Content(
                title: RelayAdminActivityFormat.label(for: entry.event), detail: detail, glyph: .activity, tileTone: tone, trailing: .none
            ))
        }, animated: animated)
    }
}
