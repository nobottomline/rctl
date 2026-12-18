import RctlClient
import UIKit

/// Enrollment section: active tokens, token history, revocation, history cleanup
/// and entry to device pairing.
@MainActor
final class RelayAdminEnrollmentViewController: AdminSectionViewController {
    private let segmentControl = EnrollmentSegmentedControl(segments: [
        .init(title: "Active 0", accessibilityIdentifier: "admin-enrollment-segment-active"),
        .init(title: "History 0", accessibilityIdentifier: "admin-enrollment-segment-history"),
    ])
    private let listSection = RCSection(title: "Active")
    private let segmentEmptyView = RCEmptyStateView(icon: .keyRound, title: "", message: "")
    private lazy var pairButton: RCButton = {
        let button = RCButton(title: "Pair device", icon: .plus, variant: .primary, size: .small)
        button.accessibilityIdentifier = "admin-enrollment-pair"
        button.onTap = { [weak self] in self?.openPairDevice() }
        return button
    }()
    private lazy var clearHistoryButton: RCButton = {
        let button = RCButton(title: "Clear history", icon: .trash2, variant: .destructiveSoft, size: .small)
        button.accessibilityIdentifier = "admin-enrollment-clear-history"
        button.onTap = { [weak self] in self?.confirmClearHistory() }
        return button
    }()

