import UIKit

/// Recycling vertical list backed by `UICollectionView`,
/// `UICollectionViewCompositionalLayout`, and `UICollectionViewDiffableDataSource`
/// (iOS 13+ APIs only).
///
/// Renders items inside a card that matches `RCListGroupView` (elevated fill,
/// hairline border, two-layer shadow via a background decoration view, inset
/// row separators) within the readable column (`RCLayout.columnInset`).
///
/// **Identity and refresh.** The diffable snapshot stores item IDs rather than
/// item values, so refreshing with updated properties diffs visible cells in
/// place via `RCListRow.configure(_:animated:)` without deleting/re-inserting
/// or flashing cells.
@MainActor
final class RCCollectionList<Item: Identifiable & Hashable>: RCView, UICollectionViewDelegate where Item.ID: Sendable {
    enum FooterState: Equatable, Sendable {
        /// Additional pages may exist; scrolling near the end fires `onReachEnd` once per page.
        case idle
        /// Next page is loading; shows a centered spinner row below the card.
        case loading
        /// Reached the end of the feed; renders no footer and suppresses `onReachEnd`.
        case end
        /// The next page failed: the message and Try again below the card
        /// (`onRetry`), and `onReachEnd` stays quiet until the retry.
        case failed(message: String, hint: String?)
    }

    typealias RowProvider = @MainActor (Item) -> RCListRow.Content

    let collectionView: UICollectionView
    /// Convenience alias for `RCRefreshControl(scrollView:)` and `RCTopBar.track(_:)`.
    var scrollView: UIScrollView { collectionView }

    /// Scroll callbacks forwarded for hosts wiring `RCTopBar.track` or `RCRefreshControl`.
    weak var scrollDelegate: UIScrollViewDelegate?
    /// Optional refresh control automatically driven by scroll forwarding.
    var refreshControl: RCRefreshControl?

    private(set) var items: [Item] = []
    private(set) var isShowingSkeleton = false

    var footerState: FooterState = .idle {
        didSet {
            guard footerState != oldValue else { return }
            if case .failed = oldValue, case .failed = footerState, let cell = visibleFailureCell,
               case let .failed(message, hint) = footerState {
                cell.configure(message: message, hint: hint)
                return
            }
            applyCurrentSnapshot(animated: window != nil)
        }
    }

    private var visibleFailureCell: RCCollectionFailureCell? {
        collectionView.visibleCells.lazy.compactMap { $0 as? RCCollectionFailureCell }.first
    }

    /// Leading inset of row separators (default aligns with `RCListRow` text after a 40 pt tile).
    var separatorInset: CGFloat = 12 + RCListRow.tileSide + 12 {
        didSet {
            guard separatorInset != oldValue else { return }
            updateVisibleSeparators()
        }
    }

    /// Maximum readable column width on wide screens (passed to `RCLayout.columnInset`).
    var maxContentWidth: CGFloat = RCLayout.maxContentWidth {
        didSet {
            guard maxContentWidth != oldValue else { return }
            collectionView.collectionViewLayout.invalidateLayout()
            emptyHost.maxContentWidth = maxContentWidth
            emptyHost.setNeedsLayout()
        }
    }

    /// Extra space above the card so its border and contact shadow never clip against the top edge.
    var cardTopInset: CGFloat = RCSpace.xs {
        didSet {
            guard cardTopInset != oldValue else { return }
            collectionView.collectionViewLayout.invalidateLayout()
        }
    }

    /// Extra space below the card so its ambient shadow never clips against the bottom of content.
    var cardBottomInset: CGFloat = RCSpace.md {
        didSet {
            guard cardBottomInset != oldValue else { return }
            collectionView.collectionViewLayout.invalidateLayout()
        }
    }

    /// Number of items from the end at which `onReachEnd` triggers (default 3).
    var reachEndThreshold = 3
    /// Called when the user selects an item. When nil, rows do not highlight or activate.
    var onSelect: ((Item) -> Void)? {
        didSet {
            collectionView.allowsSelection = onSelect != nil
            updateVisibleInteractivity()
        }
    }
    /// Called once per page when the user scrolls near the end of `items` while `footerState == .idle`.
    var onReachEnd: (() -> Void)?
    /// Try again in the `.failed` footer. The list re-arms `onReachEnd` first.
    var onRetry: (() -> Void)?
    /// VoiceOver actions for a row beyond activating it (for example
    /// "Filter by …", which sighted users reach with a long press).
    var accessibilityActionsProvider: ((Item) -> [UIAccessibilityCustomAction])?
    var haptic: RCHaptics.Kind? = .light

