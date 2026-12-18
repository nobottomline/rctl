import RctlClient
import UIKit

/// Active browser admin sessions: lists every open browser session with its
/// client description, IP, last-seen age, recent-sign-in guard, row menu,
/// drill-down to details, and top-bar "Sign out all".
@MainActor
final class RelayAdminSessionsViewController: AdminSectionViewController {
    private let sessionsSection = RCSection(title: "Browser sessions")
    private lazy var signOutAllButton: RCButton = {
        let button = RCButton(title: "Sign out all", variant: .destructiveSoft, size: .small)
        button.accessibilityIdentifier = "admin-sessions-sign-out-all"
        button.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.signOutAll() }
        }
        return button
    }()

    private var rowsByID: [String: RCListRow] = [:]
    private var menuButtonsByID: [String: RCIconButton] = [:]
    private var state: RelayAdminSessionsViewState?
    private var showsSignOutAll = false

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(
            environment: environment,
            route: .relayAdminSection(.sessions),
            section: .sessions,
            title: RelayAdminSection.sessions.title,
            presentation: presentation
        )
        sessionsSection.onHeightChange = { [weak self] _ in
            self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0)
        }
        contentView.addSubview(sessionsSection)
    }

    override var observedStores: [any RelayAdminStoring] { [admin.sessions] }

    override func topBarActions() -> [UIView] {
        showsSignOutAll ? [signOutAllButton] : []
    }

    override func contentPhase() -> AdminContentPhase {
        .from(
            admin.sessions.state,
            empty: AdminEmptyState(
                glyph: .monitor,
                title: "No browser sessions",
                message: "Nobody is signed in to the browser admin."
            )
        ) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.sessions.state.failure != nil ? admin.sessions.loadedAt : nil
    }

    override func renderContent(animated: Bool) {
        let sessions = admin.sessions.value ?? []
        let next = RelayAdminSessionsViewState(
            sessions: sessions,
            pendingMutations: admin.sessions.pendingMutations,
            now: Date()
        )
        let topBarChanged = next.showsSignOutAll != showsSignOutAll
        showsSignOutAll = next.showsSignOutAll
        signOutAllButton.isEnabled = next.canSignOutAll
        signOutAllButton.isLoading = next.isSigningOutAll
        if topBarChanged { reloadTopBarActions() }

        guard next != state else { return }
        state = next

        sessionsSection.subtitle = next.subtitle
        sessionsSection.setFootnote(next.footnote, animated: animated)

        let items = next.rows.map { rowState -> RCListGroupView.Item in
            let row = reusableRow(for: rowState, animated: animated)
            return RCListGroupView.Item(id: rowState.id, view: row)
        }
        let keep = Set(next.rows.map(\.id))
        for id in rowsByID.keys where !keep.contains(id) {
            rowsByID[id] = nil
            menuButtonsByID[id] = nil
        }
        sessionsSection.setItems(items, animated: animated)
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        sessionsSection.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    override func layoutContent(width: CGFloat) {
        let height = contentHeight(forWidth: width)
        sessionsSection.frame = CGRect(x: 0, y: 0, width: width, height: height)
        sessionsSection.layoutIfNeeded()
    }

    // MARK: Rows & menus

    private func reusableRow(for rowState: RelayAdminSessionsViewState.Row, animated: Bool) -> RCListRow {
        let trailing: RCListRow.Trailing
        if rowState.isRevoking {
            trailing = .badgeAndChevron(text: "Signing out", tone: .danger, busy: true)
        } else if rowState.isRecentlySignedIn {
            trailing = .badgeAndChevron(text: "Signed in recently", tone: .neutral, busy: false)
        } else {
            trailing = .chevron
        }
        let content = RCListRow.Content(
            title: rowState.clientLabel,
            detail: rowState.detail,
            glyph: .monitor,
            tileTone: .neutral,
            trailing: trailing
        )

        let row: RCListRow
        let menuButton: RCIconButton
        if let existing = rowsByID[rowState.id], let existingMenu = menuButtonsByID[rowState.id] {
            row = existing
            menuButton = existingMenu
            if row.content != content { row.configure(content, animated: animated) }
        } else {
            let id = rowState.id
            row = RCListRow(content: content)
            row.accessibilityIdentifier = "admin-session-\(id)"
            row.accessibilityHintText = "Opens session details"
            row.onTap = { [weak self] in self?.open(.relayAdminSession(id: id)) }

            let contextMenu = RCContextMenuInteraction { [weak self] in
                self?.menuSections(forSessionID: id)
            }
            contextMenu.attach(to: row)
            // Keep only the trailing menu button's named VoiceOver action so
            // the same menu is not announced twice.
            row.accessibilityCustomActions = nil

            menuButton = RCIconButton(
                icon: .ellipsis,
                variant: .ghost,
                diameter: 32,
                iconSize: 16,
                accessibilityLabel: "Actions for \(rowState.clientLabel)"
            )
            menuButton.accessibilityIdentifier = "admin-session-menu-\(id)"
            RCMenu.attach(to: menuButton) { [weak self] in
                self?.menuSections(forSessionID: id) ?? []
            }
            row.trailingView = menuButton

            rowsByID[id] = row
            menuButtonsByID[id] = menuButton
        }

        menuButton.accessibilityLabel = "Actions for \(rowState.clientLabel)"
        menuButton.isEnabled = !rowState.isRevoking
        return row
    }

    private func menuSections(forSessionID id: String) -> [RCMenuSection] {
        guard let rowState = state?.rows.first(where: { $0.id == id }) else { return [] }
        let clientLabel = rowState.clientLabel
        return [
            RCMenuSection(items: [
                RCMenuItem("View details", icon: .info) { [weak self] in
                    self?.open(.relayAdminSession(id: id))
                },
            ]),
            RCMenuSection(items: [
                RCMenuItem(
                    "Sign out session",
                    subtitle: rowState.isRecentlySignedIn ? "Available 10 minutes after sign-in" : nil,
                    icon: .logOut,
                    role: .destructive,
                    isEnabled: rowState.canSignOut
                ) { [weak self] in
                    guard let self else { return }
                    Task { await self.signOutSession(id: id, clientLabel: clientLabel) }
                },
            ]),
        ]
    }

    // MARK: Actions

    private func signOutSession(id: String, clientLabel: String) async {
        await perform(
            confirmation: RelayAdminSessionsViewState.signOutConfirmation(for: clientLabel),
            success: { _ in RelayAdminSessionsViewState.sessionRevokedToast }
        ) {
            try await self.admin.sessions.revoke(id: id)
        }
    }

    private func signOutAll() async {
        let recentCount = state?.recentCount ?? 0
        await perform(
            confirmation: RelayAdminSessionsViewState.signOutAllConfirmation(recentCount: recentCount),
            success: { RelayAdminSessionsViewState.signOutAllToast(revokedCount: $0) }
        ) {
            try await self.admin.sessions.revokeAll()
        }
    }
}
