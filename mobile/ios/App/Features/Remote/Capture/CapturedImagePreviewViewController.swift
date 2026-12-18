import UIKit

/// Captured image payload presented by `CapturedImagePreviewViewController`.
struct CapturedImagePayload: Sendable {
    let title: String
    let subtitle: String
    let imageData: Data
    let filenamePrefix: String
    let fileExtension: String
    let notice: String?
    let pixelWidth: Int
    let pixelHeight: Int

    var formattedMetadata: String {
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(imageData.count), countStyle: .file)
        if pixelWidth > 0, pixelHeight > 0 {
            return "\(subtitle) · \(pixelWidth) × \(pixelHeight) · \(sizeText)"
        }
        return "\(subtitle) · \(sizeText)"
    }
}

/// Dark-stage sheet for previewing a captured screenshot or camera still photo
/// with Save to Photos and Share actions. Supports an initial loading state so
/// immediate actions (Tools → Screenshot) open smoothly and cancel on dismiss.
@MainActor
final class CapturedImagePreviewViewController: UIViewController, RCSheetScrollable {
    enum State {
        case loading(title: String, message: String)
        case ready(CapturedImagePayload, UIImage)
        case failed(title: String, message: String)
    }

    var onRetry: (() -> Void)?
    var onDismissCleanup: (() -> Void)?

    private let photoSaver: any RemotePhotoLibrarySaving
    private let shareFiles: TemporaryShareFiles
    private var state: State
    private var saveTask: Task<Void, Never>?

    private let scrollView = UIScrollView()
    private let content = CapturedImagePreviewContentView()

    var sheetScrollView: UIScrollView? { scrollView }

    init(
        initialState: State,
        photoSaver: any RemotePhotoLibrarySaving,
        shareFiles: TemporaryShareFiles
    ) {
        self.state = initialState
        self.photoSaver = photoSaver
        self.shareFiles = shareFiles
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        saveTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(content)
        view.addSubview(scrollView)

        content.onDone = { [weak self] in self?.close() }
        content.onSave = { [weak self] in self?.saveToPhotos() }
        content.onShare = { [weak self] sourceView in self?.shareImage(from: sourceView) }
        content.onRetry = { [weak self] in self?.onRetry?() }

        applyState()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            finishDismissal()
        }
    }

    func finishDismissal() {
        saveTask?.cancel()
        saveTask = nil
        onRetry = nil
        onDismissCleanup?()
        onDismissCleanup = nil
    }

    func update(state: State) {
        self.state = state
        guard isViewLoaded else { return }
        applyState()
    }

    private func applyState() {
        content.apply(state, canRetry: onRetry != nil)
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let width = view.bounds.width
        let height = content.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        if content.frame.size != CGSize(width: width, height: height) {
            content.frame = CGRect(x: 0, y: 0, width: width, height: height)
        }
        scrollView.contentSize = CGSize(width: width, height: height + view.safeAreaInsets.bottom)
        let preferred = CGSize(width: width, height: height)
        if abs(preferredContentSize.height - preferred.height) > 0.5 {
            preferredContentSize = preferred
            RCSheet.contentSizeDidChange(for: self)
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    private func close() {
        saveTask?.cancel()
        saveTask = nil
        RCSheet.dismiss(self)
    }

    private func saveToPhotos() {
        guard case let .ready(payload, _) = state, saveTask == nil else { return }
        content.setSaving(true)
        content.setError(nil)
        saveTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.saveTask = nil
                self.content.setSaving(false)
            }
            do {
                try await self.photoSaver.savePhotoData(payload.imageData)
                guard !Task.isCancelled else { return }
                RCHaptics.play(.success)
                self.content.setSaved()
                RCToast.show("Saved to Photos", tone: .success, icon: .check, duration: 2)
            } catch is CancellationError {
                return
            } catch {
                RCHaptics.play(.error)
                self.content.setError(error.localizedDescription)
            }
        }
    }

    private func shareImage(from sourceView: UIView) {
        guard case let .ready(payload, _) = state else { return }
        content.setError(nil)
        let name = "\(payload.filenamePrefix)-\(RemoteMediaShareSheet.timestampSlug()).\(payload.fileExtension)"
        do {
            let file = try RemoteMediaShareSheet.writeTemporaryMedia(
                data: payload.imageData,
                filename: name,
                in: shareFiles
            )
            RemoteMediaShareSheet.present(file: file, store: shareFiles, from: self, sourceView: sourceView)
        } catch {
            RCHaptics.play(.error)
            content.setError("Could not prepare the image for sharing.")
        }
    }
}

