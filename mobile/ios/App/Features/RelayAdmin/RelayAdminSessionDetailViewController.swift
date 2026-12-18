import RctlClient
import UIKit

/// One browser admin session: where and when it signed in, its user agent,
/// its recent activity, and Sign out. On wide windows the details and
/// Sign out sit on the left and the activity on the right.
///
/// The section base supplies polling while visible, stale and failed
/// states, and closing when administration is lost.
@MainActor
final class RelayAdminSessionDetailViewController: AdminColumnsSectionViewController {
    let sessionID: String

    private let detailsSection = RCSection(title: "Details")
    private let activitySection = RCSection(title: "Recent activity · this session")
    private let userAgentRow = RCKeyValueRow(content: .init(label: "User agent", valueIsMonospaced: true, wrapsValue: true))
    private let recentNote = RCCallout(text: RelayAdminSessionDetailViewState.recentSignInNote, icon: .shieldAlert, tone: .neutral)
    private let signOutButton = RCButton(title: "Sign out session", icon: .logOut, variant: .destructive, size: .large)

    private var factRowsByID: [String: RCKeyValueRow] = [:]
    private var activityRowsByID: [Int64: RCListRow] = [:]
    private var detailState: RelayAdminSessionDetailViewState?

    init(environment: AppEnvironment, sessionID: String) {
        self.sessionID = sessionID
        super.init(environment: environment, route: .relayAdminSession(id: sessionID), section: nil, title: "Session", presentation: .pushed)
        setUpContent()
    }

    override var observedStores: [any RelayAdminStoring] { [admin.sessions, admin.activity] }

