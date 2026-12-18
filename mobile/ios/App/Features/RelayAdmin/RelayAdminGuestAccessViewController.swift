import RctlClient
import UIKit

/// Temporary browser access: one-time links that let a guest use one device.
/// Available and ended grants in two segments, row actions (change
/// permissions, revoke, delete from history), Create link and Revoke all.
/// Creating and changing permissions are pushed forms; the invitation is a
/// pushed secret screen presented from here, never a route.
@MainActor
final class RelayAdminGuestAccessViewController: AdminSectionViewController {
    private let introLabel = RCLabel(RelayAdminGuestCopy.intro, style: .callout, color: RCColor.textSecondary, lines: 0)
    private let deviceNote = RCCallout(text: "", icon: .tablet, tone: .neutral)
    // Titles stay static until the segmented control can retitle in place;
    // then they become `RelayAdminGuestListState.segmentTitle` ("Available 2").
    private let segmented = RCSegmentedControl(items: [RCSegmentedControl.Item(title: "Available"), RCSegmentedControl.Item(title: "Ended")])
    private let listGroup = RCListGroupView()
    private let segmentEmptyLabel = RCLabel(style: .callout, color: RCColor.textTertiary, lines: 0, alignment: .center)
    private let footnoteLabel = RCLabel(RelayAdminGuestCopy.endedFootnote, style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let emptyCreateButton = RCButton(title: "Create link", icon: .plus, variant: .accent, size: .medium)
    private lazy var emptyView = RCEmptyStateView(icon: .link, title: RelayAdminGuestCopy.emptyTitle,
                                                  message: RelayAdminGuestCopy.emptyMessage, actions: [emptyCreateButton])
    private let createButton = RCButton(title: "Create link", icon: .plus, variant: .accent, size: .small)
    private let moreButton = RCIconButton(icon: .ellipsis, variant: .plain, accessibilityLabel: "More guest access actions")
    private var rows: [String: RelayAdminGuestGrantRow] = [:]
    private(set) var segment: RelayAdminGuestListState.Segment = .available
    private var didChooseInitialSegment = false
    private(set) var listState: RelayAdminGuestListState?
#if DEBUG
    private var debugHook = DebugLaunch.argument("rctl-admin-guests")
#endif

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(environment: environment, route: .relayAdminSection(.guests), section: .guests,
                   title: RelayAdminSection.guests.title, presentation: presentation)
        introLabel.accessibilityIdentifier = "guest-intro"
        deviceNote.accessibilityIdentifier = "guest-no-device"
        deviceNote.isHidden = true
        listGroup.separatorInset = RCListRow.insets.left + RCListRow.tileSide + RCSpace.md
        listGroup.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        segmentEmptyLabel.accessibilityIdentifier = "guest-segment-empty"
        segmentEmptyLabel.isHidden = true
        footnoteLabel.isHidden = true
        emptyCreateButton.accessibilityIdentifier = "guest-empty-create"
        emptyCreateButton.onTap = { [weak self] in self?.openCreate() }
        emptyView.accessibilityIdentifier = "guest-empty"
        emptyView.isHidden = true
        createButton.accessibilityIdentifier = "guest-create"
        createButton.onTap = { [weak self] in self?.openCreate() }
        moreButton.accessibilityIdentifier = "guest-more"
        RCMenu.attach(to: moreButton, alignment: .trailing) { [weak self] in self?.moreMenu() ?? [] }
        configureSegmented()
        [introLabel, deviceNote, segmented, listGroup, segmentEmptyLabel, footnoteLabel, emptyView].forEach(contentView.addSubview)
    }

    /// Devices decide whether a link can be created, so they load alongside.
    override var observedStores: [any RelayAdminStoring] { [admin.guests, admin.devices] }

    override func contentPhase() -> AdminContentPhase {
        // Empty is drawn inside the content so the intro and Create stay visible.
        .from(admin.guests.state)
    }

    override func staleResourceDate() -> Date? {
        admin.guests.state.failure != nil ? admin.guests.loadedAt : nil
    }