    /// View centered in the readable column when `!isShowingSkeleton && items.isEmpty`.
    var emptyStateView: UIView? {
        didSet {
            guard emptyStateView !== oldValue else { return }
            emptyHost.setContent(emptyStateView)
            updateEmptyStateVisibility()
        }
    }

    private let configureRow: RowProvider
    private var dataSource: UICollectionViewDiffableDataSource<RCCollectionSection, RCCollectionRowID<Item.ID>>!
    private var itemsByID: [Item.ID: Item] = [:]
    private var activeSections: [RCCollectionSection] = []
    private var skeletonRowCount = 0
    private var isApplyingSnapshot = false
    private var isInWillDisplay = false
    private var hasDeferredSnapshot = false
    private var deferredSnapshotAnimated = false
    private var reachEndFired = false
    private var lastLayoutWidth: CGFloat = 0
    private var lastHorizontalSafeArea: (CGFloat, CGFloat) = (0, 0)
    private let emptyHost = RCCollectionEmptyHostView()

    private static var cardBackgroundKind: String { "rc.collection.cardBackground" }
    private static var rowReuseID: String { "rc.collection.row" }
    private static var skeletonReuseID: String { "rc.collection.skeleton" }
    private static var footerReuseID: String { "rc.collection.footer" }
    private static var failureReuseID: String { "rc.collection.failure" }
    private static var cardInnerVerticalPadding: CGFloat { 4 }

