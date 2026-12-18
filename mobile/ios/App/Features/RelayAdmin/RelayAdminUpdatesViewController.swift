import RctlClient
import UIKit

/// Relay server updates (stub until the full screen lands): installed and
/// latest versions, the current phase and the last check.
@MainActor
final class RelayAdminUpdatesViewController: AdminSectionViewController {
    private let details = RCSection(title: "Relay server")
    private var rows: [String: RCKeyValueRow] = [:]

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.updates), section: .updates,
                   title: RelayAdminSection.updates.title, presentation: presentation)
        details.group.separatorInset = RCKeyValueRow.insets.left
        details.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        contentView.addSubview(details)
    }

    override var observedStores: [any RelayAdminStoring] { [admin.updates] }

    override func contentPhase() -> AdminContentPhase {
        if admin.updates.isNotManaged {
            return .empty(AdminEmptyState(glyph: .server, title: "Updates not managed",
                                          message: "Server updates are not managed by the setup wizard on this relay."))
        }
        return .from(admin.updates.state)
    }

    override func staleResourceDate() -> Date? {
        admin.updates.state.failure != nil ? admin.updates.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        guard let updates = admin.updates.value else { return }
        let values: [(String, String)] = [
            ("Installed", updates.installed),
            ("Latest verified", updates.latest ?? "Not checked"),
            ("Status", RelayAdminFormat.hostUpdatePhase(updates.phase)),
            ("Last checked", RelayAdminFormat.relative(updates.checkedAt, now: Date())),
            ("Automatic updates", updates.policy.automatic ? String(format: "%02d:00 UTC", updates.policy.hourUTC) : "Off"),
        ]
        details.setRows(values.map { key, value in
            let row = rows[key] ?? RCKeyValueRow(label: key)
            rows[key] = row
            row.configure(RCKeyValueRow.Content(label: key, value: value), animated: animated)
            return RCListGroupView.Item(id: key, view: row)
        }, animated: animated)
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        details.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    override func layoutContent(width: CGFloat) {
        details.frame = CGRect(x: 0, y: 0, width: width, height: contentHeight(forWidth: width))
        details.layoutIfNeeded()
    }
}