    /// Before the first render, which the base runs when the view loads.
    private func setUpContent() {
        scrollView.accessibilityIdentifier = "admin-session-detail-scroll"
        detailsSection.group.separatorInset = RCKeyValueRow.insets.left
        for section in [detailsSection, activitySection] {
            section.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        }
        userAgentRow.accessibilityIdentifier = "admin-session-user-agent"
        recentNote.isHidden = true
        recentNote.accessibilityIdentifier = "admin-session-recent-note"
        signOutButton.accessibilityIdentifier = "admin-session-sign-out"
        signOutButton.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.signOutSession() }
        }
        [detailsSection, activitySection, recentNote, signOutButton].forEach(contentView.addSubview)
    }

    private var session: RelayAdminBrowserSession? {
        admin.sessions.value?.first { $0.id == sessionID }
    }

    override func contentPhase() -> AdminContentPhase {
        if admin.sessions.hasLoaded, session == nil {
            return .empty(AdminEmptyState(glyph: .monitor, title: "Session ended",
                                          message: "This browser session is no longer signed in."))
        }
        return .from(admin.sessions.state)
    }

    override func staleResourceDate() -> Date? {
        admin.sessions.state.failure != nil ? admin.sessions.loadedAt : nil
    }

    // MARK: Render

    override func renderContent(animated: Bool) {
        guard let session else { return }
        let next = RelayAdminSessionDetailViewState(
            session: session,
            auditEntries: admin.activity.entries,
            activityHasLoaded: admin.activity.hasLoaded,
            activityFailed: admin.activity.state.failure != nil,
            pendingMutations: admin.sessions.pendingMutations,
            now: Date()
        )
        guard next != detailState else { return }
        detailState = next
        setScreenTitle(next.clientLabel)
        largeTitle.subtitle = next.ipSubtitle
        renderDetails(next, animated: animated)
        renderActivity(next, animated: animated)
        recentNote.isHidden = next.recentSignInNote == nil
        if let note = next.recentSignInNote { recentNote.text = note }
        signOutButton.isEnabled = next.canSignOut
        signOutButton.isLoading = next.isRevoking
        signOutButton.accessibilityHint = next.isRecentlySignedIn ? next.recentSignInNote : "Signs out this browser session"
    }

    private func renderDetails(_ state: RelayAdminSessionDetailViewState, animated: Bool) {
        var items = state.facts.map { fact -> RCListGroupView.Item in
            let content = RCKeyValueRow.Content(label: fact.label, value: fact.value, valueIsMonospaced: fact.isMonospaced,
                                                isCopyable: fact.isCopyable)
            let row = factRowsByID[fact.id] ?? {
                let row = RCKeyValueRow(content: content)
                row.accessibilityIdentifier = "admin-session-fact-\(fact.id)"
                factRowsByID[fact.id] = row
                return row
            }()
            if row.content != content { row.configure(content, animated: animated) }
            return RCListGroupView.Item(id: fact.id, view: row)
        }
        // The raw string, wrapped in full: it is what the owner compares
        // against a browser they recognize.
        let agent = RCKeyValueRow.Content(label: "User agent", value: state.userAgent, valueIsMonospaced: true,
                                          isCopyable: state.hasUserAgent, wrapsValue: true)
        if userAgentRow.content != agent { userAgentRow.configure(agent, animated: animated) }
        items.append(RCListGroupView.Item(id: "user-agent", view: userAgentRow))
        if detailsSection.group.isTargetPlaceholder || detailsSection.group.targetItemIDs != items.map(\.id) {
            detailsSection.setItems(items, animated: animated)
        }
    }

    private func renderActivity(_ state: RelayAdminSessionDetailViewState, animated: Bool) {
        if state.isActivityLoading {
            activitySection.isHidden = false
            if !activitySection.group.isTargetPlaceholder { activitySection.showPlaceholder(rows: 2, animated: false) }
            return
        }
        activitySection.isHidden = state.recentActivity.isEmpty
        guard !state.recentActivity.isEmpty else { return }
        let items = state.recentActivity.map { entry -> RCListGroupView.Item in
            let content = RCListRow.Content(
                title: entry.title,
                detail: entry.detail,
                glyph: entry.glyph,
                tileTone: RelayAdminActivityPresentation.tileTone(for: entry.tone),
                trailing: .captionAndChevron(entry.relativeTime)
            )
            let row = activityRowsByID[entry.id] ?? {
                let entryID = entry.id
                let row = RCListRow(content: content)
                row.accessibilityIdentifier = "admin-session-activity-\(entryID)"
                row.onTap = { [weak self] in self?.presentActivityDetail(entryID: entryID) }
                activityRowsByID[entryID] = row
                return row
            }()
            if row.content != content { row.configure(content, animated: animated) }
            return RCListGroupView.Item(id: String(entry.id), view: row)
        }
        let keep = Set(state.recentActivity.map(\.id))
        for id in activityRowsByID.keys where !keep.contains(id) { activityRowsByID[id] = nil }
        if activitySection.group.isTargetPlaceholder || activitySection.group.targetItemIDs != items.map(\.id) {
            activitySection.setItems(items, animated: animated)
        }
    }

    // MARK: Layout

    /// Two columns only when there is activity to put beside the details.
    override var prefersTwoColumns: Bool { !activitySection.isHidden }
    override var twoColumnMinimumWidth: CGFloat { 720 }

    override func columnItems() -> [ColumnItem] {
        let wide = isShowingTwoColumns
        var items = [ColumnItem(view: detailsSection, column: .leading)]
        if !wide, !activitySection.isHidden { items.append(ColumnItem(view: activitySection, column: .trailing)) }
        if !recentNote.isHidden { items.append(ColumnItem(view: recentNote, column: .leading, spacing: RCSpace.xl)) }
        items.append(ColumnItem(view: signOutButton, column: .leading, spacing: recentNote.isHidden ? RCSpace.xl : RCSpace.md))
        if wide { items.append(ColumnItem(view: activitySection, column: .trailing)) }
        return items
    }

    // MARK: Actions

    private func presentActivityDetail(entryID: Int64) {
        guard let entry = admin.activity.entries.first(where: { $0.id == entryID }) else { return }
        let state = RelayAdminActivityDetailState(
            entry: entry,
            sessions: admin.sessions.value ?? [],
            controllers: admin.controllers.value ?? [],
            now: Date()
        )
        let sheet = RelayAdminActivityDetailSheetController(state: state)
        sheet.prepareFittingSize(width: min(view.bounds.width, 540))
        RCSheet.present(sheet, from: self, detents: [.fitting, .large])
    }

    private func signOutSession() async {
        guard let detailState, detailState.canSignOut else { return }
        let signedOut = await perform(
            confirmation: RelayAdminSessionsViewState.signOutConfirmation(for: detailState.clientLabel),
            success: { _ in RelayAdminSessionsViewState.sessionRevokedToast }
        ) { [admin, sessionID] in
            try await admin.sessions.revoke(id: sessionID)
            return true
        } ?? false
        guard signedOut, navigationController?.topViewController === self else { return }
        environment.router.pop()
    }
}
