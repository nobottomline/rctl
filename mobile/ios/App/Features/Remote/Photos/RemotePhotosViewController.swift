import Combine
import RctlRealtime
import UIKit

/// Native Photos library grid for direct LAN sessions (pushed from Session Controls → Tools).
@MainActor
final class RemotePhotosViewController: RCViewController, UICollectionViewDelegate {
    private enum Section: Hashable { case grid }

    let model: RemotePhotosModel
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }

    private let topBar = RCTopBar()
    private let refreshButton = RCIconButton(icon: .refreshCw, variant: .plain, diameter: 40, accessibilityLabel: "Refresh library")
    private let filterControl = RCSegmentedControl(items: [
        RCSegmentedControl.Item(title: "All"),
        RCSegmentedControl.Item(title: "Photos"),
        RCSegmentedControl.Item(title: "Videos"),
    ])
    private let searchField = RCSearchField(placeholder: "Search photos and videos")
    private let transferBanner = RemoteTransferBannerView()
    private let staleBanner = RemotePhotosNoticeBanner()

    private let gridLayout = UICollectionViewFlowLayout()
    private let collectionView: UICollectionView
    private var dataSource: UICollectionViewDiffableDataSource<Section, String>!
    private var assetsByID: [String: DeviceMediaAsset] = [:]
    private var refreshControl: RCRefreshControl?

    private let loadingSpinner = RCSpinner(diameter: 28, lineWidth: 2.5)
    private let loadingLabel = RCLabel("Loading library…", style: .footnote, color: RCColor.textSecondary, alignment: .center)
    private let emptyHost = UIView()
    private lazy var emptyState = RCEmptyStateView(icon: .images, title: "", message: "")
    private lazy var retryButton: RCButton = {
        let button = RCButton(title: "Try again", icon: .refreshCw, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "photos-retry"
        button.onTap = { [weak self] in self?.model.retry() }
        return button
    }()
    private lazy var continueSearchButton: RCButton = {
        let button = RCButton(title: "Continue search", icon: .search, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "photos-continue-search"
        button.onTap = { [weak self] in self?.model.retryLoadMore() }
        return button
    }()
    private lazy var clearSearchButton: RCButton = {
        let button = RCButton(title: "Clear search", icon: .x, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "photos-clear-search"
        button.onTap = { [weak self] in
            self?.searchField.text = ""
            self?.model.setSearchQuery("", debounceNanoseconds: 0)
        }
        return button
    }()

    private var keyboardOverlap: CGFloat = 0
    private var didStart = false
    private var lastGridWidth: CGFloat = 0
    private var lastGridColumns: Int = 0
    private var cachedTilePixelSize: Int = 256
    private var lastGeneration: Int = 0
    private var lastPagingState: PagingState?

    /// Everything the grid footer shows. A change re-configures the visible
    /// footer; the data source only configures one when it is dequeued.
    private struct PagingState: Equatable {
        var loadMoreError: String?
        var isLoadingMore: Bool
        var hasMore: Bool
        var loaded: Int
        var total: Int
    }
    private var lastAppliedItemsRevision: Int = -1
    private var lastAppliedLoadedSnapshot: Bool = false

    /// Testable seams for system share/export presentations.
    var presentShareFile: (@MainActor (_ file: RemoteTempFile, _ presenter: UIViewController, _ sourceView: UIView) -> Void)?
    var presentExportFile: (@MainActor (_ file: RemoteTempFile, _ presenter: UIViewController, _ sourceView: UIView) -> Void)?

    init(model: RemotePhotosModel) {
        self.model = model
        gridLayout.minimumInteritemSpacing = 2
        gridLayout.minimumLineSpacing = 2
        gridLayout.sectionInset = UIEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: gridLayout)
        super.init(chrome: .stage)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = RCColor.background

        topBar.title = "Media"
        topBar.showsBackButton = true
        topBar.showsTitleAtRest = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }

        refreshButton.accessibilityIdentifier = "photos-refresh"
        refreshButton.onTap = { [weak self] in
            guard let self else { return }
            RCHaptics.play(.light)
            Task { await self.model.refresh() }
        }
        topBar.trailingViews = [refreshButton]

        filterControl.accessibilityIdentifier = "photos-filter"
        filterControl.onChange = { [weak self] index in
            let filters = DeviceMediaFilter.allCases
            guard filters.indices.contains(index) else { return }
            self?.model.setFilter(filters[index])
        }

        searchField.accessibilityLabel = "Search photos and videos"
        searchField.accessibilityIdentifier = "photos-search"
        searchField.onChange = { [weak self] text in
            self?.model.setSearchQuery(text)
        }

        transferBanner.isHidden = true
        transferBanner.onCancel = { [weak self] in
            self?.model.cancelActiveTransfer()
            RCToast.show("Transfer cancelled", tone: .info, duration: 2.0)
        }

        staleBanner.isHidden = true
        staleBanner.onRetry = { [weak self] in
            guard let self else { return }
            if self.model.loadMoreError != nil {
                self.model.retryLoadMore()
            } else {
                Task { await self.model.refresh() }
            }
        }

        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.keyboardDismissMode = .interactive
        collectionView.delegate = self
        collectionView.accessibilityIdentifier = "photos-grid"
        collectionView.register(RemotePhotoGridCell.self, forCellWithReuseIdentifier: RemotePhotoGridCell.reuseIdentifier)
        collectionView.register(
            RemotePhotosFooterView.self,
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
            withReuseIdentifier: RemotePhotosFooterView.reuseIdentifier
        )

        dataSource = makeDataSource()
        refreshControl = RCRefreshControl(scrollView: collectionView) { [weak self] in
            await self?.model.refresh()
        }

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        collectionView.addGestureRecognizer(longPress)

        emptyHost.isHidden = true
        emptyHost.addSubview(emptyState)
        loadingSpinner.tintColor = RCColor.accent
        loadingSpinner.isHidden = true
        loadingLabel.isHidden = true
        emptyHost.addSubview(loadingSpinner)
        emptyHost.addSubview(loadingLabel)

        view.addSubview(collectionView)
        view.addSubview(emptyHost)
        view.addSubview(filterControl)
        view.addSubview(searchField)
        view.addSubview(staleBanner)
        view.addSubview(transferBanner)
        view.addSubview(topBar)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(willEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)

        renderer.observe(model)
        renderer.renderNow()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStart else { return }
        didStart = true
        model.start()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if searchField.isFirstResponder {
            _ = searchField.resignFirstResponder()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || parent == nil {
            tearDown()
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { tearDown() }
    }

    override func accessibilityPerformEscape() -> Bool {
        if searchField.isFirstResponder {
            _ = searchField.resignFirstResponder()
            return true
        }
        navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        return true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutGridAndChrome()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    // MARK: Diffable DataSource

    private func makeDataSource() -> UICollectionViewDiffableDataSource<Section, String> {
        let source = UICollectionViewDiffableDataSource<Section, String>(collectionView: collectionView) { [weak self] collectionView, indexPath, assetID in
            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: RemotePhotoGridCell.reuseIdentifier,
                for: indexPath
            ) as! RemotePhotoGridCell
            guard let self, let asset = self.assetsByID[assetID] else { return cell }
            cell.configure(
                asset: asset,
                generation: self.model.generation,
                pixelSize: self.cachedTilePixelSize,
                cache: self.model.thumbnailCache,
                service: self.model.service
            )
            cell.accessibilityActionsProvider = { [weak self, weak cell] in
                guard let self, let cell else { return [] }
                return self.accessibilityActions(for: asset, sourceView: cell)
            }
            return cell
        }
        source.supplementaryViewProvider = { [weak self] collectionView, kind, indexPath in
            guard kind == UICollectionView.elementKindSectionFooter else { return nil }
            let footer = collectionView.dequeueReusableSupplementaryView(
                ofKind: kind,
                withReuseIdentifier: RemotePhotosFooterView.reuseIdentifier,
                for: indexPath
            ) as! RemotePhotosFooterView
            self?.configureFooter(footer)
            return footer
        }
        return source
    }

    // MARK: Render & Layout

    private func render() {
        topBar.title = model.navigationTitle
        let unavailable = isUnavailablePhase
        refreshButton.isEnabled = !unavailable
        filterControl.isHidden = unavailable
        searchField.isHidden = unavailable
        if let selectedIdx = DeviceMediaFilter.allCases.firstIndex(of: model.filter), filterControl.selectedIndex != selectedIdx {
            filterControl.setSelectedIndex(selectedIdx, animated: false)
        }
        if searchField.text != model.searchQuery {
            searchField.text = model.searchQuery
        }

        transferBanner.apply(model.activeTransfer)

        // A failed page shows here too, so Retry stays reachable even when
        // the footer is scrolled out of view.
        if let bannerMessage = model.staleError ?? model.loadMoreError {
            staleBanner.configure(message: bannerMessage)
            staleBanner.isHidden = false
        } else {
            staleBanner.isHidden = true
        }

        let generationChanged = model.generation != lastGeneration
        lastGeneration = model.generation
        let isLoaded = model.phase == .loaded
        let itemsChanged = model.itemsRevision != lastAppliedItemsRevision
        let snapshotNeedsUpdate = itemsChanged || generationChanged || (isLoaded != lastAppliedLoadedSnapshot)

        if snapshotNeedsUpdate {
            if isLoaded {
                var nextMap: [String: DeviceMediaAsset] = [:]
                nextMap.reserveCapacity(model.items.count)
                for item in model.items { nextMap[item.id] = item }
                assetsByID = nextMap
            } else {
                assetsByID.removeAll(keepingCapacity: true)
            }
        }

        switch model.phase {
        case .loading:
            if snapshotNeedsUpdate {
                applySnapshot(ids: [], forceReload: false)
                lastAppliedItemsRevision = model.itemsRevision
                lastAppliedLoadedSnapshot = false
            }
            emptyHost.isHidden = false
            emptyState.isHidden = true
            loadingSpinner.isHidden = false
            loadingLabel.isHidden = false
            loadingSpinner.startAnimating()

        case let .unavailable(block):
            if snapshotNeedsUpdate {
                applySnapshot(ids: [], forceReload: false)
                lastAppliedItemsRevision = model.itemsRevision
                lastAppliedLoadedSnapshot = false
            }
            loadingSpinner.stopAnimating()
            loadingSpinner.isHidden = true
            loadingLabel.isHidden = true
            emptyState.isHidden = false
            emptyState.icon = .wifiOff
            emptyState.update(title: block.shortLabel, message: block.message)
            emptyState.setActions([])
            emptyHost.isHidden = false

        case let .failed(message):
            if snapshotNeedsUpdate {
                applySnapshot(ids: [], forceReload: false)
                lastAppliedItemsRevision = model.itemsRevision
                lastAppliedLoadedSnapshot = false
            }
            loadingSpinner.stopAnimating()
            loadingSpinner.isHidden = true
            loadingLabel.isHidden = true
            emptyState.isHidden = false
            emptyState.icon = .circleAlert
            emptyState.update(title: "Could not load Photos", message: message)
            emptyState.setActions([retryButton])
            emptyHost.isHidden = false

        case .loaded:
            loadingSpinner.stopAnimating()
            loadingSpinner.isHidden = true
            loadingLabel.isHidden = true
            if snapshotNeedsUpdate {
                applySnapshot(ids: model.items.map(\.id), forceReload: generationChanged)
                lastAppliedItemsRevision = model.itemsRevision
                lastAppliedLoadedSnapshot = true
            }
            if model.items.isEmpty {
                emptyState.isHidden = false
                let hasSearch = !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasSearch && model.hasMore {
                    emptyState.icon = .search
                    emptyState.update(title: "No matches yet", message: "There are more items to search.")
                    continueSearchButton.isLoading = model.isLoadingMore
                    emptyState.setActions([continueSearchButton, clearSearchButton])
                } else if hasSearch {
                    emptyState.icon = .search
                    emptyState.update(title: "No matching items", message: "Nothing in the library matches \"\(model.searchQuery)\".")
                    emptyState.setActions([clearSearchButton])
                } else {
                    emptyState.icon = model.filter == .video ? .film : .images
                    let title = model.filter == .photo ? "No photos found" : (model.filter == .video ? "No videos found" : "No media found")
                    emptyState.update(title: title, message: "Photos and videos stored locally on \(model.services.deviceName) appear here.")
                    emptyState.setActions([])
                }
                emptyHost.isHidden = false
            } else {
                emptyHost.isHidden = true
            }
        }

        let footerHeight: CGFloat = (model.hasMore || model.isLoadingMore || model.loadMoreError != nil) ? 64 : 0
        if abs(gridLayout.footerReferenceSize.height - footerHeight) > 0.5 {
            gridLayout.footerReferenceSize = CGSize(width: collectionView.bounds.width, height: footerHeight)
        }
        let pagingState = currentPagingState
        if pagingState != lastPagingState {
            lastPagingState = pagingState
            for case let footer as RemotePhotosFooterView in collectionView.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
                configureFooter(footer)
            }
        }
        view.setNeedsLayout()
    }

    private var currentPagingState: PagingState {
        PagingState(loadMoreError: model.loadMoreError, isLoadingMore: model.isLoadingMore, hasMore: model.hasMore,
                    loaded: model.items.count, total: model.totalCount)
    }

    private func configureFooter(_ footer: RemotePhotosFooterView) {
        if let error = model.loadMoreError {
            footer.configure(.failed(error)) { [weak self] in self?.model.retryLoadMore() }
        } else if model.isLoadingMore {
            footer.configure(.loading, onRetry: nil)
        } else if model.hasMore {
            footer.configure(.more(loaded: model.items.count, total: model.totalCount)) { [weak self] in
                self?.model.loadMoreIfNeeded()
            }
        } else {
            footer.configure(.hidden, onRetry: nil)
        }
    }

    var isNoticeBannerVisibleForTesting: Bool { !staleBanner.isHidden }

    /// Test hook: what the visible grid footer currently shows.
    var visibleFooterStateForTesting: String? {
        collectionView.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter)
            .compactMap { ($0 as? RemotePhotosFooterView)?.stateDescription }.first
    }

    private func applySnapshot(ids: [String], forceReload: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<Section, String>()
        if !ids.isEmpty {
            snapshot.appendSections([.grid])
            snapshot.appendItems(ids, toSection: .grid)
            if forceReload {
                snapshot.reloadItems(ids)
            }
        }
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private var isUnavailablePhase: Bool {
        if case .unavailable = model.phase { return true }
        return false
    }

    private func layoutGridAndChrome() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        let topBarHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topBarHeight)

        let column = RCLayout.columnInset(width: bounds.width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let columnWidth = max(120, bounds.width - column.left - column.right)
        var y = topBarHeight + RCSpace.xs

        if !filterControl.isHidden {
            let h = ceil(filterControl.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
            filterControl.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: y, width: columnWidth, height: h))
            y = filterControl.frame.maxY + RCSpace.sm
        }
        if !searchField.isHidden {
            let h = ceil(searchField.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
            searchField.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: y, width: columnWidth, height: h))
            y = searchField.frame.maxY + RCSpace.sm
        }
        if !staleBanner.isHidden {
            let h = ceil(staleBanner.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
            staleBanner.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: y, width: columnWidth, height: h))
            y = staleBanner.frame.maxY + RCSpace.sm
        }
        if !transferBanner.isHidden {
            let h = ceil(transferBanner.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
            transferBanner.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: y, width: columnWidth, height: h))
            y = transferBanner.frame.maxY + RCSpace.sm
        }

        let gridFrame = CGRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
        collectionView.frame = gridFrame
        emptyHost.frame = gridFrame

        let horizontalSafe = view.safeAreaInsets.left + view.safeAreaInsets.right
        let usableGridWidth = max(120, gridFrame.width - horizontalSafe)
        let columns = Self.columnCount(
            forWidth: usableGridWidth,
            isAccessibilitySize: traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        )
        if abs(usableGridWidth - lastGridWidth) > 0.5 || columns != lastGridColumns {
            lastGridWidth = usableGridWidth
            lastGridColumns = columns
            let spacing: CGFloat = 2
            let insetLeft = view.safeAreaInsets.left + spacing
            let insetRight = view.safeAreaInsets.right + spacing
            gridLayout.sectionInset = UIEdgeInsets(top: spacing, left: insetLeft, bottom: spacing, right: insetRight)
            let totalSpacing = spacing * CGFloat(columns - 1) + insetLeft + insetRight
            let side = max(44, floor((gridFrame.width - totalSpacing) / CGFloat(columns)))
            gridLayout.itemSize = CGSize(width: side, height: side)
            let scale = view.window?.screen.scale ?? UIScreen.main.scale
            cachedTilePixelSize = min(640, max(128, Int((side * scale).rounded())))
            gridLayout.invalidateLayout()
        }

        let bottomInset = view.safeAreaInsets.bottom + keyboardOverlap + RCSpace.lg
        if abs(collectionView.contentInset.bottom - bottomInset) > 0.5 {
            collectionView.contentInset.bottom = bottomInset
            collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
        }

        let emptyColumnWidth = max(120, emptyHost.bounds.width - column.left - column.right)
        emptyState.frame = CGRect(x: column.left, y: 0, width: emptyColumnWidth, height: emptyHost.bounds.height)

        let spinSide: CGFloat = 28
        let labelFit = loadingLabel.sizeThatFits(CGSize(width: emptyColumnWidth, height: 44))
        let totalLoadingH = spinSide + RCSpace.md + ceil(labelFit.height)
        let loadingTop = max(RCSpace.xl, (emptyHost.bounds.height - totalLoadingH) / 2)
        loadingSpinner.frame = RCLayout.pixelAligned(CGRect(x: (emptyHost.bounds.width - spinSide) / 2, y: loadingTop, width: spinSide, height: spinSide))
        loadingLabel.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: loadingSpinner.frame.maxY + RCSpace.md, width: emptyColumnWidth, height: ceil(labelFit.height)))
    }

    static func columnCount(forWidth width: CGFloat, isAccessibilitySize: Bool) -> Int {
        if isAccessibilitySize && width < 520 { return 2 }
        if width >= 960 { return 6 }
        if width >= 720 { return 5 }
        if width >= 520 { return 4 }
        return 3
    }

    // MARK: CollectionView Delegate

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.track(scrollView)
        refreshControl?.scrollViewDidScroll()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        refreshControl?.scrollViewWillEndDragging()
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard model.items.indices.contains(indexPath.item) else { return }
        openViewer(at: indexPath.item)
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if indexPath.item >= model.items.count - 12 {
            model.loadMoreIfNeeded()
        }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? RemotePhotoGridCell)?.cancelThumbnailLoad()
    }

    // MARK: Actions

    private func openViewer(at index: Int) {
        if searchField.isFirstResponder { _ = searchField.resignFirstResponder() }
        let viewer = RemotePhotoViewerViewController(model: model, initialIndex: index)
        viewer.presentShareFile = presentShareFile
        viewer.presentExportFile = presentExportFile
        navigationController?.pushViewController(viewer, animated: !RCMotion.reduceMotion)
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point),
              let cell = collectionView.cellForItem(at: indexPath),
              model.items.indices.contains(indexPath.item) else { return }
        let asset = model.items[indexPath.item]
        RCHaptics.play(.medium)
        RCMenu.present(menuSections(for: asset, index: indexPath.item, anchor: cell), from: cell)
    }

    private func menuSections(for asset: DeviceMediaAsset, index: Int, anchor: UIView) -> [RCMenuSection] {
        let primary: [RCMenuItem] = [
            RCMenuItem("Open", icon: asset.kind == .video ? .film : .image) { [weak self] in
                self?.openViewer(at: index)
            },
            RCMenuItem("Save to Photos", icon: .download) { [weak self] in
                self?.saveToPhotos(asset)
            },
            RCMenuItem("Share original", icon: .share) { [weak self] in
                self?.shareAsset(asset, sourceView: anchor)
            },
            RCMenuItem("Save to Files", icon: .fileDown) { [weak self] in
                self?.exportAsset(asset, sourceView: anchor)
            },
        ]
        var sections = [RCMenuSection(items: primary)]
        if model.canDelete && asset.isDeletable {
            sections.append(RCMenuSection(items: [
                RCMenuItem("Delete…", icon: .trash2, role: .destructive) { [weak self] in
                    self?.confirmDelete(asset)
                },
            ]))
        }
        return sections
    }

    private func accessibilityActions(for asset: DeviceMediaAsset, sourceView: UIView) -> [UIAccessibilityCustomAction] {
        var actions: [UIAccessibilityCustomAction] = [
            UIAccessibilityCustomAction(name: "Save to Photos") { [weak self] _ in
                self?.saveToPhotos(asset)
                return self != nil
            },
            UIAccessibilityCustomAction(name: "Share original") { [weak self] _ in
                self?.shareAsset(asset, sourceView: sourceView)
                return self != nil
            },
            UIAccessibilityCustomAction(name: "Save to Files") { [weak self] _ in
                self?.exportAsset(asset, sourceView: sourceView)
                return self != nil
            },
        ]
        if model.canDelete && asset.isDeletable {
            actions.append(UIAccessibilityCustomAction(name: "Delete") { [weak self] _ in
                self?.confirmDelete(asset)
                return self != nil
            })
        }
        return actions
    }

    private func saveToPhotos(_ asset: DeviceMediaAsset) {
        model.saveToPhotos(asset) { result in
            switch result {
            case .success:
                RCHaptics.play(.success)
                RCToast.show("Saved to Photos", message: asset.name, tone: .success, icon: .check, duration: 2.5)
            case let .failure(error):
                RCHaptics.play(.error)
                RCToast.show("Could not save to Photos", message: RemotePhotosModel.describe(error, fallback: "Save failed."), tone: .error, icon: .circleAlert, duration: 3.5)
            }
        }
    }

    private func shareAsset(_ asset: DeviceMediaAsset, sourceView: UIView) {
        model.downloadForExport(
            asset,
            onReady: { [weak self] tempFile in
                guard let self else { tempFile.remove(); return }
                let anchor = sourceView.window != nil ? sourceView : self.view!
                if let custom = self.presentShareFile {
                    custom(tempFile, self, anchor)
                } else {
                    self.model.fileStore.presentShareSheet(for: tempFile, from: self, sourceView: anchor)
                }
            },
            onFailure: { message in
                RCHaptics.play(.error)
                RCToast.show("Share failed", message: message, tone: .error, icon: .circleAlert, duration: 3.5)
            }
        )
    }

    private func exportAsset(_ asset: DeviceMediaAsset, sourceView: UIView) {
        model.downloadForExport(
            asset,
            onReady: { [weak self] tempFile in
                guard let self else { tempFile.remove(); return }
                let anchor = sourceView.window != nil ? sourceView : self.view!
                if let custom = self.presentExportFile {
                    custom(tempFile, self, anchor)
                } else {
                    self.model.fileStore.presentDocumentExport(for: tempFile, from: self, sourceView: anchor) { exported in
                        if exported {
                            RCToast.show("Saved to Files", tone: .success, icon: .check, duration: 2.0)
                        }
                    }
                }
            },
            onFailure: { message in
                RCHaptics.play(.error)
                RCToast.show("Download failed", message: message, tone: .error, icon: .circleAlert, duration: 3.5)
            }
        )
    }

    private func confirmDelete(_ asset: DeviceMediaAsset) {
        guard model.canDelete, asset.isDeletable else { return }
        let kindDescription = asset.isLivePhoto
            ? "Live Photo and its motion resource"
            : (asset.kind == .video ? "video" : "photo")
        RCDialog.present(
            title: "Delete \(asset.name)?",
            message: "This moves the \(kindDescription) to Recently Deleted on \(model.services.deviceName). It can be recovered there until Photos removes it permanently.",
            icon: .trash2,
            tone: .danger,
            actions: [
                RCDialogAction("Delete", style: .destructive) { [weak self] in
                    self?.performDelete(asset)
                },
                RCDialogAction("Cancel", style: .cancel),
            ],
            from: self
        )
    }

    private func performDelete(_ asset: DeviceMediaAsset) {
        let progress = RCDialog.presentProgress(title: "Deleting…", message: asset.name, from: self)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.model.deleteConfirmed(asset)
                progress.dismiss {
                    RCHaptics.play(.success)
                    RCToast.show("Moved to Recently Deleted", tone: .success, icon: .check, duration: 2.5)
                }
            } catch is CancellationError {
                progress.dismiss()
            } catch {
                let message = RemotePhotosModel.describe(error, fallback: "The item could not be moved to Recently Deleted.")
                progress.dismiss {
                    RCHaptics.play(.error)
                    RCToast.show("Delete failed", message: message, tone: .error, icon: .circleAlert, duration: 3.5)
                }
            }
        }
    }

    // MARK: Lifecycle

    @objc private func didEnterBackground() {
        model.suspendForBackground()
    }

    @objc private func willEnterForeground() {
        model.resumeFromBackground()
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let window = view.window else { return }
        let local = view.convert(endFrame, from: window.screen.coordinateSpace)
        let docked = local.intersects(view.bounds) && local.maxY >= view.bounds.maxY - 1
        let overlap = docked ? max(0, view.bounds.maxY - local.minY - view.safeAreaInsets.bottom) : 0
        guard abs(overlap - keyboardOverlap) > 0.5 else { return }
        keyboardOverlap = overlap
        view.setNeedsLayout()
    }

    private func tearDown() {
        NotificationCenter.default.removeObserver(self)
        renderer.cancelAll()
        model.end()
    }
}