    override func topBarActions() -> [UIView] { [moreButton, createButton] }

    // MARK: Render

    override func renderContent(animated: Bool) {
        guard let grants = admin.guests.value else { return }
        let devices = admin.devices.value
        let state = RelayAdminGuestListState(grants: grants, eligibleDevices: devices == nil ? nil : admin.guests.eligibleDevices.count,
                                             devicesFailed: devices == nil && admin.devices.state.failure != nil, now: Date())
        listState = state
        if !didChooseInitialSegment {
            didChooseInitialSegment = true
            segment = state.initialSegment
        }
        if largeTitle.subtitle != state.subtitle {
            largeTitle.subtitle = state.subtitle
            view.setNeedsLayout()
        }
        createButton.isEnabled = state.canCreate
        createButton.accessibilityHint = state.canCreate ? "Opens a form for a one-time link." : state.createNote
        emptyCreateButton.isEnabled = state.canCreate
        deviceNote.text = state.createNote ?? ""
        deviceNote.isHidden = state.createNote == nil

        if segmented.selectedIndex != segment.rawValue { segmented.setSelectedIndex(segment.rawValue, animated: false) }
        segmented.accessibilityValue = "\(state.available.count) available, \(state.ended.count) ended"
        segmented.isHidden = state.isEmpty
        emptyView.isHidden = !state.isEmpty

        let grantsByID = Dictionary(grants.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = state.rows(for: segment)
        let items = shown.map { model -> RCListGroupView.Item in
            let row = rows[model.id] ?? makeRow(id: model.id)
            let busy = admin.guests.isPending("revoke:\(model.id)") || admin.guests.isPending("delete:\(model.id)")
                || (model.isLive && admin.guests.isPending("revoke-all"))
            row.configure(model, busy: busy, animated: animated)
            if let grant = grantsByID[model.id] { row.accessibilityCustomActions = customActions(for: grant) }
            return RCListGroupView.Item(id: model.id, view: row)
        }
        let keep = Set(shown.map(\.id))
        for id in rows.keys where !keep.contains(id) && grantsByID[id] == nil { rows[id] = nil }
        if listGroup.isTargetPlaceholder || listGroup.targetItemIDs != items.map(\.id) {
            listGroup.setItems(items, transition: animated ? .rows : .none)
        }
        listGroup.isHidden = shown.isEmpty
        segmentEmptyLabel.text = segment == .available ? RelayAdminGuestCopy.emptyAvailable : RelayAdminGuestCopy.emptyEnded
        segmentEmptyLabel.isHidden = !shown.isEmpty || state.isEmpty
        footnoteLabel.isHidden = segment != .ended || shown.isEmpty
#if DEBUG
        runDebugHookIfNeeded(state: state, grants: grants)
#endif
    }

    private func makeRow(id: String) -> RelayAdminGuestGrantRow {
        let row = RelayAdminGuestGrantRow()
        row.accessibilityIdentifier = "admin-guest-\(id)"
        row.onTap = { [weak self, weak row] in
            guard let self, let row, let grant = self.grant(id) else { return }
            self.presentActions(for: grant, from: row)
        }
        rows[id] = row
        return row
    }

    private func grant(_ id: String) -> RelayAdminGuestGrant? {
        admin.guests.value?.first { $0.id == id }
    }

    // MARK: Segments

    private func configureSegmented() {
        segmented.accessibilityIdentifier = "guest-segment"
        segmented.onChange = { [weak self] index in
            guard let self, let next = RelayAdminGuestListState.Segment(rawValue: index), next != self.segment else { return }
            self.segment = next
            self.renderer.setNeedsRender()
        }
    }

    // MARK: Layout

    private struct Layout {
        var intro: CGRect
        var note: CGRect
        var segmented: CGRect
        var list: CGRect
        var segmentEmpty: CGRect
        var footnote: CGRect
        var empty: CGRect
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        func height(_ view: UIView) -> CGFloat { ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) }
        var y: CGFloat = 0
        let intro = CGRect(x: 0, y: y, width: width, height: height(introLabel))
        y = intro.maxY + RCSpace.lg
        var note = CGRect(x: 0, y: y, width: width, height: 0)
        if !deviceNote.isHidden {
            note.size.height = height(deviceNote)
            y = note.maxY + RCSpace.lg
        }
        y += RCSpace.xs
        var segmentedFrame = CGRect(x: 0, y: y, width: width, height: 0)
        var list = CGRect(x: 0, y: y, width: width, height: 0)
        var segmentEmpty = CGRect(x: 0, y: y, width: width, height: 0)
        var footnote = CGRect(x: 0, y: y, width: width, height: 0)
        var empty = CGRect(x: 0, y: y, width: width, height: 0)
        if !emptyView.isHidden {
            empty.size.height = max(height(emptyView), 220)
            y = empty.maxY
        } else {
            segmentedFrame.size.height = max(RCLayout.minimumHitTarget, height(segmented))
            y = segmentedFrame.maxY + RCSpace.lg
            list.origin.y = y
            segmentEmpty.origin.y = y
            if !listGroup.isHidden {
                list.size.height = height(listGroup)
                y = list.maxY
            }
            if !segmentEmptyLabel.isHidden {
                segmentEmpty.size.height = height(segmentEmptyLabel) + RCSpace.xxl * 2
                y = segmentEmpty.maxY
            }
            if !footnoteLabel.isHidden {
                footnote = CGRect(x: 6, y: y + RCSpace.sm + 2, width: max(0, width - 12),
                                  height: ceil(footnoteLabel.sizeThatFits(CGSize(width: max(0, width - 12), height: .greatestFiniteMagnitude)).height))
                y = footnote.maxY
            }
        }
        return Layout(intro: intro, note: note, segmented: segmentedFrame, list: list, segmentEmpty: segmentEmpty,
                      footnote: footnote, empty: empty, height: y)
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        makeLayout(width: width).height
    }

