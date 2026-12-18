import RctlClient
import UIKit

/// Relay audit activity feed backed by `RCCollectionList` with paging
/// (`before_id`), pull to refresh, local search and `RCMenu` filters, row
/// long-press actor filtering, and the event detail sheet.
@MainActor
final class RelayAdminActivityViewController: AdminSectionViewController {
    private lazy var collectionList: RCCollectionList<RelayAdminActivityViewState.Row> = {
        RCCollectionList { row in
            RCListRow.Content(
                title: row.label,
                detail: row.detailLine,
                detailAccessory: row.detailAccessory,
                glyph: row.glyph,
                tileTone: RelayAdminActivityPresentation.tileTone(for: row.tone),
                trailing: .chevron
            )
        }
    }()

    private let headerView = RelayAdminActivityHeaderView()
    private var activityRefreshControl: RCRefreshControl?

    private lazy var failureRetryButton: RCButton = {
        let button = RCButton(title: "Try again", icon: .refreshCw, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "admin-retry"
        button.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.refreshContent() }
        }
        return button
    }()

    private lazy var failureEmptyView = RCEmptyStateView(
        icon: .circleAlert,
        title: "Could not load activity",
        message: "",
        actions: [failureRetryButton]
    )

    private lazy var clearFiltersEmptyButton: RCButton = {
        let button = RCButton(title: "Clear filters", icon: .x, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "admin-activity-empty-clear"
        button.onTap = { [weak self] in self?.clearFilters() }
        return button
    }()

    private lazy var loadOlderEmptyButton: RCButton = {
        let button = RCButton(title: "Load older events", icon: .history, variant: .primary, size: .medium)
        button.accessibilityIdentifier = "admin-activity-empty-load-more"
        button.onTap = { [weak self] in self?.loadMore() }
        return button
    }()

    private lazy var feedEmptyView = RCEmptyStateView(
        icon: .history,
        title: "No activity recorded yet.",
        message: "Administrative actions and connections appear here."
    )

    private var filter = RelayAdminActivityFilter()
    private var viewState: RelayAdminActivityViewState?
    private var appliedBaseTopInset: CGFloat = 0
    private var hasAppliedInitialInset = false
    private var keyboardOverlap: CGFloat = 0
    private var announcedLoadMoreFailure: String?
    private var isActivityViewReady = false

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(
            environment: environment,
            route: .relayAdminSection(.activity),
            section: .activity,
            title: RelayAdminSection.activity.title,
            presentation: presentation
        )
    }

    /// Sessions and controllers refine actor labels and live status.
    override var observedStores: [any RelayAdminStoring] { [admin.activity, admin.controllers, admin.sessions] }

    override func contentPhase() -> AdminContentPhase { .content }

    override func staleResourceDate() -> Date? { nil }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()

        // Activity scrolls in `RCCollectionList` directly instead of the base
        // `AdminScrollView` so large audit feeds recycle cells smoothly.
        scrollView.isHidden = true
        scrollView.isUserInteractionEnabled = false
        scrollView.accessibilityElementsHidden = true

        collectionList.collectionView.contentInsetAdjustmentBehavior = .never
        collectionList.collectionView.accessibilityIdentifier = "admin-activity-list"
        collectionList.scrollDelegate = self
        collectionList.onSelect = { [weak self] row in
            self?.presentDetail(forRowID: row.id)
        }
        collectionList.onReachEnd = { [weak self] in
            self?.loadMore()
        }
        collectionList.onRetry = { [weak self] in
            self?.loadMore()
        }
        // The long-press filter, for VoiceOver.
        collectionList.accessibilityActionsProvider = { [weak self] row in
            guard row.canFilterByActor, let key = row.actorKey, let label = row.actorLabel else { return [] }
            return [UIAccessibilityCustomAction(name: "Filter by \(label)") { [weak self] _ in
                self?.updateFilter { $0.actorKey = key }
                return self != nil
            }]
        }
        activityRefreshControl = collectionList.attachRefreshControl { [weak self] in
            await self?.refreshContent()
        }

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleRowLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        collectionList.collectionView.addGestureRecognizer(longPress)

        collectionList.collectionView.addSubview(headerView)
        view.insertSubview(collectionList, belowSubview: topBar)

        wireHeaderControls()
        observeKeyboard()
        isActivityViewReady = true
        renderContent(animated: false)
        if view.bounds.width > 0 {
            layoutActivityViews()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if headerView.searchField.isFirstResponder {
            _ = headerView.searchField.resignFirstResponder()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    private func wireHeaderControls() {
        headerView.staleNotice.setAction(title: "Refresh") { [weak self] in
            guard let self else { return }
            Task { await self.refreshContent() }
        }
        headerView.searchField.onChange = { [weak self] text in
            self?.updateFilter { $0.query = text }
        }
        RCMenu.attach(to: headerView.eventChip, alignment: .leading) { [weak self] in
            self?.eventMenuSections() ?? []
        }
        RCMenu.attach(to: headerView.actorChip, alignment: .leading) { [weak self] in
            self?.actorMenuSections() ?? []
        }
        RCMenu.attach(to: headerView.timeChip, alignment: .leading) { [weak self] in
            self?.timeMenuSections() ?? []
        }
        headerView.clearChip.addTapAction { [weak self] in
            self?.clearFilters()
        }
        headerView.loadOlderButton.onTap = { [weak self] in
            self?.loadMore()
        }
    }

    private func observeKeyboard() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardFrameWillChange(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil
        )
    }

    @objc private func keyboardFrameWillChange(_ notification: Notification) {
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let window = view.window else { return }
        // The frame is in screen coordinates; only a keyboard docked to the
        // bottom edge covers rows (a floating or split iPad keyboard does not).
        let local = view.convert(endFrame, from: window.screen.coordinateSpace)
        let docked = local.intersects(view.bounds) && local.maxY >= view.bounds.maxY - 1
        let overlap = docked ? max(0, view.bounds.maxY - local.minY - view.safeAreaInsets.bottom) : 0
        guard abs(overlap - keyboardOverlap) > 0.5 else { return }
        keyboardOverlap = overlap
        layoutActivityViews()
    }

    // MARK: Render

    override func renderContent(animated: Bool) {
        guard isActivityViewReady else { return }

        guard let feed = admin.activity.value else {
            viewState = nil
            headerView.staleNotice.isHidden = true
            headerView.loadOlderButton.isHidden = true
            headerView.clearChip.isHidden = true
            headerView.setFiltersEnabled(false)

            if let failure = admin.activity.state.failure {
                headerView.statusLabel.text = nil
                failureEmptyView.update(title: "Could not load activity", message: failure.message)
                failureEmptyView.accessibilityHint = failure.accessibilityHint
                collectionList.emptyStateView = failureEmptyView
                collectionList.footerState = .end
                collectionList.apply(items: [], animated: false)
            } else {
                headerView.statusLabel.text = "Loading activity…"
                collectionList.emptyStateView = nil
                collectionList.footerState = .end
                if !collectionList.isShowingSkeleton {
                    collectionList.showSkeleton(rows: 6, animated: false)
                }
            }
            if view.bounds.width > 0 { layoutActivityViews() }
            return
        }

        if admin.activity.state.failure != nil, let date = admin.activity.loadedAt {
            headerView.staleNotice.text = "Showing data from \(RelayAdminFormat.relative(Int64(date.timeIntervalSince1970), now: Date())). The latest refresh failed."
            headerView.staleNotice.isHidden = false
        } else {
            headerView.staleNotice.isHidden = true
        }

        let loadMoreFailure = admin.activity.loadMoreFailure
        if loadMoreFailure?.message != announcedLoadMoreFailure {
            announcedLoadMoreFailure = loadMoreFailure?.message
            if let loadMoreFailure { UIAccessibility.post(notification: .announcement, argument: loadMoreFailure.message) }
        }

        let next = RelayAdminActivityViewState(
            entries: feed.entries,
            hasMore: feed.hasMore,
            isLoadingMore: admin.activity.isLoadingMore,
            filter: filter,
            sessions: admin.sessions.value,
            controllers: admin.controllers.value,
            now: Date()
        )
        viewState = next

        headerView.setFiltersEnabled(true)
        headerView.eventChip.title = next.eventChipTitle
        headerView.eventChip.isFilterActive = filter.event != nil
        headerView.actorChip.title = next.actorChipTitle
        headerView.actorChip.isFilterActive = filter.actorKey != nil
        headerView.timeChip.title = next.timeChipTitle
        headerView.timeChip.isFilterActive = filter.timeRange != .all
        headerView.clearChip.isHidden = !next.filtersActive

        headerView.statusLabel.text = next.statusLine
        headerView.loadOlderButton.isHidden = !next.offersLoadOlderButton
        headerView.loadOlderButton.isLoading = next.isLoadingMore
        headerView.loadOlderButton.isEnabled = !next.isLoadingMore

        if let empty = next.emptyState {
            // No rows means no footer: a failed page explains itself here.
            let message = [empty.message, loadMoreFailure?.message].compactMap { $0 }.joined(separator: " ")
            feedEmptyView.update(title: empty.title, message: message)
            switch empty {
            case .noEvents:
                feedEmptyView.setActions([])
            case let .noMatches(_, hasMore):
                loadOlderEmptyButton.isLoading = next.isLoadingMore
                loadOlderEmptyButton.isEnabled = !next.isLoadingMore
                feedEmptyView.setActions(hasMore ? [clearFiltersEmptyButton, loadOlderEmptyButton] : [clearFiltersEmptyButton])
            }
            collectionList.emptyStateView = feedEmptyView
        } else {
            collectionList.emptyStateView = nil
        }

        if next.isLoadingMore {
            collectionList.footerState = .loading
        } else if let loadMoreFailure, next.hasMore {
            collectionList.footerState = .failed(message: loadMoreFailure.message, hint: loadMoreFailure.accessibilityHint)
        } else if next.hasMore && !next.rows.isEmpty {
            collectionList.footerState = .idle
        } else {
            collectionList.footerState = .end
        }

        collectionList.apply(items: next.rows, animated: animated)
        if view.bounds.width > 0 { layoutActivityViews() }
    }

    // MARK: Layout & scroll sync

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutActivityViews()
    }

    private func layoutActivityViews() {
        guard isActivityViewReady else { return }
        let bounds = view.bounds
        guard bounds.width > 0 else { return }
        let safe = view.safeAreaInsets
        let barHeight = topBar.preferredHeight(safeAreaTop: safe.top)

        if collectionList.frame != bounds {
            collectionList.frame = bounds
        }

        let column = RCLayout.columnInset(width: bounds.width, safeArea: safe)
        let columnWidth = max(0, bounds.width - column.left - column.right)
        let headerHeight = ceil(headerView.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
        let headerFrame = CGRect(x: column.left, y: -headerHeight, width: columnWidth, height: headerHeight)
        headerView.chipStripBleed = (column.left, column.right)
        if headerView.frame != headerFrame {
            headerView.frame = headerFrame
            headerView.layoutIfNeeded()
        }

        let desiredBaseTop = barHeight + headerHeight
        let bottomInset = safe.bottom + RCSpace.xxxl + keyboardOverlap
        if !hasAppliedInitialInset || abs(desiredBaseTop - appliedBaseTopInset) > 0.5 {
            let collectionView = collectionList.collectionView
            let wasAtTop = !hasAppliedInitialInset || collectionView.contentOffset.y <= -appliedBaseTopInset + 2
            let delta = desiredBaseTop - appliedBaseTopInset
            appliedBaseTopInset = desiredBaseTop
            hasAppliedInitialInset = true
            var inset = collectionView.contentInset
            inset.top += delta
            inset.bottom = bottomInset
            collectionView.contentInset = inset
            if wasAtTop {
                collectionView.contentOffset.y = -inset.top
            }
        } else if abs(collectionList.collectionView.contentInset.bottom - bottomInset) > 0.5 {
            collectionList.collectionView.contentInset.bottom = bottomInset
        }

        collectionList.collectionView.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: barHeight,
            left: 0,
            bottom: bottomInset,
            right: 0
        )
        if activityRefreshControl?.topOffset != barHeight {
            activityRefreshControl?.topOffset = barHeight
        }
        updateActivityTopBarProgress()
    }

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === collectionList.collectionView else { return }
        updateActivityTopBarProgress()
    }

    override func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        // `RCCollectionList` forwards drag release to `activityRefreshControl` directly.
    }

    private func updateActivityTopBarProgress() {
        let collectionView = collectionList.collectionView
        let progress = headerView.largeTitle.collapseProgress(in: collectionView, topBarHeight: topBar.bounds.height)
        topBar.setScrollProgress(progress)
        // Keep the hidden base scroll view at the same scroll delta so base
        // layout passes after background polls preserve `topBar.scrollProgress`.
        let scrollDelta = max(0, collectionView.contentOffset.y + appliedBaseTopInset)
        if abs(self.scrollView.contentOffset.y - scrollDelta) > 0.5 {
            self.scrollView.contentOffset.y = scrollDelta
        }
    }

    // MARK: Filter menus

    private func eventMenuSections() -> [RCMenuSection] {
        let options = viewState?.eventOptions ?? []
        var items: [RCMenuItem] = [
            RCMenuItem("All events", isChecked: filter.event == nil) { [weak self] in
                self?.updateFilter { $0.event = nil }
            },
        ]
        items.append(contentsOf: options.map { option in
            RCMenuItem(option.label, isChecked: filter.event == option.event) { [weak self] in
                self?.updateFilter { $0.event = option.event }
            }
        })
        return [RCMenuSection(items: items)]
    }

    private func actorMenuSections() -> [RCMenuSection] {
        var sections: [RCMenuSection] = [
            RCMenuSection(items: [
                RCMenuItem("Everyone", isChecked: filter.actorKey == nil) { [weak self] in
                    self?.updateFilter { $0.actorKey = nil }
                },
            ]),
        ]
        if let admins = viewState?.adminActorOptions, !admins.isEmpty {
            sections.append(RCMenuSection(title: "Admins", items: admins.map { option in
                RCMenuItem(option.menuLabel, subtitle: option.hint, icon: .user, isChecked: filter.actorKey == option.key) { [weak self] in
                    self?.updateFilter { $0.actorKey = option.key }
                }
            }))
        }
        if let controllers = viewState?.controllerActorOptions, !controllers.isEmpty {
            sections.append(RCMenuSection(title: "Controllers", items: controllers.map { option in
                RCMenuItem(option.menuLabel, subtitle: option.hint, icon: .smartphone, isChecked: filter.actorKey == option.key) { [weak self] in
                    self?.updateFilter { $0.actorKey = option.key }
                }
            }))
        }
        if let guests = viewState?.guestActorOptions, !guests.isEmpty {
            sections.append(RCMenuSection(title: "Guests", items: guests.map { option in
                RCMenuItem(option.menuLabel, subtitle: option.hint, icon: .users, isChecked: filter.actorKey == option.key) { [weak self] in
                    self?.updateFilter { $0.actorKey = option.key }
                }
            }))
        }
        return sections
    }

    private func timeMenuSections() -> [RCMenuSection] {
        [RCMenuSection(items: RelayAdminActivityTimeRange.allCases.map { range in
            RCMenuItem(range.title, isChecked: filter.timeRange == range) { [weak self] in
                self?.updateFilter { $0.timeRange = range }
            }
        })]
    }

    private func updateFilter(_ mutate: (inout RelayAdminActivityFilter) -> Void) {
        var next = filter
        mutate(&next)
        guard next != filter else { return }
        filter = next
        renderContent(animated: true)
    }

    private func clearFilters() {
        headerView.searchField.text = ""
        filter = RelayAdminActivityFilter()
        renderContent(animated: true)
    }

    // MARK: Paging & row actions

    private func loadMore() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.admin.activity.loadMore()
        }
    }

    private func presentDetail(forRowID id: Int64) {
        guard let entry = admin.activity.entries.first(where: { $0.id == id }) else { return }
        if headerView.searchField.isFirstResponder {
            _ = headerView.searchField.resignFirstResponder()
        }
        let detail = RelayAdminActivityDetailState(
            entry: entry,
            sessions: admin.sessions.value,
            controllers: admin.controllers.value,
            now: Date()
        )
        let isAlreadyFiltered = detail.filterableActorKey != nil && filter.actorKey == detail.filterableActorKey
        let sheet = RelayAdminActivityDetailSheetController(
            state: detail,
            isFilteredToActor: isAlreadyFiltered
        ) { [weak self] actorKey in
            self?.updateFilter { $0.actorKey = actorKey }
        }
        sheet.prepareFittingSize(width: min(view.bounds.width, 540))
        RCSheet.present(sheet, from: self, detents: [.fitting, .large])
    }

    @objc private func handleRowLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let collectionView = collectionList.collectionView
        let location = gesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: location),
              indexPath.section == 0,
              let rows = viewState?.rows,
              rows.indices.contains(indexPath.item),
              let cell = collectionView.cellForItem(at: indexPath) else { return }
        let row = rows[indexPath.item]
        RCHaptics.play(.medium)
        var items: [RCMenuItem] = [
            RCMenuItem("View details", icon: .info) { [weak self] in
                self?.presentDetail(forRowID: row.id)
            },
        ]
        if row.canFilterByActor, let actorKey = row.actorKey, let actorLabel = row.actorLabel {
            items.append(RCMenuItem("Filter by \(actorLabel)", icon: row.actorKind == .controller ? .smartphone : .user) { [weak self] in
                self?.updateFilter { $0.actorKey = actorKey }
            })
        }
        RCMenu.present([RCMenuSection(items: items)], from: cell)
    }
}