    init(configure: @escaping RowProvider) {
        self.configureRow = configure
        let placeholderLayout = UICollectionViewFlowLayout()
        self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: placeholderLayout)
        super.init(frame: .zero)
        let layout = makeCompositionalLayout()
        collectionView.setCollectionViewLayout(layout, animated: false)
        collectionView.register(RCCollectionRowCell.self, forCellWithReuseIdentifier: Self.rowReuseID)
        collectionView.register(RCCollectionSkeletonCell.self, forCellWithReuseIdentifier: Self.skeletonReuseID)
        collectionView.register(RCCollectionLoadingCell.self, forCellWithReuseIdentifier: Self.footerReuseID)
        collectionView.register(RCCollectionFailureCell.self, forCellWithReuseIdentifier: Self.failureReuseID)
        dataSource = makeDataSource()
        updateEmptyStateVisibility()
    }

    override func setUp() {
        backgroundColor = .clear
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.keyboardDismissMode = .interactive
        collectionView.allowsSelection = false
        collectionView.delegate = self
        collectionView.backgroundView = emptyHost
        addSubview(collectionView)
    }

    // MARK: Public API

    /// Convenience helper for setting an `RCEmptyStateView`.
    func setEmptyState(icon: RCIconGlyph, title: String, message: String, actions: [RCButton] = []) {
        emptyStateView = RCEmptyStateView(icon: icon, title: title, message: message, actions: actions)
    }

    /// Installs an `RCRefreshControl` on `scrollView` and forwards scroll callbacks to it.
    @discardableResult
    func attachRefreshControl(_ onRefresh: @escaping @MainActor () async -> Void) -> RCRefreshControl {
        refreshControl?.removeFromSuperview()
        let control = RCRefreshControl(scrollView: collectionView, onRefresh: onRefresh)
        refreshControl = control
        return control
    }

    /// Shows `rows` skeleton rows inside the card while initial content loads.
    func showSkeleton(rows: Int = 5, animated: Bool = false) {
        let count = max(1, rows)
        isShowingSkeleton = true
        skeletonRowCount = count
        reachEndFired = false
        applyCurrentSnapshot(animated: animated && window != nil)
        updateEmptyStateVisibility()
        updateLoadingAccessibility()
    }

    /// Applies `newItems` using stable `Item.ID` identity. Existing rows whose
    /// value changed are updated in place via `RCListRow.configure(_:animated:)`
    /// without reloading or flashing cells.
    func apply(items newItems: [Item], animated: Bool = true) {
        let wasShowingSkeleton = isShowingSkeleton

        // Fast path 1: identical item sequence with no pending structural change.
        // Still refreshes visible cells' accessibility custom actions because
        // actions can depend on external state (e.g., asynchronously loaded names).
        if !wasShowingSkeleton && !hasDeferredSnapshot && items == newItems {
            let provider = accessibilityActionsProvider
            for indexPath in collectionView.indexPathsForVisibleItems {
                guard case let .item(id) = dataSource.itemIdentifier(for: indexPath),
                      let item = itemsByID[id],
                      let cell = collectionView.cellForItem(at: indexPath) as? RCCollectionRowCell
                else { continue }
                if let provider {
                    cell.accessibilityCustomActions = provider(item)
                } else if cell.accessibilityCustomActions != nil {
                    cell.accessibilityCustomActions = nil
                }
            }
            return
        }

        // Deduplicate while avoiding an extra array copy when IDs are already unique.
        var seen = Set<Item.ID>()
        seen.reserveCapacity(newItems.count)
        var hasDuplicates = false
        for item in newItems {
            if !seen.insert(item.id).inserted {
                hasDuplicates = true
                break
            }
        }
        let unique: [Item]
        if hasDuplicates {
            seen.removeAll(keepingCapacity: true)
            unique = newItems.filter { seen.insert($0.id).inserted }
        } else {
            unique = newItems
        }

        let sameIDs = !wasShowingSkeleton
            && !hasDeferredSnapshot
            && items.count == unique.count
            && zip(items, unique).allSatisfy { $0.id == $1.id }
        let animate = animated && window != nil

        // Fast path 2: identical ID order (snapshot only holds IDs, and section
        // structure is unchanged), so skip NSDiffableDataSourceSnapshot build +
        // apply and update only changed items and visible cells in place.
        if sameIDs {
            var changedIDs: Set<Item.ID> = []
            for index in unique.indices {
                let nextItem = unique[index]
                if items[index] != nextItem {
                    itemsByID[nextItem.id] = nextItem
                    changedIDs.insert(nextItem.id)
                }
            }
            items = unique

            var needsLayoutInvalidation = false
            for indexPath in collectionView.indexPathsForVisibleItems {
                guard case let .item(id) = dataSource.itemIdentifier(for: indexPath),
                      let item = itemsByID[id],
                      let cell = collectionView.cellForItem(at: indexPath) as? RCCollectionRowCell
                else { continue }
                let isLast = indexPath.item == items.count - 1
                if changedIDs.contains(id) {
                    let oldHeight = cell.bounds.height
                    let content = configureRow(item)
                    cell.configure(
                        content: content,
                        isSelectable: onSelect != nil,
                        showsSeparator: !isLast,
                        separatorInset: separatorInset,
                        animated: animate
                    )
                    let newHeight = ceil(cell.row.sizeThatFits(CGSize(width: cell.bounds.width, height: .greatestFiniteMagnitude)).height)
                    if abs(newHeight - oldHeight) > 0.5 {
                        needsLayoutInvalidation = true
                    }
                }
                cell.accessibilityCustomActions = accessibilityActionsProvider?(item)
            }
            if needsLayoutInvalidation {
                collectionView.collectionViewLayout.invalidateLayout()
            }
            return
        }

        let oldItemsByID = itemsByID
        isShowingSkeleton = false
        skeletonRowCount = 0
        items = unique
        var nextItemsByID: [Item.ID: Item] = [:]
        nextItemsByID.reserveCapacity(unique.count)
        for item in unique {
            nextItemsByID[item.id] = item
        }
        itemsByID = nextItemsByID
        reachEndFired = false

        applyCurrentSnapshot(animated: animate)
        updateEmptyStateVisibility()
        updateLoadingAccessibility()

        // Diff surviving visible cells in place so updated items never flash.
        var needsLayoutInvalidation = false
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard case let .item(id) = dataSource.itemIdentifier(for: indexPath),
                  let item = itemsByID[id],
                  let cell = collectionView.cellForItem(at: indexPath) as? RCCollectionRowCell
            else { continue }
            let isLast = indexPath.item == items.count - 1
            let changed = oldItemsByID[id] != item
            if changed {
                let oldHeight = cell.bounds.height
                let content = configureRow(item)
                cell.configure(
                    content: content,
                    isSelectable: onSelect != nil,
                    showsSeparator: !isLast,
                    separatorInset: separatorInset,
                    animated: animate
                )
                let newHeight = ceil(cell.row.sizeThatFits(CGSize(width: cell.bounds.width, height: .greatestFiniteMagnitude)).height)
                if abs(newHeight - oldHeight) > 0.5 {
                    needsLayoutInvalidation = true
                }
            } else {
                cell.setSeparator(visible: !isLast, inset: separatorInset)
            }
            // Actions can depend on state outside the item (a name that loads
            // later), so refresh them for every visible cell.
            cell.accessibilityCustomActions = accessibilityActionsProvider?(item)
        }
        if needsLayoutInvalidation {
            collectionView.collectionViewLayout.invalidateLayout()
        }
    }

    /// Re-arms `onReachEnd` for the current page (for example, after a failed load-more retry).
    func resetReachEndTrigger() {
        reachEndFired = false
    }

    // MARK: Compositional layout & data source

    private func makeCompositionalLayout() -> UICollectionViewCompositionalLayout {
        let layout = UICollectionViewCompositionalLayout { [weak self] sectionIndex, _ in
            guard let self, self.activeSections.indices.contains(sectionIndex) else { return nil }
            let sectionKind = self.activeSections[sectionIndex]
            let column = self.resolvedColumnInsets()
            switch sectionKind {
            case .items:
                let itemSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0),
                    heightDimension: .estimated(64)
                )
                let item = NSCollectionLayoutItem(layoutSize: itemSize)
                let group = NSCollectionLayoutGroup.vertical(layoutSize: itemSize, subitems: [item])
                let section = NSCollectionLayoutSection(group: group)
                let topPad = self.cardTopInset
                let bottomPad = self.showsFooterSection ? RCSpace.xs : self.cardBottomInset
                section.contentInsets = NSDirectionalEdgeInsets(
                    top: topPad + Self.cardInnerVerticalPadding,
                    leading: column.left,
                    bottom: bottomPad + Self.cardInnerVerticalPadding,
                    trailing: column.right
                )
                let background = NSCollectionLayoutDecorationItem.background(elementKind: Self.cardBackgroundKind)
                background.contentInsets = NSDirectionalEdgeInsets(
                    top: topPad,
                    leading: column.left,
                    bottom: bottomPad,
                    trailing: column.right
                )
                section.decorationItems = [background]
                return section

            case .footer:
                let itemSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0),
                    heightDimension: .estimated(RCCollectionLoadingCell.height)
                )
                let item = NSCollectionLayoutItem(layoutSize: itemSize)
                let group = NSCollectionLayoutGroup.vertical(layoutSize: itemSize, subitems: [item])
                let section = NSCollectionLayoutSection(group: group)
                section.contentInsets = NSDirectionalEdgeInsets(
                    top: 0,
                    leading: column.left,
                    bottom: RCSpace.sm,
                    trailing: column.right
                )
                return section
            }
        }
        layout.register(RCCollectionCardDecorationView.self, forDecorationViewOfKind: Self.cardBackgroundKind)
        return layout
    }

    private func makeDataSource() -> UICollectionViewDiffableDataSource<RCCollectionSection, RCCollectionRowID<Item.ID>> {
        UICollectionViewDiffableDataSource(collectionView: collectionView) { [weak self] collectionView, indexPath, rowID in
            guard let self else { return nil }
            switch rowID {
            case let .item(id):
                guard let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.rowReuseID, for: indexPath) as? RCCollectionRowCell else {
                    return nil
                }
                if let item = self.itemsByID[id] {
                    let isLast = indexPath.item == self.items.count - 1
                    cell.configure(
                        content: self.configureRow(item),
                        isSelectable: self.onSelect != nil,
                        showsSeparator: !isLast,
                        separatorInset: self.separatorInset,
                        animated: false
                    )
                    cell.onHighlightChange = { [weak self, weak cell] highlighted in
                        guard let self, let cell else { return }
                        self.updateAdjacentSeparator(for: cell, highlighted: highlighted)
                    }
                    cell.onActivate = { [weak self] in
                        guard let self, let current = self.itemsByID[id], let onSelect = self.onSelect else { return false }
                        if let haptic = self.haptic { RCHaptics.play(haptic) }
                        onSelect(current)
                        return true
                    }
                    cell.accessibilityCustomActions = self.accessibilityActionsProvider?(item)
                }
                return cell

            case let .skeleton(index):
                guard let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.skeletonReuseID, for: indexPath) as? RCCollectionSkeletonCell else {
                    return nil
                }
                let isLast = index == self.skeletonRowCount - 1
                cell.configure(index: index, showsSeparator: !isLast, separatorInset: self.separatorInset)
                return cell

            case .footerLoading:
                guard let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.footerReuseID, for: indexPath) as? RCCollectionLoadingCell else {
                    return nil
                }
                cell.startAnimating()
                return cell

            case .footerFailure:
                guard let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.failureReuseID, for: indexPath) as? RCCollectionFailureCell else {
                    return nil
                }
                if case let .failed(message, hint) = self.footerState { cell.configure(message: message, hint: hint) }
                cell.onRetry = { [weak self] in
                    guard let self else { return }
                    self.resetReachEndTrigger()
                    self.onRetry?()
                }
                return cell
            }
        }
    }

    private var showsFooterSection: Bool {
        guard !isShowingSkeleton, !items.isEmpty else { return false }
        switch footerState {
        case .loading, .failed: return true
        case .idle, .end: return false
        }
    }

    private func applyCurrentSnapshot(animated: Bool) {
        if isInWillDisplay {
            // Defer snapshot mutation triggered synchronously from `willDisplay` so UIKit never re-enters layout.
            hasDeferredSnapshot = true
            deferredSnapshotAnimated = deferredSnapshotAnimated || animated
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.hasDeferredSnapshot else { return }
                    let animate = self.deferredSnapshotAnimated
                    self.hasDeferredSnapshot = false
                    self.deferredSnapshotAnimated = false
                    self.applyCurrentSnapshot(animated: animate)
                }
            }
            return
        }
        hasDeferredSnapshot = false
        deferredSnapshotAnimated = false
        var sections: [RCCollectionSection] = []
        var snapshot = NSDiffableDataSourceSnapshot<RCCollectionSection, RCCollectionRowID<Item.ID>>()
        if isShowingSkeleton {
            sections = [.items]
            snapshot.appendSections([.items])
            snapshot.appendItems((0..<skeletonRowCount).map(RCCollectionRowID.skeleton), toSection: .items)
        } else if !items.isEmpty {
            sections.append(.items)
            snapshot.appendSections([.items])
            snapshot.appendItems(items.map { .item($0.id) }, toSection: .items)
            if showsFooterSection {
                sections.append(.footer)
                snapshot.appendSections([.footer])
                if case .failed = footerState {
                    snapshot.appendItems([.footerFailure], toSection: .footer)
                } else {
                    snapshot.appendItems([.footerLoading], toSection: .footer)
                }
            }
        }
        activeSections = sections
        isApplyingSnapshot = true
        dataSource.apply(snapshot, animatingDifferences: animated)
        isApplyingSnapshot = false
    }

    private func resolvedColumnInsets() -> (left: CGFloat, right: CGFloat) {
        let totalWidth = collectionView.bounds.width > 0 ? collectionView.bounds.width : bounds.width
        let target = RCLayout.columnInset(width: totalWidth, safeArea: collectionView.safeAreaInsets, maxWidth: maxContentWidth)
        let adjusted = collectionView.adjustedContentInset
        return (
            left: max(0, target.left - adjusted.left),
            right: max(0, target.right - adjusted.right)
        )
    }

    private func updateEmptyStateVisibility() {
        let showEmpty = !isShowingSkeleton && items.isEmpty && emptyStateView != nil
        emptyHost.isHidden = !showEmpty
        emptyHost.contentInsets = collectionView.adjustedContentInset
        emptyHost.setNeedsLayout()
    }

    private func updateLoadingAccessibility() {
        if isShowingSkeleton {
            collectionView.isAccessibilityElement = true
            collectionView.accessibilityLabel = "Loading"
            collectionView.accessibilityTraits = .updatesFrequently
        } else {
            collectionView.isAccessibilityElement = false
            collectionView.accessibilityLabel = nil
            collectionView.accessibilityTraits = .none
        }
    }

    private func updateVisibleSeparators() {
        let lastIndex = (isShowingSkeleton ? skeletonRowCount : items.count) - 1
        for indexPath in collectionView.indexPathsForVisibleItems where indexPath.section == 0 {
            let visible = indexPath.item < lastIndex
            if let cell = collectionView.cellForItem(at: indexPath) as? RCCollectionRowCell {
                cell.setSeparator(visible: visible, inset: separatorInset)
            } else if let cell = collectionView.cellForItem(at: indexPath) as? RCCollectionSkeletonCell {
                cell.setSeparator(visible: visible, inset: separatorInset)
            }
        }
    }

    private func updateVisibleInteractivity() {
        let selectable = onSelect != nil
        for cell in collectionView.visibleCells {
            (cell as? RCCollectionRowCell)?.setSelectable(selectable)
        }
    }

    private func updateAdjacentSeparator(for cell: RCCollectionRowCell, highlighted: Bool) {
        guard let indexPath = collectionView.indexPath(for: cell), indexPath.section == 0 else { return }
        cell.setSeparatorSuppressed(highlighted)
        if indexPath.item > 0 {
            let previous = IndexPath(item: indexPath.item - 1, section: 0)
            (collectionView.cellForItem(at: previous) as? RCCollectionRowCell)?.setSeparatorSuppressed(highlighted)
        }
    }

    private func checkReachEnd(displaying index: Int) {
        guard !isApplyingSnapshot,
              !isShowingSkeleton,
              !items.isEmpty,
              footerState == .idle,
              !reachEndFired,
              let onReachEnd
        else { return }
        let threshold = max(1, reachEndThreshold)
        let triggerIndex = max(0, items.count - threshold)
        guard index >= triggerIndex else { return }
        reachEndFired = true
        onReachEnd()
    }

    // MARK: UICollectionViewDelegate

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        guard onSelect != nil, !isShowingSkeleton, indexPath.section == 0 else { return false }
        return true
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard !isShowingSkeleton,
              indexPath.section == 0,
              case let .item(id) = dataSource.itemIdentifier(for: indexPath),
              let item = itemsByID[id],
              let onSelect
        else { return }
        if let haptic { RCHaptics.play(haptic) }
        onSelect(item)
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let loading = cell as? RCCollectionLoadingCell {
            loading.startAnimating()
            return
        }
        guard indexPath.section == 0, case .item = dataSource.itemIdentifier(for: indexPath) else { return }
        isInWillDisplay = true
        defer { isInWillDisplay = false }
        checkReachEnd(displaying: indexPath.item)
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? RCCollectionLoadingCell)?.stopAnimating()
    }

    // MARK: UIScrollViewDelegate forwarding

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        refreshControl?.scrollViewDidScroll()
        scrollDelegate?.scrollViewDidScroll?(scrollView)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewWillBeginDragging?(scrollView)
    }

    func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        refreshControl?.scrollViewWillEndDragging()
        scrollDelegate?.scrollViewWillEndDragging?(scrollView, withVelocity: velocity, targetContentOffset: targetContentOffset)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        scrollDelegate?.scrollViewDidEndDragging?(scrollView, willDecelerate: decelerate)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidEndDecelerating?(scrollView)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidEndScrollingAnimation?(scrollView)
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        scrollDelegate?.scrollViewShouldScrollToTop?(scrollView) ?? true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidScrollToTop?(scrollView)
    }

    /// Hosts change the content inset directly (a header above the rows, the
    /// keyboard); the empty state follows so it is never placed under them.
    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        emptyHost.contentInsets = collectionView.adjustedContentInset
    }

    // MARK: Layout & traits

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        invalidateLayoutIfGeometryChanged()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            collectionView.collectionViewLayout.invalidateLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if collectionView.frame != bounds {
            collectionView.frame = bounds
        }
        invalidateLayoutIfGeometryChanged()
        emptyHost.contentInsets = collectionView.adjustedContentInset
    }

    private func invalidateLayoutIfGeometryChanged() {
        let horizontalSafe = (collectionView.safeAreaInsets.left, collectionView.safeAreaInsets.right)
        if abs(bounds.width - lastLayoutWidth) > 0.5 || horizontalSafe != lastHorizontalSafeArea {
            lastLayoutWidth = bounds.width
            lastHorizontalSafeArea = horizontalSafe
            collectionView.collectionViewLayout.invalidateLayout()
        }
    }
}