// MARK: - Supporting grid views

@MainActor
private final class RemotePhotosNoticeBanner: RCView {
    var onRetry: (() -> Void)?

    private let label = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 2)
    private let retryButton = RCButton(title: "Retry", variant: .secondary, size: .small)

    override func setUp() {
        backgroundColor = RCColor.elevated
        applyCornerRadius(RCRadius.md)
        layer.borderWidth = RCLayout.hairline
        addSubview(label)
        retryButton.onTap = { [weak self] in self?.onRetry?() }
        addSubview(retryButton)
    }

    func configure(message: String) {
        guard label.text != message else { return }
        label.text = message
        setNeedsLayout()
    }

    override func updateAppearance() {
        backgroundColor = RCColor.elevated
        layer.borderColor = RCColor.lineStrong.cgColor(for: self)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let buttonFit = retryButton.sizeThatFits(CGSize(width: 120, height: 36))
        let textW = max(80, size.width - RCSpace.md * 3 - ceil(buttonFit.width))
        let textH = ceil(label.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        return CGSize(width: size.width, height: max(48, textH + RCSpace.md * 2))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let buttonFit = retryButton.sizeThatFits(CGSize(width: 120, height: 36))
        let bw = ceil(buttonFit.width)
        let bh = ceil(buttonFit.height)
        retryButton.frame = RCLayout.pixelAligned(CGRect(x: bounds.width - RCSpace.md - bw, y: (bounds.height - bh) / 2, width: bw, height: bh))
        let textW = max(40, retryButton.frame.minX - RCSpace.md * 2)
        let textH = ceil(label.sizeThatFits(CGSize(width: textW, height: bounds.height)).height)
        label.frame = RCLayout.pixelAligned(CGRect(x: RCSpace.md, y: (bounds.height - textH) / 2, width: textW, height: textH))
    }
}

