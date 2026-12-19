import AVFoundation
import AVKit
import Combine
import RctlRealtime
import UIKit

/// Full-screen Photos viewer on the dark stage: horizontal swipe between items,
/// pinch/double-tap zoom for photos, streamed `AVPlayer` playback for videos and
/// Live Photos (respecting the 250 MB preview bound), animated GIF playback
/// (50 MB bound), Save to Photos, Share, Save to Files, and confirmed Delete.
@MainActor
final class RemotePhotoViewerViewController: RCViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    override var allowsInteractivePop: Bool { false }

    let model: RemotePhotosModel
    private(set) var currentIndex: Int

    private let topBar = RCTopBar()
    private let subtitleLabel = RCLabel(style: .caption, color: RCColor.textSecondary, lines: 1, alignment: .center)
    private let transferBanner = RemoteTransferBannerView()
    private let pagingLayout = UICollectionViewFlowLayout()
    private let collectionView: UICollectionView
    private let bottomBar = UIView()
    private let bottomHairline = CALayer()
    private let saveButton = RCIconButton(icon: .download, variant: .stage, diameter: 44, accessibilityLabel: "Save to Photos")
    private let shareButton = RCIconButton(icon: .share, variant: .stage, diameter: 44, accessibilityLabel: "Share original")
    private let exportButton = RCIconButton(icon: .fileDown, variant: .stage, diameter: 44, accessibilityLabel: "Save to Files")
    private let deleteButton = RCIconButton(icon: .trash2, variant: .stage, diameter: 44, accessibilityLabel: "Delete")

    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private var playbackTask: Task<Void, Never>?
    private var playbackTempFile: RemoteTempFile?
    private var playbackBannerState: RemoteTransferBannerView.State?
    private weak var activePlayerController: AVPlayerViewController?
    private var playerFailureCancellable: AnyCancellable?
    private var hasScrolledToInitialIndex = false
    private var lastPagerSize: CGSize = .zero
    private var lastReloadedItemsRevision: Int = -1
    private var lastReloadedGeneration: Int = -1
    private var lastChromeAssetID: String?
    private var lastChromeCanDelete: Bool?
    private(set) var pagerReloadCountForTesting: Int = 0

    /// Testable seams for share/export/player presentation.
    var presentShareFile: (@MainActor (_ file: RemoteTempFile, _ presenter: UIViewController, _ sourceView: UIView) -> Void)?
    var presentExportFile: (@MainActor (_ file: RemoteTempFile, _ presenter: UIViewController, _ sourceView: UIView) -> Void)?

    init(model: RemotePhotosModel, initialIndex: Int) {
        self.model = model
        self.currentIndex = max(0, min(initialIndex, max(0, model.items.count - 1)))
        pagingLayout.scrollDirection = .horizontal
        pagingLayout.minimumLineSpacing = 0
        pagingLayout.minimumInteritemSpacing = 0
        self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: pagingLayout)
        super.init(chrome: .stage)
    }

    var currentAsset: DeviceMediaAsset? {
        guard model.items.indices.contains(currentIndex) else { return nil }
        return model.items[currentIndex]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = RCColor.stage

        topBar.isOverlayStyle = true
        topBar.showsBackButton = true
        topBar.showsTitleAtRest = true
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }

        subtitleLabel.usesMonospacedDigits = true
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.isUserInteractionEnabled = false

        collectionView.backgroundColor = RCColor.stage
        collectionView.isPagingEnabled = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(RemotePhotoViewerPageCell.self, forCellWithReuseIdentifier: RemotePhotoViewerPageCell.reuseIdentifier)
        collectionView.accessibilityIdentifier = "photos-viewer-pager"

        transferBanner.isHidden = true
        transferBanner.onCancel = { [weak self] in
            self?.cancelAnyTransfer()
        }

        bottomBar.backgroundColor = UIColor(white: 0.06, alpha: 0.94)
        bottomHairline.backgroundColor = RCColor.line.cgColor(for: view)
        bottomBar.layer.addSublayer(bottomHairline)

        saveButton.accessibilityIdentifier = "photo-viewer-save"
        saveButton.onTap = { [weak self] in self?.saveCurrentAsset() }
        shareButton.accessibilityIdentifier = "photo-viewer-share"
        shareButton.onTap = { [weak self] in self?.shareCurrentAsset() }
        exportButton.accessibilityIdentifier = "photo-viewer-export"
        exportButton.onTap = { [weak self] in self?.exportCurrentAsset() }
        deleteButton.accessibilityIdentifier = "photo-viewer-delete"
        deleteButton.tintColor = RCColor.dangerText
        deleteButton.onTap = { [weak self] in self?.confirmDeleteCurrentAsset() }

        for button in [saveButton, shareButton, exportButton, deleteButton] {
            bottomBar.addSubview(button)
        }

        view.addSubview(collectionView)
        view.addSubview(topBar)
        view.addSubview(subtitleLabel)
        view.addSubview(transferBanner)
        view.addSubview(bottomBar)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )

        renderer.observe(model)
        renderer.renderNow()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutViewer()
        if !hasScrolledToInitialIndex, collectionView.bounds.width > 0, model.items.indices.contains(currentIndex) {
            hasScrolledToInitialIndex = true
            let offset = CGPoint(x: CGFloat(currentIndex) * collectionView.bounds.width, y: 0)
            collectionView.setContentOffset(offset, animated: false)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        releaseDismissedPlayer()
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
        navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        return true
    }

    // MARK: Render & Layout

    private func render() {
        if model.items.isEmpty {
            navigationController?.popViewController(animated: !RCMotion.reduceMotion)
            return
        }
        if currentIndex >= model.items.count {
            currentIndex = max(0, model.items.count - 1)
        }
        let needsReload = model.itemsRevision != lastReloadedItemsRevision
            || model.generation != lastReloadedGeneration
        if needsReload {
            lastReloadedItemsRevision = model.itemsRevision
            lastReloadedGeneration = model.generation
            pagerReloadCountForTesting &+= 1
            collectionView.reloadData()
            if hasScrolledToInitialIndex, collectionView.bounds.width > 0 {
                let expectedX = CGFloat(currentIndex) * collectionView.bounds.width
                if abs(collectionView.contentOffset.x - expectedX) > 1 {
                    collectionView.setContentOffset(CGPoint(x: expectedX, y: 0), animated: false)
                }
            }
        }
        updateChromeForCurrentAsset()
    }

    private func updateChromeForCurrentAsset() {
        guard let asset = currentAsset else { return }
        let assetChanged = lastChromeAssetID != asset.id
        let deleteChanged = lastChromeCanDelete != model.canDelete
        if assetChanged {
            lastChromeAssetID = asset.id
            topBar.title = asset.name
            var details = [RemoteFormatters.mediaDate(asset.created), RemoteFormatters.byteCount(asset.size)]
            if asset.isLivePhoto { details.append("Live Photo") }
            else if asset.isAnimated { details.append("GIF") }
            else if asset.kind == .video, let duration = asset.duration, duration > 0 {
                details.append(RemoteFormatters.duration(duration))
            }
            subtitleLabel.text = details.joined(separator: " · ")
        }
        if assetChanged || deleteChanged {
            lastChromeCanDelete = model.canDelete
            deleteButton.isHidden = !(model.canDelete && asset.isDeletable)
        }
        let wasBannerHidden = transferBanner.isHidden
        transferBanner.apply(playbackBannerState ?? model.activeTransfer)
        if assetChanged || deleteChanged || wasBannerHidden != transferBanner.isHidden || !transferBanner.isHidden {
            view.setNeedsLayout()
        }
    }

    private func layoutViewer() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        let topBarHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topBarHeight)

        let subtitleHeight = ceil(subtitleLabel.sizeThatFits(CGSize(width: bounds.width - RCLayout.gutter * 2, height: 24)).height)
        subtitleLabel.frame = RCLayout.pixelAligned(CGRect(
            x: RCLayout.gutter,
            y: topBarHeight - 2,
            width: bounds.width - RCLayout.gutter * 2,
            height: subtitleHeight
        ))

        let bottomHeight: CGFloat = 56 + view.safeAreaInsets.bottom
        bottomBar.frame = CGRect(x: 0, y: bounds.height - bottomHeight, width: bounds.width, height: bottomHeight)
        withoutImplicitAnimations {
            bottomHairline.frame = CGRect(x: 0, y: 0, width: bottomBar.bounds.width, height: RCLayout.hairline)
        }

        let visibleButtons = [saveButton, shareButton, exportButton, deleteButton].filter { !$0.isHidden }
        let slotWidth = min(bounds.width, RCLayout.maxContentWidth)
        let barStart = (bounds.width - slotWidth) / 2
        let spacing = visibleButtons.count > 1 ? (slotWidth - CGFloat(visibleButtons.count) * 44 - RCLayout.gutter * 2) / CGFloat(visibleButtons.count - 1) : 0
        let buttonY: CGFloat = 6
        for (idx, button) in visibleButtons.enumerated() {
            let x = visibleButtons.count == 1
                ? (bounds.width - 44) / 2
                : barStart + RCLayout.gutter + CGFloat(idx) * (44 + max(12, spacing))
            button.frame = RCLayout.pixelAligned(CGRect(x: x, y: buttonY, width: 44, height: 44))
        }

        let contentTop = subtitleLabel.frame.maxY + RCSpace.xs
        let contentBottom = bottomBar.frame.minY
        let pagerFrame = CGRect(x: 0, y: contentTop, width: bounds.width, height: max(1, contentBottom - contentTop))
        if pagerFrame.size != lastPagerSize {
            lastPagerSize = pagerFrame.size
            collectionView.frame = pagerFrame
            pagingLayout.itemSize = pagerFrame.size
            pagingLayout.invalidateLayout()
            if hasScrolledToInitialIndex {
                collectionView.setContentOffset(CGPoint(x: CGFloat(currentIndex) * pagerFrame.width, y: 0), animated: false)
            }
        } else {
            collectionView.frame = pagerFrame
        }

        if !transferBanner.isHidden {
            let column = RCLayout.columnInset(width: bounds.width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxFormWidth)
            let w = max(120, bounds.width - column.left - column.right)
            let h = ceil(transferBanner.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height)
            transferBanner.frame = RCLayout.pixelAligned(CGRect(x: column.left, y: contentTop + RCSpace.sm, width: w, height: h))
        }
    }

    // MARK: Pager DataSource & Delegate

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        model.items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: RemotePhotoViewerPageCell.reuseIdentifier,
            for: indexPath
        ) as! RemotePhotoViewerPageCell
        let asset = model.items[indexPath.item]
        let screenPixels = Int(max(UIScreen.main.bounds.width, UIScreen.main.bounds.height) * UIScreen.main.scale)
        cell.configure(
            asset: asset,
            generation: model.generation,
            previewMaxPixels: min(2_048, max(1_024, screenPixels)),
            cache: model.thumbnailCache,
            service: model.service,
            onPlayAction: { [weak self] in
                self?.playMedia(for: asset)
            }
        )
        return cell
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        syncCurrentIndexFromScroll()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { syncCurrentIndexFromScroll() }
    }

    private func syncCurrentIndexFromScroll() {
        let width = collectionView.bounds.width
        guard width > 0 else { return }
        let next = max(0, min(model.items.count - 1, Int((collectionView.contentOffset.x / width).rounded())))
        if next != currentIndex {
            cancelPlaybackTransfer()
            currentIndex = next
            updateChromeForCurrentAsset()
            if currentIndex >= model.items.count - 4 {
                model.loadMoreIfNeeded()
            }
        }
    }

    // MARK: Media playback (Video, Live Photo motion, Animated GIF)

    private func playMedia(for asset: DeviceMediaAsset) {
        if asset.exceedsPreviewLimit {
            RCToast.show(
                "Original is too large to preview",
                message: RemotePhotosError.previewTooLarge(asset.playableSize).localizedDescription,
                tone: .warning,
                duration: 3.5
            )
            return
        }
        cancelPlaybackTransfer()

        let isMotionVideo = asset.kind == .video || (asset.isLivePhoto && asset.motionPath != nil)
        let remoteName = (asset.isLivePhoto ? asset.motionName : nil) ?? asset.name
        let maxBytes = isMotionVideo ? Int(DeviceMediaLimits.maxVideoPreviewBytes) : Int(DeviceMediaLimits.maxAnimatedPreviewBytes)
        let expectedFallback = asset.playableSize > 0 ? asset.playableSize : nil

        let tempFile: RemoteTempFile
        do {
            tempFile = try model.fileStore.makeFile(forRemoteName: remoteName)
        } catch {
            RCToast.show("Could not prepare playback cache", tone: .error, duration: 3.0)
            return
        }
        playbackTempFile = tempFile
        playbackBannerState = RemoteTransferBannerView.State(
            icon: asset.isAnimated ? .image : .film,
            title: "Loading \(remoteName)",
            detail: expectedFallback.map { "0 B of \(RemoteFormatters.byteCount($0))" } ?? "Starting…",
            fraction: expectedFallback != nil ? 0 : nil,
            cancellable: true
        )
        updateChromeForCurrentAsset()

        let service = model.service
        let useMotion = asset.isLivePhoto && asset.motionPath != nil
        let onProgress: @Sendable (Int64, Int64?) -> Void = { [weak self] received, expected in
            let total = expected ?? expectedFallback
            let progress = RemoteFormatters.transferProgress(completed: received, total: total)
            Task { @MainActor [weak self] in
                guard let self, self.playbackTempFile == tempFile else { return }
                self.playbackBannerState = RemoteTransferBannerView.State(
                    icon: asset.isAnimated ? .image : .film,
                    title: "Loading \(remoteName)",
                    detail: progress.detail,
                    fraction: progress.fraction,
                    cancellable: true
                )
                self.updateChromeForCurrentAsset()
            }
        }
        playbackTask = Task { [weak self] in
            do {
                _ = try await service.downloadOriginal(
                    asset: asset,
                    motionResource: useMotion,
                    to: tempFile.url,
                    maxBytes: maxBytes,
                    progress: onProgress
                )
                guard !Task.isCancelled, let self else {
                    self?.model.fileStore.remove(tempFile)
                    return
                }
                self.playbackBannerState = nil
                self.updateChromeForCurrentAsset()

                if isMotionVideo {
                    self.playbackTask = nil
                    self.presentVideoPlayer(file: tempFile)
                    return
                }
                // `playbackTask` stays set while decoding so paging away or
                // closing cancels the decode too.
                let animated = await Self.decodeAnimation(at: tempFile.url)
                self.cleanupPlaybackTempFile(tempFile)
                guard !Task.isCancelled, self.currentAsset?.id == asset.id else { return }
                if let animated,
                   let cell = self.collectionView.cellForItem(at: IndexPath(item: self.currentIndex, section: 0)) as? RemotePhotoViewerPageCell {
                    cell.showAnimatedImage(animated)
                } else {
                    RCToast.show("Could not decode animated image", tone: .error, duration: 3.0)
                }
            } catch is CancellationError {
                self?.cleanupPlaybackTempFile(tempFile)
            } catch {
                guard let self else { return }
                self.cleanupPlaybackTempFile(tempFile)
                guard !Task.isCancelled, self.currentAsset?.id == asset.id else { return }
                RCToast.show("Playback failed", message: RemotePhotosModel.describe(error, fallback: "Could not load original media."), tone: .error, duration: 3.5)
            }
        }
    }

    /// Decodes off the main actor; cancelling the calling task stops the
    /// decode between frames.
    private nonisolated static func decodeAnimation(at url: URL) async -> UIImage? {
        let decode = Task.detached(priority: .userInitiated) {
            RemotePhotoThumbnailCache.decodeAnimatedImage(from: url)
        }
        return await withTaskCancellationHandler {
            await decode.value
        } onCancel: {
            decode.cancel()
        }
    }

    private func presentVideoPlayer(file: RemoteTempFile) {
        let playerItem = AVPlayerItem(url: file.url)
        let player = AVPlayer(playerItem: playerItem)
        let playerVC = AVPlayerViewController()
        playerVC.player = player
        // Full screen, so this controller's `viewDidAppear` marks the
        // player's dismissal and releases it (`releaseDismissedPlayer`).
        playerVC.modalPresentationStyle = .fullScreen
        activePlayerController = playerVC

        playerFailureCancellable = NotificationCenter.default
            .publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: playerItem)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stopActivePlayer()
                    RCToast.show("Playback failed", message: "This video format could not be decoded. Download the original to keep it intact.", tone: .error, duration: 3.5)
                }
            }

        // Guarantee cleanup when the player controller deallocates after dismissal.
        let store = model.fileStore
        ShareFileReaper.attach(to: playerVC) {
            store.remove(file)
        }
        present(playerVC, animated: true) {
            player.play()
        }
    }

    /// The player was closed by the user: drop the player, its item and the
    /// downloaded video now instead of whenever AVKit frees the controller.
    func releaseDismissedPlayer() {
        guard playerFailureCancellable != nil,
              activePlayerController?.presentingViewController == nil else { return }
        stopActivePlayer()
    }

    private func stopActivePlayer() {
        playerFailureCancellable = nil
        if let playerVC = activePlayerController {
            playerVC.player?.pause()
            playerVC.player?.replaceCurrentItem(with: nil)
            activePlayerController = nil
            if playerVC.presentingViewController != nil {
                playerVC.dismiss(animated: false)
            }
        }
        if let temp = playbackTempFile {
            playbackTempFile = nil
            model.fileStore.remove(temp)
        }
    }

    private func cancelPlaybackTransfer() {
        playbackTask?.cancel()
        playbackTask = nil
        playbackBannerState = nil
        stopActivePlayer()
        updateChromeForCurrentAsset()
    }

    private func cancelAnyTransfer() {
        cancelPlaybackTransfer()
        model.cancelActiveTransfer()
        RCToast.show("Transfer cancelled", tone: .info, duration: 2.0)
    }

    private func cleanupPlaybackTempFile(_ file: RemoteTempFile) {
        if playbackTempFile == file {
            playbackTempFile = nil
            playbackTask = nil
            playbackBannerState = nil
            updateChromeForCurrentAsset()
        }
        model.fileStore.remove(file)
    }

    // MARK: Actions

    private func saveCurrentAsset() {
        guard let asset = currentAsset else { return }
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

    private func shareCurrentAsset() {
        guard let asset = currentAsset else { return }
        model.downloadForExport(
            asset,
            onReady: { [weak self] tempFile in
                guard let self else { tempFile.remove(); return }
                if let custom = self.presentShareFile {
                    custom(tempFile, self, self.shareButton)
                } else {
                    self.model.fileStore.presentShareSheet(for: tempFile, from: self, sourceView: self.shareButton)
                }
            },
            onFailure: { message in
                RCHaptics.play(.error)
                RCToast.show("Share failed", message: message, tone: .error, icon: .circleAlert, duration: 3.5)
            }
        )
    }

    private func exportCurrentAsset() {
        guard let asset = currentAsset else { return }
        model.downloadForExport(
            asset,
            onReady: { [weak self] tempFile in
                guard let self else { tempFile.remove(); return }
                if let custom = self.presentExportFile {
                    custom(tempFile, self, self.exportButton)
                } else {
                    self.model.fileStore.presentDocumentExport(for: tempFile, from: self, sourceView: self.exportButton) { exported in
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

    private func confirmDeleteCurrentAsset() {
        guard let asset = currentAsset, model.canDelete, asset.isDeletable else { return }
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

    @objc private func didEnterBackground() {
        cancelPlaybackTransfer()
    }

    private func tearDown() {
        NotificationCenter.default.removeObserver(self)
        renderer.cancelAll()
        cancelPlaybackTransfer()
    }
}

/// One swipeable page inside `RemotePhotoViewerViewController` with pinch-zoom,
/// double-tap zoom, preview loading, and play/limit overlay for motion media.
@MainActor
private final class RemotePhotoViewerPageCell: UICollectionViewCell, UIScrollViewDelegate {
    static let reuseIdentifier = "rc.remote.photo.viewer.page"

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = RCSpinner(diameter: 24, lineWidth: 2.5)
    private let playButton = RCButton(title: "Play", icon: .play, variant: .primary, size: .medium)
    private let limitLabel = RCLabel(style: .footnote, color: RCColor.onStage, lines: 0, alignment: .center)
    private let limitCard = UIView()

    private var assetID: String?
    // Only mutated on @MainActor; cancelled in deinit when no other references exist.
    nonisolated(unsafe) private var loadTask: Task<Void, Never>?
    private var onPlayAction: (() -> Void)?

    deinit {
        loadTask?.cancel()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setUp() {
        contentView.backgroundColor = RCColor.stage

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        contentView.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        scrollView.addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        spinner.tintColor = RCColor.accent
        contentView.addSubview(spinner)

        playButton.accessibilityIdentifier = "photo-viewer-play"
        playButton.isHidden = true
        playButton.onTap = { [weak self] in self?.onPlayAction?() }
        contentView.addSubview(playButton)

        limitCard.backgroundColor = UIColor(white: 0.08, alpha: 0.88)
        limitCard.applyCornerRadius(RCRadius.md)
        limitCard.layer.borderWidth = RCLayout.hairline
        limitCard.layer.borderColor = RCColor.lineStrong.cgColor(for: contentView)
        limitCard.isHidden = true
        limitCard.addSubview(limitLabel)
        contentView.addSubview(limitCard)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        assetID = nil
        onPlayAction = nil
        scrollView.setZoomScale(1, animated: false)
        imageView.image = nil
        spinner.stopAnimating()
        playButton.isHidden = true
        limitCard.isHidden = true
    }

    func configure(
        asset: DeviceMediaAsset,
        generation: Int,
        previewMaxPixels: Int,
        cache: RemotePhotoThumbnailCache,
        service: any RemotePhotosService,
        onPlayAction: @escaping () -> Void
    ) {
        loadTask?.cancel()
        assetID = asset.id
        self.onPlayAction = onPlayAction
        scrollView.setZoomScale(1, animated: false)
        scrollView.maximumZoomScale = asset.kind == .photo ? 4 : 1

        // Show any already-cached thumbnail immediately to avoid flicker.
        imageView.image = cache.cachedImage(id: asset.id, generation: generation, maxPixelSize: previewMaxPixels)
            ?? cache.cachedImage(id: asset.id, generation: generation, maxPixelSize: 320)

        let isPlayable = asset.kind == .video || asset.isAnimated || (asset.isLivePhoto && asset.motionPath != nil)
        if isPlayable {
            if asset.exceedsPreviewLimit {
                playButton.isHidden = true
                limitLabel.text = RemotePhotosError.previewTooLarge(asset.playableSize).localizedDescription
                limitCard.isHidden = false
            } else {
                limitCard.isHidden = true
                let verb = asset.isLivePhoto ? "Play Live Photo" : (asset.isAnimated ? "Play GIF" : "Play video")
                let sizeText = asset.playableSize > 0 ? " · \(RemoteFormatters.byteCount(asset.playableSize))" : ""
                playButton.title = "\(verb)\(sizeText)"
                playButton.icon = asset.isAnimated ? .image : .play
                playButton.isHidden = false
            }
        } else {
            playButton.isHidden = true
            limitCard.isHidden = true
        }

        if imageView.image == nil {
            spinner.startAnimating()
        }

        let targetID = asset.id
        let isPhoto = asset.kind == .photo
        loadTask = Task { [weak self] in
            do {
                let raw = isPhoto
                    ? try await service.previewData(id: targetID)
                    : try await service.thumbnailData(id: targetID)
                try Task.checkCancellation()
                let decoded = await Task.detached(priority: .userInitiated) {
                    RemotePhotoThumbnailCache.downsample(data: raw, maxPixelSize: previewMaxPixels)
                }.value
                try Task.checkCancellation()
                guard let self, self.assetID == targetID else { return }
                self.spinner.stopAnimating()
                if let decoded {
                    self.imageView.image = decoded
                }
            } catch {
                guard let self, self.assetID == targetID else { return }
                self.spinner.stopAnimating()
            }
        }
        setNeedsLayout()
    }

    func showAnimatedImage(_ image: UIImage) {
        imageView.image = image
        playButton.isHidden = true
        setNeedsLayout()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard scrollView.maximumZoomScale > 1 else { return }
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1, animated: !RCMotion.reduceMotion)
        } else {
            let point = gesture.location(in: imageView)
            let zoomScale: CGFloat = 2.5
            let width = scrollView.bounds.width / zoomScale
            let height = scrollView.bounds.height / zoomScale
            let rect = CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
            scrollView.zoom(to: rect, animated: !RCMotion.reduceMotion)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        scrollView.frame = bounds
        if scrollView.zoomScale <= 1.01 {
            imageView.frame = bounds
            scrollView.contentSize = bounds.size
        }

        let spinSide: CGFloat = 24
        spinner.frame = RCLayout.pixelAligned(CGRect(
            x: (bounds.width - spinSide) / 2,
            y: (bounds.height - spinSide) / 2,
            width: spinSide,
            height: spinSide
        ))

        let maxOverlayWidth = min(bounds.width - RCLayout.gutter * 2, 320)
        if !playButton.isHidden {
            let fit = playButton.sizeThatFits(CGSize(width: maxOverlayWidth, height: .greatestFiniteMagnitude))
            let width = min(maxOverlayWidth, max(160, ceil(fit.width)))
            let height = ceil(fit.height)
            playButton.frame = RCLayout.pixelAligned(CGRect(
                x: (bounds.width - width) / 2,
                y: bounds.height - height - RCSpace.xl,
                width: width,
                height: height
            ))
        }
        if !limitCard.isHidden {
            let textW = max(120, maxOverlayWidth - RCSpace.lg * 2)
            let textH = ceil(limitLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
            let cardW = textW + RCSpace.lg * 2
            let cardH = textH + RCSpace.md * 2
            limitCard.frame = RCLayout.pixelAligned(CGRect(
                x: (bounds.width - cardW) / 2,
                y: bounds.height - cardH - RCSpace.xl,
                width: cardW,
                height: cardH
            ))
            limitLabel.frame = CGRect(x: RCSpace.lg, y: RCSpace.md, width: textW, height: textH)
        }
    }
}