// MARK: - Content view

@MainActor
private final class CapturedImagePreviewContentView: RCView {
    var onDone: (() -> Void)?
    var onSave: (() -> Void)?
    var onShare: ((UIView) -> Void)?
    var onRetry: (() -> Void)?

    private let titleLabel = RCLabel(style: .title2)
    private let subtitleLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 0)
    private let doneButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Close preview")

    private let previewCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let imageView = UIImageView()
    private let loadingSpinner = RCSpinner(diameter: 24, lineWidth: 2.5)
    private let loadingLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary, lines: 0, alignment: .center)

    private let noticeCallout = RCCallout(text: "", icon: .info, tone: .neutral)
    private let errorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)

    private let saveButton = RCButton(title: "Save to Photos", icon: .download, variant: .accent, size: .large)
    private let shareButton = RCButton(title: "Share", icon: .share, variant: .secondary, size: .large)
    private let retryButton = RCButton(title: "Try again", icon: .refreshCw, variant: .accent, size: .large)

    private var imageAspectRatio: CGFloat = 4.0 / 3.0
    private var showingLoading = false
    private var showingErrorOnly = false
    private static let gutter: CGFloat = 20

    override func setUp() {
        titleLabel.accessibilityTraits = .header
        doneButton.haptic = .selection
        doneButton.onTap = { [weak self] in self?.onDone?() }

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = RCColor.stage
        imageView.layer.cornerRadius = RCRadius.md
        imageView.layer.cornerCurve = .continuous
        imageView.clipsToBounds = true
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image

        previewCard.contentView.addSubview(imageView)
        previewCard.contentView.addSubview(loadingSpinner)
        previewCard.contentView.addSubview(loadingLabel)

        saveButton.onTap = { [weak self] in self?.onSave?() }
        shareButton.onTap = { [weak self] in
            guard let self else { return }
            self.onShare?(self.shareButton)
        }
        retryButton.onTap = { [weak self] in self?.onRetry?() }

        [titleLabel, subtitleLabel, doneButton, previewCard, noticeCallout, errorCallout, saveButton, shareButton, retryButton]
            .forEach(addSubview)

        noticeCallout.isHidden = true
        errorCallout.isHidden = true
        retryButton.isHidden = true
    }

    func apply(_ state: CapturedImagePreviewViewController.State, canRetry: Bool) {
        switch state {
        case let .loading(title, message):
            showingLoading = true
            showingErrorOnly = false
            titleLabel.text = title
            subtitleLabel.text = message
            imageView.image = nil
            imageView.isHidden = true
            loadingLabel.text = message
            loadingLabel.isHidden = false
            loadingSpinner.startAnimating()
            previewCard.isHidden = false
            noticeCallout.isHidden = true
            errorCallout.isHidden = true
            saveButton.isHidden = true
            shareButton.isHidden = true
            retryButton.isHidden = true

        case let .ready(payload, image):
            showingLoading = false
            showingErrorOnly = false
            titleLabel.text = payload.title
            subtitleLabel.text = payload.formattedMetadata
            imageView.image = image
            imageView.accessibilityLabel = "\(payload.title), \(payload.pixelWidth) by \(payload.pixelHeight) pixels"
            imageView.isHidden = false
            if image.size.height > 0 {
                imageAspectRatio = image.size.width / image.size.height
            }
            loadingSpinner.stopAnimating()
            loadingLabel.isHidden = true
            previewCard.isHidden = false
            if let notice = payload.notice, !notice.isEmpty {
                noticeCallout.text = notice
                noticeCallout.isHidden = false
            } else {
                noticeCallout.isHidden = true
            }
            errorCallout.isHidden = true
            saveButton.isHidden = false
            saveButton.title = "Save to Photos"
            saveButton.icon = .download
            saveButton.isEnabled = true
            saveButton.isLoading = false
            shareButton.isHidden = false
            shareButton.isEnabled = true
            retryButton.isHidden = true

        case let .failed(title, message):
            showingLoading = false
            showingErrorOnly = true
            titleLabel.text = title
            subtitleLabel.text = nil
            loadingSpinner.stopAnimating()
            previewCard.isHidden = true
            noticeCallout.isHidden = true
            errorCallout.text = message
            errorCallout.isHidden = false
            saveButton.isHidden = true
            shareButton.isHidden = true
            retryButton.isHidden = !canRetry
        }
        setNeedsLayout()
    }

    func setSaving(_ saving: Bool) {
        saveButton.isLoading = saving
        shareButton.isEnabled = !saving
    }

    func setSaved() {
        saveButton.title = "Saved to Photos"
        saveButton.icon = .check
    }

    func setError(_ message: String?) {
        if let message, !message.isEmpty {
            errorCallout.text = message
            errorCallout.isHidden = false
        } else {
            errorCallout.isHidden = true
        }
        setNeedsLayout()
        superview?.setNeedsLayout()
    }

    private func columnFrame(width: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let available = width - Self.gutter * 2
        let columnWidth = min(available, RCLayout.maxFormWidth)
        return (Self.gutter + (available - columnWidth) / 2, columnWidth)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(width: size.width, apply: false))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        _ = layout(width: bounds.width, apply: true)
    }

    private func layout(width: CGFloat, apply: Bool) -> CGFloat {
        let column = columnFrame(width: width)
        let x = column.x
        let inner = column.width
        func place(_ view: UIView, _ frame: CGRect) {
            if apply { view.frame = frame }
        }

        var y: CGFloat = 24
        let titleHeight = RCTypography.lineHeight(.title2, compatibleWith: traitCollection)
        place(doneButton, CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36))
        place(titleLabel, CGRect(x: x, y: y, width: max(0, inner - 48), height: titleHeight))
        y += titleHeight + 4

        if let sub = subtitleLabel.text, !sub.isEmpty {
            let subHeight = ceil(subtitleLabel.sizeThatFits(CGSize(width: max(0, inner - 48), height: .greatestFiniteMagnitude)).height)
            place(subtitleLabel, CGRect(x: x, y: y, width: max(0, inner - 48), height: subHeight))
            y += subHeight
        }
        y += 18

        if !previewCard.isHidden {
            let previewInnerWidth = max(1, inner - 20)
            let previewHeight: CGFloat
            if showingLoading {
                previewHeight = 200
            } else {
                let ratio = max(0.45, min(2.4, imageAspectRatio))
                let naturalHeight = previewInnerWidth / ratio
                previewHeight = min(340, max(160, ceil(naturalHeight)))
            }
            let cardHeight = previewHeight + 20
            place(previewCard, CGRect(x: x, y: y, width: inner, height: cardHeight))
            if apply {
                let contentRect = CGRect(x: 10, y: 10, width: previewInnerWidth, height: previewHeight)
                imageView.frame = contentRect
                let spinSize: CGFloat = 24
                let textHeight = ceil(loadingLabel.sizeThatFits(CGSize(width: previewInnerWidth - 24, height: .greatestFiniteMagnitude)).height)
                let stackHeight = spinSize + 12 + textHeight
                let stackTop = contentRect.minY + (contentRect.height - stackHeight) / 2
                loadingSpinner.frame = CGRect(x: contentRect.midX - spinSize / 2, y: stackTop, width: spinSize, height: spinSize)
                loadingLabel.frame = CGRect(x: contentRect.minX + 12, y: stackTop + spinSize + 12, width: previewInnerWidth - 24, height: textHeight)
            }
            y += cardHeight + 14
        }

        if !noticeCallout.isHidden {
            let height = ceil(noticeCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(noticeCallout, CGRect(x: x, y: y, width: inner, height: height))
            y += height + 12
        }

        if !errorCallout.isHidden {
            let height = ceil(errorCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(errorCallout, CGRect(x: x, y: y, width: inner, height: height))
            y += height + 12
        }

        if !saveButton.isHidden {
            let saveHeight = ceil(saveButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(saveButton, CGRect(x: x, y: y, width: inner, height: saveHeight))
            y += saveHeight + 10
        }

        if !shareButton.isHidden {
            let shareHeight = ceil(shareButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(shareButton, CGRect(x: x, y: y, width: inner, height: shareHeight))
            y += shareHeight + 10
        }

        if !retryButton.isHidden {
            let retryHeight = ceil(retryButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(retryButton, CGRect(x: x, y: y, width: inner, height: retryHeight))
            y += retryHeight + 10
        }

        return ceil(y + 10)
    }
}