@MainActor
private final class RemotePhotosFooterView: UICollectionReusableView {
    static let reuseIdentifier = "rc.remote.photos.footer"

    enum State {
        case hidden
        case loading
        case more(loaded: Int, total: Int)
        case failed(String)
    }

    private let spinner = RCSpinner(diameter: 20, lineWidth: 2)
    private let button = RCButton(title: "Load more", variant: .secondary, size: .small)
    private var action: (() -> Void)?
    private(set) var stateDescription = "hidden"

    override init(frame: CGRect) {
        super.init(frame: frame)
        spinner.tintColor = RCColor.accent
        addSubview(spinner)
        button.onTap = { [weak self] in self?.action?() }
        addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func configure(_ state: State, onRetry: (() -> Void)?) {
        action = onRetry
        switch state {
        case .hidden: stateDescription = "hidden"
        case .loading: stateDescription = "loading"
        case .more: stateDescription = "more"
        case .failed: stateDescription = "failed"
        }
        switch state {
        case .hidden:
            spinner.stopAnimating()
            spinner.isHidden = true
            button.isHidden = true
        case .loading:
            spinner.isHidden = false
            spinner.startAnimating()
            button.isHidden = true
        case let .more(loaded, total):
            spinner.stopAnimating()
            spinner.isHidden = true
            button.title = "Load more · \(loaded) of \(total)"
            button.isHidden = false
        case .failed:
            spinner.stopAnimating()
            spinner.isHidden = true
            button.title = "Try loading more again"
            button.isHidden = false
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side: CGFloat = 20
        spinner.frame = RCLayout.pixelAligned(CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side))
        if !button.isHidden {
            let maxW = max(120, bounds.width - RCLayout.gutter * 2)
            let fit = button.sizeThatFits(CGSize(width: maxW, height: 44))
            let w = min(maxW, ceil(fit.width))
            let h = ceil(fit.height)
            button.frame = RCLayout.pixelAligned(CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h))
        }
    }
}