// MARK: - Supporting non-generic types

private enum RCCollectionSection: Int, Hashable, Sendable {
    case items
    case footer
}

private enum RCCollectionRowID<ID: Hashable & Sendable>: Hashable, Sendable {
    case item(ID)
    case skeleton(Int)
    case footerLoading
    case footerFailure
}

/// Background decoration view matching `RCListGroupView`'s card surface
/// (elevated fill, hairline border, explicit-path contact + ambient shadows).
@MainActor
private final class RCCollectionCardDecorationView: UICollectionReusableView {
    private let surface = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        addSubview(surface)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface.frame = bounds
    }
}

/// Recycled row cell reusing `RCListRow` with frame-based self-sizing and
/// inset hairline separator.
@MainActor
private final class RCCollectionRowCell: UICollectionViewCell {
    let row = RCListRow(content: .init(title: ""))
    private let separator = RCSeparator()
    private var showsSeparator = false
    private var isSeparatorSuppressed = false
    private var separatorInset: CGFloat = 12 + RCListRow.tileSide + 12
    private var isSelectable = false
    var onHighlightChange: ((Bool) -> Void)?
    var onActivate: (() -> Bool)?

    private static let separatorTrailingInset: CGFloat = 14

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        isAccessibilityElement = true
        row.isUserInteractionEnabled = false
        row.isAccessibilityElement = false
        row.accessibilityElementsHidden = true
        contentView.addSubview(row)
        contentView.addSubview(separator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onHighlightChange = nil
        onActivate = nil
        isSeparatorSuppressed = false
        row.setExternalHighlight(false)
    }