    override func layoutContent(width: CGFloat) {
        let layout = makeLayout(width: width)
        introLabel.frame = layout.intro
        deviceNote.frame = layout.note
        segmented.frame = layout.segmented
        listGroup.frame = layout.list
        listGroup.layoutIfNeeded()
        segmentEmptyLabel.frame = layout.segmentEmpty
        footnoteLabel.frame = layout.footnote
        emptyView.frame = layout.empty
    }

    // MARK: Actions

    private func moreMenu() -> [RCMenuSection] {
        let canRevokeAll = listState?.canRevokeAll ?? false
        return [RCMenuSection(items: [
            RCMenuItem("Revoke all guest access", subtitle: canRevokeAll ? "Closes every connection and invitation" : "No available access",
                       icon: .octagonX, role: .destructive, isEnabled: canRevokeAll) { [weak self] in self?.revokeAll() },
        ])]
    }

    private func presentActions(for grant: RelayAdminGuestGrant, from row: UIView) {
        let items = RelayAdminGuestAction.available(for: grant).map { action in
            RCMenuItem(action.title, icon: Self.glyph(for: action), role: action.isDestructive ? .destructive : .normal) { [weak self] in
                self?.run(action, on: grant.id)
            }
        }
        RCMenu.present([RCMenuSection(title: RelayAdminGuestListState.title(of: grant), items: items)], from: row, alignment: .trailing)
    }

    private func customActions(for grant: RelayAdminGuestGrant) -> [UIAccessibilityCustomAction] {
        let id = grant.id
        return RelayAdminGuestAction.available(for: grant).map { action in
            UIAccessibilityCustomAction(name: action.title) { [weak self] _ in
                self?.run(action, on: id)
                return true
            }
        }
    }

    private static func glyph(for action: RelayAdminGuestAction) -> RCIconGlyph {
        switch action {
        case .changePermissions: .slidersHorizontal
        case .revoke: .octagonX
        case .delete: .trash2
        }
    }

    /// Looks the grant up again, so an action chosen from a stale menu uses the latest record.
    private func run(_ action: RelayAdminGuestAction, on id: String) {
        guard let grant = grant(id) else { return }
        switch action {
        case .changePermissions: openEdit(grant)
        case .revoke: revoke(grant)
        case .delete: delete(grant)
        }
    }