    private(set) var selectedSegment: RelayAdminEnrollmentSegment = .active
    private var hasResolvedInitialSegment = false
    private var lastRenderedSegment: RelayAdminEnrollmentSegment = .active
    private var renderedState: RelayAdminEnrollmentSectionState?
    private var rowViews: [String: RCListRow] = [:]
    private var rowActionButtons: [String: RCIconButton] = [:]
    private var rowStatesByID: [String: RelayAdminEnrollmentRowState] = [:]

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(
            environment: environment,
            route: .relayAdminSection(.enrollment),
            section: .enrollment,
            title: RelayAdminSection.enrollment.title,
            presentation: presentation
        )
        largeTitle.subtitle = "Loading tokens…"
        segmentControl.accessibilityIdentifier = "admin-enrollment-segments"
        segmentControl.onChange = { [weak self] index in
            guard let self, let segment = RelayAdminEnrollmentSegment(rawValue: index) else { return }
            self.selectSegment(segment, animated: true)
        }
        listSection.footnoteLabel.accessibilityIdentifier = "admin-enrollment-footnote"
        listSection.onHeightChange = { [weak self] _ in
            self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0)
        }
        segmentEmptyView.isHidden = true
        segmentEmptyView.accessibilityIdentifier = "admin-enrollment-segment-empty"
        [segmentControl, listSection, segmentEmptyView].forEach(contentView.addSubview)
        updateCompactButtonIcons()
    }

    override var observedStores: [any RelayAdminStoring] { [admin.enrollment, admin.overview] }
    override var pollingStores: [any RelayAdminStoring] { [admin.enrollment] }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Retention duration and package availability live on the overview status.
        Task { await admin.overview.refreshIfStale(maxAge: 60) }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            updateCompactButtonIcons()
            view.setNeedsLayout()
        }
    }

    override func topBarActions() -> [UIView] {
        [pairButton]
    }

    override func contentPhase() -> AdminContentPhase {
        .from(admin.enrollment.state, empty: AdminEmptyState(
            glyph: .keyRound,
            title: "No tokens yet",
            message: "Create one to pair a device."
        )) { $0.isEmpty }
    }

    override func staleResourceDate() -> Date? {
        admin.enrollment.state.failure != nil ? admin.enrollment.loadedAt : nil
    }

    override func refreshContent() async {
        let enrollmentTask = Task { @MainActor in await self.admin.enrollment.refresh() }
        let overviewTask = Task { @MainActor in await self.admin.overview.refresh() }
        await enrollmentTask.value
        await overviewTask.value
    }

    func selectSegment(_ segment: RelayAdminEnrollmentSegment, animated: Bool) {
        guard segment != selectedSegment else { return }
        hasResolvedInitialSegment = true
        selectedSegment = segment
        segmentControl.setSelectedIndex(segment.rawValue, animated: animated)
        renderContent(animated: animated)
        setNeedsContentLayout(animated: animated)
    }

    override func renderContent(animated: Bool) {
        let enrollments = admin.enrollment.value
        if let enrollments {
            if enrollments.isEmpty {
                hasResolvedInitialSegment = false
                selectedSegment = .active
            } else if !hasResolvedInitialSegment {
                hasResolvedInitialSegment = true
                selectedSegment = RelayAdminEnrollmentSectionState.initialSegment(for: enrollments)
            }
        }

        let next = RelayAdminEnrollmentSectionState(
            enrollments: enrollments,
            hasFailure: admin.enrollment.state.failure != nil,
            selectedSegment: selectedSegment,
            pendingMutations: admin.enrollment.pendingMutations,
            retentionSeconds: admin.overview.value?.historyRetentionSeconds ?? 0,
            now: Date()
        )
        let segmentChanged = next.selectedSegment != lastRenderedSegment
        guard next != renderedState else { return }
        renderedState = next
        lastRenderedSegment = next.selectedSegment

        largeTitle.subtitle = next.subtitle
        segmentControl.updateSegments([
            .init(title: next.segmentTitles[0], accessibilityIdentifier: "admin-enrollment-segment-active"),
            .init(title: next.segmentTitles[1], accessibilityIdentifier: "admin-enrollment-segment-history"),
        ])
        segmentControl.setSelectedIndex(next.selectedSegment.rawValue, animated: animated && segmentChanged)

        rowStatesByID = Dictionary(uniqueKeysWithValues: next.rows.map { ($0.id, $0) })

        if let empty = next.segmentEmpty {
            listSection.isHidden = true
            listSection.accessibilityElementsHidden = true
            segmentEmptyView.isHidden = false
            segmentEmptyView.accessibilityElementsHidden = false
            segmentEmptyView.update(title: empty.title, message: empty.message)
        } else {
            segmentEmptyView.isHidden = true
            segmentEmptyView.accessibilityElementsHidden = true
            listSection.isHidden = false
            listSection.accessibilityElementsHidden = false
            listSection.title = next.sectionTitle
            clearHistoryButton.setLoading(next.isClearingHistory, animated: animated)
            clearHistoryButton.isEnabled = !next.isClearingHistory
            listSection.accessoryView = next.showsClearHistory ? clearHistoryButton : nil
            listSection.setFootnote(next.historyFootnote, animated: animated)

            let items = next.rows.map { rowState -> RCListGroupView.Item in
                let row = reusableRow(for: rowState, animated: animated)
                return RCListGroupView.Item(id: rowState.id, view: row)
            }
            let keep = Set(next.rows.map(\.id))
            for id in rowViews.keys where !keep.contains(id) {
                rowViews[id] = nil
                rowActionButtons[id] = nil
            }
            let transition: RCListGroupView.Transition = !animated ? .none : (segmentChanged ? .replace : .rows)
            if listSection.group.isTargetPlaceholder || listSection.group.targetItemIDs != items.map(\.id) {
                listSection.setItems(items, transition: transition)
            }
        }
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let segmentHeight = segmentControl.sizeThatFits(fit).height
        let bodyHeight: CGFloat
        if !segmentEmptyView.isHidden {
            bodyHeight = max(segmentEmptyView.sizeThatFits(fit).height, 180)
        } else {
            bodyHeight = listSection.sizeThatFits(fit).height
        }
        return segmentHeight + RCSpace.lg + bodyHeight
    }

    override func layoutContent(width: CGFloat) {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let segmentHeight = segmentControl.sizeThatFits(fit).height
        segmentControl.frame = CGRect(x: 0, y: 0, width: width, height: segmentHeight)
        let bodyY = segmentControl.frame.maxY + RCSpace.lg
        if !segmentEmptyView.isHidden {
            let emptyHeight = max(segmentEmptyView.sizeThatFits(fit).height, 180)
            segmentEmptyView.frame = CGRect(x: 0, y: bodyY, width: width, height: emptyHeight)
        } else {
            let sectionHeight = listSection.sizeThatFits(fit).height
            listSection.frame = CGRect(x: 0, y: bodyY, width: width, height: sectionHeight)
            listSection.layoutIfNeeded()
        }
    }

    // MARK: Rows

    private func reusableRow(for rowState: RelayAdminEnrollmentRowState, animated: Bool) -> RCListRow {
        let content = RCListRow.Content(
            title: rowState.title,
            detail: rowState.detail,
            glyph: .keyRound,
            tileTone: rowState.isActive ? .accent : .neutral,
            trailing: .badge(text: rowState.statusText, tone: Self.badgeTone(rowState.badgeTone), busy: rowState.isBusy)
        )
        let id = rowState.id
        let row: RCListRow
        let moreButton: RCIconButton
        if let existing = rowViews[id], let existingButton = rowActionButtons[id] {
            row = existing
            moreButton = existingButton
            if row.content != content { row.configure(content, animated: animated) }
        } else {
            row = RCListRow(content: content)
            moreButton = RCIconButton(
                icon: .ellipsis,
                variant: .ghost,
                diameter: 32,
                iconSize: 16,
                accessibilityLabel: "Actions for \(rowState.title)"
            )
            moreButton.accessibilityIdentifier = "admin-enrollment-actions-\(id)"
            moreButton.onTap = { [weak self, weak moreButton] in
                guard let self, let moreButton else { return }
                self.presentActions(for: id, from: moreButton)
            }
            row.trailingView = moreButton
            row.onTap = { [weak self, weak moreButton] in
                guard let self, let anchor = moreButton else { return }
                self.presentActions(for: id, from: anchor)
            }
            let contextMenu = RCContextMenuInteraction { [weak self] in
                self?.menuSections(for: id)
            }
            contextMenu.attach(to: row)
            rowViews[id] = row
            rowActionButtons[id] = moreButton
        }
        moreButton.isEnabled = !rowState.isBusy
        moreButton.accessibilityLabel = "Actions for \(rowState.title)"
        row.accessibilityIdentifier = "admin-enrollment-\(id)"
        row.accessibilityHintText = rowState.isActive ? "Opens token actions" : "Opens history actions"
        row.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: rowState.actionTitle) { [weak self] _ in
                self?.triggerRowAction(for: id)
                return true
            },
        ]
        return row
    }

    private func menuSections(for id: String) -> [RCMenuSection]? {
        guard let rowState = rowStatesByID[id] else { return nil }
        let item: RCMenuItem
        if rowState.isActive {
            item = RCMenuItem("Revoke token", icon: .circleX, role: .destructive, isEnabled: !rowState.isBusy) { [weak self] in
                self?.confirmRevoke(id: id)
            }
        } else {
            item = RCMenuItem("Delete from history", icon: .trash2, role: .destructive, isEnabled: !rowState.isBusy) { [weak self] in
                self?.deleteHistoryToken(id: id)
            }
        }
        return [RCMenuSection(items: [item])]
    }

    private func presentActions(for id: String, from anchor: UIView) {
        guard let sections = menuSections(for: id) else { return }
        RCMenu.present(sections, from: anchor, alignment: .trailing)
    }

    private func triggerRowAction(for id: String) {
        guard let rowState = rowStatesByID[id], !rowState.isBusy else { return }
        if rowState.isActive {
            confirmRevoke(id: id)
        } else {
            deleteHistoryToken(id: id)
        }
    }

    // MARK: Actions

    func openPairDevice() {
        let controller = RelayAdminEnrollmentPairViewController(environment: environment)
        let navigation = environment.router.navigationController ?? navigationController
        navigation?.pushViewController(controller, animated: true)
    }

    private func confirmRevoke(id: String) {
        guard let rowState = rowStatesByID[id], let confirmation = rowState.revokeConfirmation else { return }
        Task {
            await perform(
                confirmation: AdminConfirmation(
                    title: confirmation.title,
                    message: confirmation.message,
                    actionTitle: confirmation.actionTitle,
                    glyph: .circleX,
                    isDestructive: true
                ),
                success: { _ in AdminToast(title: "Token revoked") }
            ) {
                try await self.admin.enrollment.revoke(id: id)
            }
        }
    }

    private func deleteHistoryToken(id: String) {
        Task {
            do {
                try await admin.enrollment.delete(id: id)
                RCHaptics.play(.success)
                showToast(AdminToast(title: "Token removed from history"))
            } catch {
                let failure = RelayAdminFailure(error)
                guard !failure.isSilent else { return }
                RCHaptics.play(.error)
                showToast(AdminToast(title: "Could not delete token", message: failure.message, tone: .error))
                if failure.code == "enrollment_active" {
                    await admin.enrollment.refresh()
                }
            }
        }
    }

    private func confirmClearHistory() {
        guard let confirmation = renderedState?.clearHistoryConfirmation else { return }
        Task {
            await perform(
                confirmation: AdminConfirmation(
                    title: confirmation.title,
                    message: confirmation.message,
                    actionTitle: confirmation.actionTitle,
                    glyph: .trash2,
                    isDestructive: true
                ),
                success: { deleted in
                    AdminToast(title: RelayAdminEnrollmentSectionState.clearedToast(deletedCount: deleted))
                }
            ) {
                try await self.admin.enrollment.clearHistory()
            }
        }
    }

    private func updateCompactButtonIcons() {
        // Drop icons on compact bar/header buttons at accessibility sizes so titles stay on one line without clipping.
        let compact = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        pairButton.icon = compact ? nil : .plus
        clearHistoryButton.icon = compact ? nil : .trash2
    }

    private static func badgeTone(_ tone: RelayAdminEnrollmentBadgeTone) -> RCStatusBadge.Tone {
        switch tone {
        case .success: .success
        case .danger: .danger
        case .neutral: .neutral
        }
    }
}