    func configure(
        content: RCListRow.Content,
        isSelectable: Bool,
        showsSeparator: Bool,
        separatorInset: CGFloat,
        animated: Bool
    ) {
        self.isSelectable = isSelectable
        row.configure(content, animated: animated)
        setSeparator(visible: showsSeparator, inset: separatorInset)
        syncAccessibility()
    }

    func setSelectable(_ selectable: Bool) {
        isSelectable = selectable
        syncAccessibility()
    }

    func setSeparator(visible: Bool, inset: CGFloat) {
        showsSeparator = visible
        separatorInset = inset
        separator.isHidden = !visible
        separator.alpha = isSeparatorSuppressed ? 0 : 1
        setNeedsLayout()
    }

    func setSeparatorSuppressed(_ suppressed: Bool) {
        guard suppressed != isSeparatorSuppressed else { return }
        isSeparatorSuppressed = suppressed
        guard showsSeparator else { return }
        let duration = suppressed ? RCMotion.pressDuration : RCMotion.releaseDuration
        RCMotion.animate(duration: duration) {
            self.separator.alpha = suppressed ? 0 : 1
        }
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let visible = isHighlighted && isSelectable
            row.setExternalHighlight(visible)
            onHighlightChange?(visible)
        }
    }

    private func syncAccessibility() {
        accessibilityLabel = row.accessibilityLabel
        accessibilityValue = row.accessibilityValue
        accessibilityHint = row.accessibilityHint
        var traits: UIAccessibilityTraits = isSelectable ? .button : .staticText
        if row.accessibilityTraits.contains(.selected) {
            traits.insert(.selected)
        }
        accessibilityTraits = traits
    }

    override func accessibilityActivate() -> Bool {
        guard isSelectable else { return false }
        return onActivate?() ?? false
    }

    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let attributes = (layoutAttributes.copy() as? UICollectionViewLayoutAttributes) ?? layoutAttributes
        let width = attributes.size.width
        guard width > 0 else { return attributes }
        let height = ceil(row.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        attributes.size = CGSize(width: width, height: height)
        return attributes
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        row.frame = contentView.bounds
        let hairline = RCLayout.hairline
        let length = max(0, contentView.bounds.width - separatorInset - Self.separatorTrailingInset)
        let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? Self.separatorTrailingInset : separatorInset
        separator.frame = CGRect(x: x, y: RCLayout.pixelAligned(contentView.bounds.height - hairline), width: length, height: hairline)
    }
}