    func openCreate() {
        guard listState?.canCreate == true else { return }
        navigationController?.pushViewController(RelayAdminGuestCreateViewController(environment: environment), animated: true)
    }

    func openEdit(_ grant: RelayAdminGuestGrant) {
        guard grant.status.isLive else { return }
        navigationController?.pushViewController(RelayAdminGuestEditViewController(environment: environment, grant: grant), animated: true)
    }

    private func revoke(_ grant: RelayAdminGuestGrant) {
        let copy = RelayAdminGuestConfirmationCopy.revoke(grant)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.perform(
                confirmation: AdminConfirmation(title: copy.title, message: copy.message, actionTitle: copy.action, glyph: .octagonX),
                success: { RelayAdminGuestFeedback.revoked(grant, result: $0).adminToast }
            ) { try await self.admin.guests.revoke(id: grant.id) }
        }
    }

    private func revokeAll() {
        let copy = RelayAdminGuestConfirmationCopy.revokeAll
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.perform(
                confirmation: AdminConfirmation(title: copy.title, message: copy.message, actionTitle: copy.action, glyph: .octagonX),
                success: { RelayAdminGuestFeedback.revokedAll($0).adminToast }
            ) { try await self.admin.guests.revokeAll() }
        }
    }

    private func delete(_ grant: RelayAdminGuestGrant) {
        let copy = RelayAdminGuestConfirmationCopy.delete(grant)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.perform(
                confirmation: AdminConfirmation(title: copy.title, message: copy.message, actionTitle: copy.action, glyph: .trash2),
                success: { _ in RelayAdminGuestFeedback.deleted(grant).adminToast }
            ) { try await self.admin.guests.delete(id: grant.id) }
        }
    }

    // MARK: Debug

#if DEBUG
    /// `--rctl-admin-guests=create|search|edit|conflict|invitation|qr|ended|revoke` opens a screen or
    /// state for screenshots once the demo relay has loaded.
    private func runDebugHookIfNeeded(state: RelayAdminGuestListState, grants: [RelayAdminGuestGrant]) {
        guard let hook = debugHook, view.window != nil, admin.devices.value != nil else { return }
        debugHook = nil
        let live = grants.first { $0.status.isLive && $0.connections > 0 } ?? grants.first(where: \.status.isLive)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch hook {
                case "create":
                    self.openCreate()
                case "search":
                    let form = RelayAdminGuestCreateViewController(environment: self.environment)
                    self.navigationController?.pushViewController(form, animated: false)
                    form.applyDebugState(label: nil, query: "camera")
                case "edit", "conflict":
                    guard let live else { break }
                    let form = RelayAdminGuestEditViewController(environment: self.environment, grant: live)
                    self.navigationController?.pushViewController(form, animated: false)
                    if hook == "conflict" { form.debugMarkConflict() }
                case "ended":
                    self.segment = .ended
                    self.renderer.setNeedsRender()
                case "revoke":
                    if let live { self.revoke(live) }
                case "invitation", "qr":
                    Task { @MainActor [weak self] in
                        guard let self, let device = self.admin.guests.eligibleDevices.first else { return }
                        let request = RelayAdminGuestCreateRules.request(device: device.id, label: "Support visit for the hallway iPad",
                                                                         permissions: ["screen.view", "input.touch"], lifetime: 3_600, allowDirect: false)
                        guard let invitation = try? await self.admin.guests.create(request) else { return }
                        let screen = RelayAdminGuestInvitationViewController(environment: self.environment, invitation: invitation,
                                                                             label: request.label, device: device.name)
                        self.navigationController?.pushViewController(screen, animated: false)
                        if hook == "qr" {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { screen.showQRCode() } }
                        }
                    }
                default:
                    break
                }
            }
        }
    }
#endif
}

extension RelayAdminGuestFeedback {
    var adminToast: AdminToast {
        AdminToast(title: title, message: message, tone: tone.toastTone)
    }
}
