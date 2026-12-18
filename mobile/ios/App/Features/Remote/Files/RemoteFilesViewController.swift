import Combine
import RctlRealtime
import UIKit

/// Native Files browser for direct LAN sessions (pushed from Session Controls → Tools).
@MainActor
final class RemoteFilesViewController: RCViewController, UIScrollViewDelegate {
    let model: RemoteFilesModel
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }

    private let topBar = RCTopBar()
    private let upButton = RCIconButton(icon: .folderUp, variant: .plain, diameter: 40, accessibilityLabel: "Parent folder")
    private let uploadButton = RCIconButton(icon: .upload, variant: .plain, diameter: 40, accessibilityLabel: "Upload file")
    private let moreButton = RCIconButton(icon: .ellipsis, variant: .plain, diameter: 40, accessibilityLabel: "Folder options")

    private let breadcrumbBar = RemoteBreadcrumbBarView()
    private let searchField = RCSearchField(placeholder: "Filter folder")
    private let transferBanner = RemoteTransferBannerView()

    private lazy var collectionList: RCCollectionList<RemoteFileRowItem> = {
        RCCollectionList { item in
            RemoteFilePresentation.rowContent(for: item)
        }
    }()

    private lazy var retryButton: RCButton = {
        let button = RCButton(title: "Try again", icon: .refreshCw, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "files-retry"
        button.onTap = { [weak self] in self?.model.retry() }
        return button
    }()

    private lazy var clearFilterButton: RCButton = {
        let button = RCButton(title: "Clear filter", icon: .x, variant: .secondary, size: .medium)
        button.accessibilityIdentifier = "files-clear-filter"
        button.onTap = { [weak self] in
            self?.searchField.text = ""
            self?.model.setSearchQuery("")
        }
        return button
    }()

    private lazy var emptyState = RCEmptyStateView(icon: .folder, title: "", message: "")
    private var refreshControl: RCRefreshControl?
    private var keyboardOverlap: CGFloat = 0
    private var didStart = false
    private var lastAppliedRevision: Int = -1
    private var lastAppliedPhase: RemoteFilesPhase?
    private var lastAppliedCanWrite: Bool?
    private var lastAppliedVisibleCount: Int = 0
    private var lastBreadcrumbPath: String?
    private var uploadStageTask: Task<Void, Never>?

    /// Testable seams for system pickers/share sheets.
    var presentImportPicker: (@MainActor (_ presenter: UIViewController, _ sourceView: UIView, _ onPick: @escaping @MainActor (URL) -> Void) -> Void)?
    var presentShareFile: (@MainActor (_ file: RemoteTempFile, _ presenter: UIViewController, _ sourceView: UIView) -> Void)?
    var presentExportFile: (@MainActor (_ file: RemoteTempFile, _ presenter: UIViewController, _ sourceView: UIView) -> Void)?

    init(model: RemoteFilesModel) {
        self.model = model
        super.init(chrome: .stage)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = RCColor.background

        topBar.title = "Files"
        topBar.showsBackButton = true
        topBar.showsTitleAtRest = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }

        upButton.accessibilityIdentifier = "files-up"
        upButton.onTap = { [weak self] in
            RCHaptics.play(.light)
            self?.model.navigateUp()
        }
        uploadButton.accessibilityIdentifier = "files-upload"
        uploadButton.onTap = { [weak self] in
            self?.beginUploadFlow()
        }
        moreButton.accessibilityIdentifier = "files-more"
        RCMenu.attach(to: moreButton, alignment: .trailing) { [weak self] in
            self?.moreMenuSections() ?? []
        }
        topBar.trailingViews = [upButton, uploadButton, moreButton]

        breadcrumbBar.accessibilityIdentifier = "files-breadcrumbs"
        breadcrumbBar.onSelectPath = { [weak self] path in
            self?.model.navigate(to: path)
        }

        searchField.accessibilityLabel = "Filter files in current folder"
        searchField.accessibilityIdentifier = "files-search"
        searchField.onChange = { [weak self] query in
            self?.model.setSearchQuery(query)
        }

        transferBanner.isHidden = true
        transferBanner.onCancel = { [weak self] in
            self?.model.cancelActiveTransfer()
            RCToast.show("Transfer cancelled", tone: .info, duration: 2.0)
        }

        collectionList.collectionView.contentInsetAdjustmentBehavior = .never
        collectionList.collectionView.accessibilityIdentifier = "files-list"
        collectionList.scrollDelegate = self
        collectionList.footerState = .end
        collectionList.onSelect = { [weak self] item in
            self?.handleRowTap(item)
        }
        collectionList.accessibilityActionsProvider = { [weak self] item in
            self?.accessibilityActions(for: item) ?? []
        }
        refreshControl = collectionList.attachRefreshControl { [weak self] in
            await self?.model.refresh()
        }

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleRowLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        collectionList.collectionView.addGestureRecognizer(longPress)

        view.addSubview(collectionList)
        view.addSubview(breadcrumbBar)
        view.addSubview(searchField)
        view.addSubview(transferBanner)
        view.addSubview(topBar)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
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
        if model.canNavigateUp {
            model.navigateUp()
            return true
        }
        navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        return true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutChromeAndList()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.track(scrollView)
    }

    // MARK: Render & Layout

    private func render() {
        let currentName = DeviceFilePath.lastComponent(of: model.currentPath)
        topBar.title = currentName == "/" ? "Files" : currentName
        upButton.isEnabled = model.canNavigateUp && !isUnavailablePhase
        uploadButton.isEnabled = model.canWrite && !isUnavailablePhase
        moreButton.isEnabled = !isUnavailablePhase

        let hideControls = isUnavailablePhase
        breadcrumbBar.isHidden = hideControls
        searchField.isHidden = hideControls
        if !hideControls {
            if lastBreadcrumbPath != model.currentPath {
                lastBreadcrumbPath = model.currentPath
                breadcrumbBar.setPath(model.currentPath)
            }
            if searchField.text != model.searchQuery {
                searchField.text = model.searchQuery
            }
        }
        let wasBannerHidden = transferBanner.isHidden
        transferBanner.apply(model.activeTransfer)

        let listNeedsUpdate = lastAppliedRevision != model.visibleItemsRevision
            || lastAppliedPhase != model.phase
            || lastAppliedCanWrite != model.canWrite

        if listNeedsUpdate {
            lastAppliedRevision = model.visibleItemsRevision
            lastAppliedPhase = model.phase
            lastAppliedCanWrite = model.canWrite

            switch model.phase {
            case .loading:
                collectionList.emptyStateView = nil
                if !collectionList.isShowingSkeleton {
                    collectionList.showSkeleton(rows: 6, animated: false)
                }
                lastAppliedVisibleCount = 0

            case let .unavailable(block):
                emptyState.icon = .wifiOff
                emptyState.update(title: block.shortLabel, message: block.message)
                emptyState.setActions([])
                collectionList.emptyStateView = emptyState
                collectionList.apply(items: [], animated: false)
                lastAppliedVisibleCount = 0

            case let .failed(message, _):
                emptyState.icon = .circleAlert
                emptyState.update(title: "Could not load folder", message: message)
                emptyState.setActions([retryButton])
                collectionList.emptyStateView = emptyState
                collectionList.apply(items: [], animated: false)
                lastAppliedVisibleCount = 0

            case .loaded:
                if model.visibleItems.isEmpty {
                    if !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        emptyState.icon = .search
                        emptyState.update(
                            title: "No matching items",
                            message: "Nothing in \(model.currentPath) matches \"\(model.searchQuery)\"."
                        )
                        emptyState.setActions([clearFilterButton])
                    } else {
                        emptyState.icon = .folderOpen
                        emptyState.update(
                            title: "Folder is empty",
                            message: "\(model.currentPath) has no files or subfolders."
                        )
                        emptyState.setActions([])
                    }
                    collectionList.emptyStateView = emptyState
                } else {
                    collectionList.emptyStateView = nil
                }
                let nextCount = model.visibleItems.count
                let shouldAnimate = nextCount <= 200 && lastAppliedVisibleCount <= 200
                collectionList.apply(items: model.visibleItems, animated: shouldAnimate)
                lastAppliedVisibleCount = nextCount
            }
        }

        if listNeedsUpdate || wasBannerHidden != transferBanner.isHidden || !transferBanner.isHidden {
            view.setNeedsLayout()
        }
    }

    private var isUnavailablePhase: Bool {
        if case .unavailable = model.phase { return true }
        return false
    }

    private func layoutChromeAndList() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        let topBarHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topBarHeight)

        let column = RCLayout.columnInset(width: bounds.width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let columnWidth = max(120, bounds.width - column.left - column.right)
        var y = topBarHeight + RCSpace.xs

        if !breadcrumbBar.isHidden {
            let h = ceil(breadcrumbBar.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
            breadcrumbBar.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: y, width: columnWidth, height: h))
            y = breadcrumbBar.frame.maxY + RCSpace.xs
        }
        if !searchField.isHidden {
            let h = ceil(searchField.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
            searchField.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: y, width: columnWidth, height: h))
            y = searchField.frame.maxY + RCSpace.sm
        }
        if !transferBanner.isHidden {
            let h = ceil(transferBanner.sizeThatFits(CGSize(width: columnWidth, height: .greatestFiniteMagnitude)).height)
            transferBanner.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: y, width: columnWidth, height: h))
            y = transferBanner.frame.maxY + RCSpace.sm
        }

        let listHeight = max(0, bounds.height - y)
        collectionList.frame = CGRect(x: 0, y: y, width: bounds.width, height: listHeight)
        let bottomInset = view.safeAreaInsets.bottom + keyboardOverlap + RCSpace.lg
        if abs(collectionList.collectionView.contentInset.bottom - bottomInset) > 0.5 {
            collectionList.collectionView.contentInset.bottom = bottomInset
            collectionList.collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
        }
    }

    // MARK: Actions

    private func handleRowTap(_ item: RemoteFileRowItem) {
        if searchField.isFirstResponder { _ = searchField.resignFirstResponder() }
        if item.isDirectory {
            model.navigate(to: item.fullPath)
            return
        }
        presentFileDetail(item)
    }

    private func presentFileDetail(_ item: RemoteFileRowItem) {
        let sheet = RemoteFileDetailSheetController(item: item, canWrite: model.canWrite)
        sheet.onDownloadShare = { [weak self] in
            self?.startDownload(item, destination: .share, sourceView: self?.view ?? UIView())
        }
        sheet.onSaveToFiles = { [weak self] in
            self?.startDownload(item, destination: .exportToFiles, sourceView: self?.view ?? UIView())
        }
        sheet.onCopyPath = { [weak self] in
            self?.copyPath(item.fullPath)
        }
        sheet.onDelete = { [weak self] in
            self?.confirmDelete(item)
        }
        RCSheet.present(sheet, from: self, detents: [.fitting, .large])
    }

    private func startDownload(_ item: RemoteFileRowItem, destination: RemoteFilesDownloadDestination, sourceView: UIView) {
        model.download(
            item,
            destination: destination,
            onReady: { [weak self] tempFile, target in
                guard let self else { tempFile.remove(); return }
                let anchor = sourceView.window != nil ? sourceView : self.view!
                switch target {
                case .share:
                    if let custom = self.presentShareFile {
                        custom(tempFile, self, anchor)
                    } else {
                        self.model.fileStore.presentShareSheet(for: tempFile, from: self, sourceView: anchor)
                    }
                case .exportToFiles:
                    if let custom = self.presentExportFile {
                        custom(tempFile, self, anchor)
                    } else {
                        self.model.fileStore.presentDocumentExport(for: tempFile, from: self, sourceView: anchor) { exported in
                            if exported {
                                RCToast.show("Saved to Files", tone: .success, icon: .check, duration: 2.0)
                            }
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

    private func beginUploadFlow() {
        guard model.canWrite else {
            if let block = model.services.availability(of: .filesWrite).block {
                RCToast.show("Upload unavailable", message: block.message, tone: .warning, duration: 3.0)
            }
            return
        }
        let targetDirectory = model.currentPath
        let handlePick: @MainActor (URL) -> Void = { [weak self] pickedURL in
            self?.prepareUpload(from: pickedURL, into: targetDirectory)
        }
        if let custom = presentImportPicker {
            custom(self, uploadButton, handlePick)
        } else {
            RemoteTransferFileStore.presentDocumentImport(from: self, sourceView: uploadButton, onPick: handlePick)
        }
    }

    private func prepareUpload(from pickedURL: URL, into directory: String) {
        let filename = DeviceFilePath.safeLocalFilename(for: pickedURL.lastPathComponent, fallback: "upload")
        guard let destination = DeviceFilePath.join(directory, filename) else {
            RCToast.show("Upload failed", message: RemoteFilesError.invalidPath.localizedDescription, tone: .error, duration: 3.0)
            return
        }

        // Copy out of the system inbox / security-scoped URL into an owner-only
        // temp file off the main thread so large uploads never stall UIKit.
        uploadStageTask?.cancel()
        let fileStore = model.fileStore
        uploadStageTask = Task { [weak self] in
            let stagedResult: Result<RemoteTempFile, Error> = await Task.detached(priority: .userInitiated) {
                let scoped = pickedURL.startAccessingSecurityScopedResource()
                defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }
                do {
                    try Task.checkCancellation()
                    let temp = try fileStore.makeFile(forRemoteName: filename, fallback: "upload")
                    do {
                        try FileManager.default.removeItem(at: temp.url)
                        try FileManager.default.copyItem(at: pickedURL, to: temp.url)
                        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.url.path)
                        if Task.isCancelled {
                            fileStore.remove(temp)
                            throw CancellationError()
                        }
                        return .success(temp)
                    } catch {
                        fileStore.remove(temp)
                        throw error
                    }
                } catch {
                    return .failure(error)
                }
            }.value

            guard let self else {
                if case let .success(temp) = stagedResult { fileStore.remove(temp) }
                return
            }
            self.uploadStageTask = nil
            let staged: RemoteTempFile
            switch stagedResult {
            case let .success(temp):
                guard !Task.isCancelled else {
                    fileStore.remove(temp)
                    return
                }
                staged = temp
            case let .failure(error):
                if !(error is CancellationError) {
                    RCToast.show("Could not read selected file", tone: .error, icon: .circleAlert, duration: 3.0)
                }
                return
            }

            let startUpload: @MainActor () -> Void = { [weak self] in
                guard let self else { staged.remove(); return }
                self.model.upload(localFile: staged.url, to: destination, displayName: filename, cleanupLocalFile: false) { [weak self] result in
                    self?.model.fileStore.remove(staged)
                    switch result {
                    case let .success(bytes):
                        RCHaptics.play(.success)
                        RCToast.show("Uploaded \(filename)", message: RemoteFormatters.byteCount(bytes), tone: .success, icon: .check, duration: 2.5)
                    case let .failure(error):
                        RCHaptics.play(.error)
                        RCToast.show("Upload failed", message: RemoteFilesModel.describe(error, fallback: "Could not upload \(filename)."), tone: .error, icon: .circleAlert, duration: 3.5)
                    }
                }
            }

            if directory == self.model.currentPath, self.model.hasEntryNamed(filename) {
                RCDialog.present(
                    title: "Replace \"\(filename)\"?",
                    message: "A file already exists at \(destination). Uploading will overwrite it on \(self.model.services.deviceName).",
                    icon: .upload,
                    tone: .accent,
                    actions: [
                        RCDialogAction("Replace", style: .primary) { startUpload() },
                        RCDialogAction("Cancel", style: .cancel) { [weak self] in
                            self?.model.fileStore.remove(staged)
                        },
                    ],
                    from: self
                )
            } else {
                startUpload()
            }
        }
    }

    private func confirmDelete(_ item: RemoteFileRowItem) {
        guard model.canWrite else { return }
        let kind = item.isDirectory ? "folder" : "file"
        RCDialog.present(
            title: "Delete \(kind)?",
            message: "This permanently removes \(item.fullPath) from \(model.services.deviceName).",
            icon: .trash2,
            tone: .danger,
            actions: [
                RCDialogAction("Delete", style: .destructive) { [weak self] in
                    self?.performDelete(item)
                },
                RCDialogAction("Cancel", style: .cancel),
            ],
            from: self
        )
    }

    private func performDelete(_ item: RemoteFileRowItem) {
        let progress = RCDialog.presentProgress(title: "Deleting…", message: item.name, from: self)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.model.deleteConfirmed(at: item.fullPath)
                progress.dismiss {
                    RCHaptics.play(.success)
                    RCToast.show("Deleted \(item.name)", tone: .success, icon: .check, duration: 2.0)
                }
            } catch is CancellationError {
                progress.dismiss()
            } catch {
                let message = RemoteFilesModel.describe(error, fallback: "Could not delete \(item.name).")
                progress.dismiss {
                    RCHaptics.play(.error)
                    RCToast.show("Delete failed", message: message, tone: .error, icon: .circleAlert, duration: 3.5)
                }
            }
        }
    }

    private func copyPath(_ path: String) {
        UIPasteboard.general.string = path
        RCHaptics.play(.light)
        RCToast.show("Path copied", message: path, tone: .info, icon: .clipboardCheck, duration: 2.0)
    }

    // MARK: Menus and VoiceOver actions

    private func moreMenuSections() -> [RCMenuSection] {
        let roots = DeviceFilePath.commonRoots.map { root in
            RCMenuItem(
                root.title,
                subtitle: root.path,
                icon: .folder,
                isChecked: model.currentPath == root.path
            ) { [weak self] in
                self?.model.navigate(to: root.path)
            }
        }
        let sorts = RemoteFilesSort.allCases.map { sort in
            RCMenuItem(
                sort.title,
                icon: .arrowUpDown,
                isChecked: model.sortOrder == sort
            ) { [weak self] in
                self?.model.setSortOrder(sort)
            }
        }
        let actions = [
            RCMenuItem("Refresh", icon: .refreshCw) { [weak self] in
                guard let self else { return }
                Task { await self.model.refresh() }
            },
            RCMenuItem("Copy folder path", subtitle: model.currentPath, icon: .copy) { [weak self] in
                guard let self else { return }
                self.copyPath(self.model.currentPath)
            },
        ]
        return [
            RCMenuSection(title: "Jump to", items: roots),
            RCMenuSection(title: "Sort", items: sorts),
            RCMenuSection(items: actions),
        ]
    }

    @objc private func handleRowLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: collectionList.collectionView)
        guard let indexPath = collectionList.collectionView.indexPathForItem(at: point),
              let cell = collectionList.collectionView.cellForItem(at: indexPath),
              model.visibleItems.indices.contains(indexPath.item) else { return }
        let item = model.visibleItems[indexPath.item]
        RCHaptics.play(.medium)
        RCMenu.present(rowMenuSections(for: item, anchor: cell), from: cell)
    }

    private func rowMenuSections(for item: RemoteFileRowItem, anchor: UIView) -> [RCMenuSection] {
        var primary: [RCMenuItem] = []
        if item.isDirectory {
            primary.append(RCMenuItem("Open folder", icon: .folderOpen) { [weak self] in
                self?.model.navigate(to: item.fullPath)
            })
        } else {
            primary.append(RCMenuItem("Download and share", icon: .share) { [weak self] in
                self?.startDownload(item, destination: .share, sourceView: anchor)
            })
            primary.append(RCMenuItem("Save to Files", icon: .download) { [weak self] in
                self?.startDownload(item, destination: .exportToFiles, sourceView: anchor)
            })
        }
        primary.append(RCMenuItem("Copy path", icon: .copy) { [weak self] in
            self?.copyPath(item.fullPath)
        })

        var sections = [RCMenuSection(items: primary)]
        if model.canWrite {
            sections.append(RCMenuSection(items: [
                RCMenuItem("Delete…", icon: .trash2, role: .destructive) { [weak self] in
                    self?.confirmDelete(item)
                },
            ]))
        }
        return sections
    }

    private func accessibilityActions(for item: RemoteFileRowItem) -> [UIAccessibilityCustomAction] {
        var actions: [UIAccessibilityCustomAction] = []
        if !item.isDirectory {
            actions.append(UIAccessibilityCustomAction(name: "Download and share") { [weak self] _ in
                guard let self else { return false }
                self.startDownload(item, destination: .share, sourceView: self.view)
                return true
            })
            actions.append(UIAccessibilityCustomAction(name: "Save to Files") { [weak self] _ in
                guard let self else { return false }
                self.startDownload(item, destination: .exportToFiles, sourceView: self.view)
                return true
            })
        }
        actions.append(UIAccessibilityCustomAction(name: "Copy path") { [weak self] _ in
            self?.copyPath(item.fullPath)
            return self != nil
        })
        if model.canWrite {
            actions.append(UIAccessibilityCustomAction(name: "Delete") { [weak self] _ in
                self?.confirmDelete(item)
                return self != nil
            })
        }
        return actions
    }

    // MARK: Lifecycle & keyboard

    @objc private func didEnterBackground() {
        uploadStageTask?.cancel()
        uploadStageTask = nil
        model.suspendForBackground()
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
        uploadStageTask?.cancel()
        uploadStageTask = nil
        renderer.cancelAll()
        model.end()
    }
}