/// Recycled skeleton cell reusing `ListSkeletonRow` geometry.
@MainActor
private final class RCCollectionSkeletonCell: UICollectionViewCell {
    private var skeletonRow = ListSkeletonRow(index: 0)
    private let separator = RCSeparator()
    private var currentIndex = 0
    private var separatorInset: CGFloat = 12 + RCListRow.tileSide + 12

    private static let separatorTrailingInset: CGFloat = 14

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        contentView.addSubview(skeletonRow)
        contentView.addSubview(separator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func configure(index: Int, showsSeparator: Bool, separatorInset: CGFloat) {
        if index % 3 != currentIndex % 3 {
            skeletonRow.removeFromSuperview()
            skeletonRow = ListSkeletonRow(index: index)
            contentView.insertSubview(skeletonRow, at: 0)
        }
        currentIndex = index
        setSeparator(visible: showsSeparator, inset: separatorInset)
    }

    func setSeparator(visible: Bool, inset: CGFloat) {
        separatorInset = inset
        separator.isHidden = !visible
        setNeedsLayout()
    }

    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let attributes = (layoutAttributes.copy() as? UICollectionViewLayoutAttributes) ?? layoutAttributes
        let width = attributes.size.width
        guard width > 0 else { return attributes }
        let height = ceil(skeletonRow.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        attributes.size = CGSize(width: width, height: height)
        return attributes
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        skeletonRow.frame = contentView.bounds
        let hairline = RCLayout.hairline
        let length = max(0, contentView.bounds.width - separatorInset - Self.separatorTrailingInset)
        let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? Self.separatorTrailingInset : separatorInset
        separator.frame = CGRect(x: x, y: RCLayout.pixelAligned(contentView.bounds.height - hairline), width: length, height: hairline)
    }
}

/// Centered spinner cell shown below the card while loading the next page.
@MainActor
private final class RCCollectionLoadingCell: UICollectionViewCell {
    static let height: CGFloat = 56
    private let spinner = RCSpinner(diameter: 20, lineWidth: 2)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityLabel = "Loading more"
        accessibilityTraits = [.staticText, .updatesFrequently]
        spinner.hidesWhenStopped = false
        contentView.addSubview(spinner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        spinner.stopAnimating()
    }

    func startAnimating() {
        spinner.startAnimating()
    }

    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let attributes = (layoutAttributes.copy() as? UICollectionViewLayoutAttributes) ?? layoutAttributes
        attributes.size.height = Self.height
        return attributes
    }

    func stopAnimating() {
        spinner.stopAnimating()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = spinner.diameter
        spinner.frame = CGRect(
            x: (contentView.bounds.width - side) / 2,
            y: (contentView.bounds.height - side) / 2,
            width: side,
            height: side
        )
    }
}

/// Background host that centers an empty-state view inside the readable column.
@MainActor
private final class RCCollectionEmptyHostView: UIView {
    var contentInsets: UIEdgeInsets = .zero { didSet { if contentInsets != oldValue { setNeedsLayout() } } }
    var maxContentWidth: CGFloat = RCLayout.maxContentWidth
    private var content: UIView?
    /// Scrolls the state when it is taller than the space left by the
    /// header, the keyboard or a short landscape screen, so its message and
    /// buttons are never cut off.
    private let scroller = UIScrollView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroller.contentInsetAdjustmentBehavior = .never
        scroller.showsHorizontalScrollIndicator = false
        scroller.alwaysBounceVertical = false
        addSubview(scroller)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func setContent(_ view: UIView?) {
        content?.removeFromSuperview()
        content = view
        if let view { scroller.addSubview(view) }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let safe = UIEdgeInsets(
            top: max(safeAreaInsets.top, contentInsets.top),
            left: safeAreaInsets.left,
            bottom: max(safeAreaInsets.bottom, contentInsets.bottom),
            right: safeAreaInsets.right
        )
        let available = CGRect(x: 0, y: safe.top, width: bounds.width, height: max(0, bounds.height - safe.top - safe.bottom))
        if scroller.frame != available { scroller.frame = available }
        guard let content else { return }
        let column = RCLayout.columnInset(width: bounds.width, safeArea: UIEdgeInsets(top: 0, left: safe.left, bottom: 0, right: safe.right),
                                          maxWidth: maxContentWidth)
        let width = max(0, bounds.width - column.left - column.right)
        let fittedHeight = ceil(content.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let y = max(0, (available.height - fittedHeight) / 2)
        content.frame = CGRect(x: column.left, y: y, width: width, height: fittedHeight)
        let size = CGSize(width: bounds.width, height: max(available.height, fittedHeight))
        if scroller.contentSize != size { scroller.contentSize = size }
    }
}

/// The `.failed` footer: why the next page did not load, and Try again.
@MainActor
private final class RCCollectionFailureCell: UICollectionViewCell {
    private let messageLabel = RCLabel(style: .subheadline, color: RCColor.dangerText, lines: 0, alignment: .center)
    private let retryButton = RCButton(title: "Try again", icon: .refreshCw, variant: .secondary, size: .small)
    var onRetry: (() -> Void)?

    private static let insets = UIEdgeInsets(top: RCSpace.md, left: RCSpace.lg, bottom: RCSpace.md, right: RCSpace.lg)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        accessibilityIdentifier = "rc-collection-footer-failure"
        retryButton.accessibilityIdentifier = "rc-collection-footer-retry"
        retryButton.onTap = { [weak self] in self?.onRetry?() }
        contentView.addSubview(messageLabel)
        contentView.addSubview(retryButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func configure(message: String, hint: String?) {
        messageLabel.text = message
        messageLabel.accessibilityHint = hint
        setNeedsLayout()
    }

    private func frames(width: CGFloat) -> (message: CGRect, button: CGRect, height: CGFloat) {
        let inner = max(0, width - Self.insets.left - Self.insets.right)
        let messageHeight = ceil(messageLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        let message = CGRect(x: Self.insets.left, y: Self.insets.top, width: inner, height: messageHeight)
        let buttonSize = retryButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude))
        let buttonWidth = min(inner, buttonSize.width)
        let button = CGRect(x: (width - buttonWidth) / 2, y: message.maxY + RCSpace.sm, width: buttonWidth, height: buttonSize.height)
        return (message, button, ceil(button.maxY + Self.insets.bottom))
    }

    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let attributes = (layoutAttributes.copy() as? UICollectionViewLayoutAttributes) ?? layoutAttributes
        guard attributes.size.width > 0 else { return attributes }
        attributes.size.height = frames(width: attributes.size.width).height
        return attributes
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = frames(width: contentView.bounds.width)
        messageLabel.frame = layout.message
        retryButton.frame = layout.button
    }
}
