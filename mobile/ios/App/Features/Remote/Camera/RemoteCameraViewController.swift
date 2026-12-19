import RctlClient
import RctlRealtime
import UIKit

/// Dark-stage Camera tool sheet: live camera source & front/rear lens switch,
/// on-device MPEG-TS recording with native MP4 remux, and still photo capture.
@MainActor
final class RemoteCameraViewController: UIViewController, RCSheetScrollable {
    private let viewModel: RemoteCameraViewModel
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private let scrollView = UIScrollView()
    private let content = RemoteCameraContentView()

    private var exportActionTask: Task<Void, Never>?
    private var stillActionTask: Task<Void, Never>?

    var sheetScrollView: UIScrollView? { scrollView }

    init(viewModel: RemoteCameraViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        exportActionTask?.cancel()
        stillActionTask?.cancel()
        NotificationCenter.default.removeObserver(self)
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

        content.subtitleText = viewModel.deviceName
        content.onDone = { [weak self] in self?.close() }
        content.onToggleLive = { [weak self] in self?.viewModel.toggleLiveCamera() }
        content.onSelectPosition = { [weak self] pos in self?.viewModel.switchPosition(pos) }
        content.onToggleRecord = { [weak self] in self?.viewModel.toggleRecording() }
        content.onSaveRecording = { [weak self] in self?.handleSaveRecording() }
        content.onShareRecording = { [weak self] sourceView in self?.handleShareRecording(from: sourceView) }
        content.onDiscardRecording = { [weak self] in self?.confirmDiscardRecording() }
        content.onCaptureStill = { [weak self] pos in self?.handleCaptureStill(position: pos) }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(handleDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)

        renderer.observe(viewModel)
        renderer.renderNow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.onAppear()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        viewModel.onDisappear()
        if isBeingDismissed {
            finishDismissal()
        }
    }

    func finishDismissal() {
        exportActionTask?.cancel()
        exportActionTask = nil
        stillActionTask?.cancel()
        stillActionTask = nil
        viewModel.cleanup()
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
        RCSheet.dismiss(self)
    }

    private func render() {
        content.apply(viewModel)
        view.setNeedsLayout()
    }

    /// Deleting the on-device recording cannot be undone, so it is confirmed
    /// with the device and the recording named, like Audio's recordings.
    func confirmDiscardRecording() {
        guard viewModel.hasFinishedRecording else { return }
        RCHaptics.play(.warning)
        let copy = RemoteCameraViewModel.discardConfirmation(deviceName: viewModel.deviceName, status: viewModel.status)
        RCDialog.present(
            title: copy.title,
            message: copy.message,
            icon: .trash2,
            tone: .danger,
            actions: [
                RCDialogAction("Cancel", style: .cancel),
                RCDialogAction("Delete Recording", style: .destructive) { [weak self] in
                    self?.viewModel.discardRecording()
                },
            ],
            from: self
        )
    }

    @objc private func handleDidEnterBackground() {
        // Downloads in flight (LAN or the relay's transfer channel) stop with the app.
        exportActionTask?.cancel()
        stillActionTask?.cancel()
        viewModel.setAppActive(false)
    }

    @objc private func handleDidBecomeActive() {
        viewModel.setAppActive(true)
    }

    private func handleSaveRecording() {
        guard exportActionTask == nil else { return }
        exportActionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.exportActionTask = nil }
            guard let exported = await self.viewModel.prepareRecordingExport(), !Task.isCancelled else { return }
            switch exported {
            case let .mp4(file, _, _):
                do {
                    try await self.viewModel.photoSaver.saveVideoFile(at: file.url)
                    guard !Task.isCancelled else { return }
                    RCHaptics.play(.success)
                    RCToast.show("Recording saved to Photos", tone: .success, icon: .check, duration: 2.2)
                } catch is CancellationError {
                    return
                } catch {
                    RCHaptics.play(.error)
                    RCToast.show("Save failed", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 3.5)
                }
            case .rawTSFallback:
                RCHaptics.play(.warning)
                RCToast.show("MP4 conversion failed", message: "Use Share to export the original .ts file.", tone: .warning, icon: .circleAlert, duration: 3.5)
            }
        }
    }

    private func handleShareRecording(from sourceView: UIView) {
        guard exportActionTask == nil else { return }
        exportActionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.exportActionTask = nil }
            guard let exported = await self.viewModel.prepareRecordingExport(), !Task.isCancelled else { return }
            RemoteMediaShareSheet.present(
                file: exported.file,
                store: self.viewModel.shareFiles,
                deleteOnFinish: false,
                from: self,
                sourceView: sourceView
            )
        }
    }

    private func handleCaptureStill(position: DeviceCameraPosition) {
        guard stillActionTask == nil else { return }
        stillActionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.stillActionTask = nil }
            guard let captured = await self.viewModel.captureStill(position: position), !Task.isCancelled else {
                return
            }
            let preview = CapturedImagePreviewViewController(
                initialState: .ready(captured.payload, captured.image),
                photoSaver: self.viewModel.photoSaver,
                shareFiles: self.viewModel.shareFiles
            )
            RCSheet.present(preview, from: self, detents: [.fitting, .large], onDismiss: { [weak preview] in
                preview?.finishDismissal()
            })
        }
    }
}

// MARK: - Content view

@MainActor
private final class RemoteCameraContentView: RCView {
    var onDone: (() -> Void)?
    var onToggleLive: (() -> Void)?
    var onSelectPosition: ((DeviceCameraPosition) -> Void)?
    var onToggleRecord: (() -> Void)?
    var onSaveRecording: (() -> Void)?
    var onShareRecording: ((UIView) -> Void)?
    var onDiscardRecording: (() -> Void)?
    var onCaptureStill: ((DeviceCameraPosition) -> Void)?

    var subtitleText: String? {
        didSet { subtitleLabel.text = subtitleText }
    }

    private let titleLabel = RCLabel("Camera", style: .title2)
    private let subtitleLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary)
    private let doneButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Done")

    private let errorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)
    private let noticeCallout = RCCallout(text: "", icon: .info, tone: .neutral)

    // Live camera section
    private let liveHeader = RCSectionHeader(title: "Live camera")
    private let liveCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let statusBadge = RCStatusBadge(text: "Off", tone: .neutral)
    private let ownerLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 2)
    private let positionControl = RCSegmentedControl(
        items: [
            RCSegmentedControl.Item(title: "Rear", icon: .camera, accessibilityLabel: "Rear camera"),
            RCSegmentedControl.Item(title: "Front", icon: .switchCamera, accessibilityLabel: "Front camera"),
        ],
        selectedIndex: 0
    )
    private let switchBlockedLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let liveToggleButton = RCButton(title: "Watch live camera", icon: .video, variant: .accent, size: .large)

    // Recording section
    private let recordHeader = RCSectionHeader(title: "Recording")
    private let recordCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let recordBlockedLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let recordDot = UIView()
    private let recordStatusLabel = RCLabel("No recording", style: .bodyStrong, lines: 2)
    private let recordDetailLabel = RCLabel(style: .mono, color: RCColor.textSecondary, lines: 2)
    private let recordButton = RCButton(title: "Start recording", icon: .circleDot, variant: .secondary, size: .large)
    private let recordHintLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let exportStatusLabel = RCLabel(style: .footnote, color: RCColor.accentText, lines: 0)
    private let saveRecordingButton = RCButton(title: "Save MP4", icon: .download, variant: .accent, size: .medium)
    private let shareRecordingButton = RCButton(title: "Share", icon: .share, variant: .secondary, size: .medium)
    private let discardRecordingButton = RCButton(title: "Discard", icon: .trash2, variant: .destructiveSoft, size: .medium)

    // Still photo section
    private let stillHeader = RCSectionHeader(title: "Still photo")
    private let stillCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let stillBlockedLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let stillNoteLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let rearStillButton = RCButton(title: "Rear photo", icon: .aperture, variant: .secondary, size: .medium)
    private let frontStillButton = RCButton(title: "Front photo", icon: .switchCamera, variant: .secondary, size: .medium)

    private static let gutter: CGFloat = 20
    private static let cardPadding: CGFloat = 14

    override func setUp() {
        titleLabel.accessibilityTraits = .header
        doneButton.haptic = .selection
        doneButton.onTap = { [weak self] in self?.onDone?() }

        errorCallout.isHidden = true
        noticeCallout.isHidden = true

        positionControl.onChange = { [weak self] index in
            let pos: DeviceCameraPosition = index == 1 ? .front : .back
            self?.onSelectPosition?(pos)
        }
        liveToggleButton.onTap = { [weak self] in self?.onToggleLive?() }
        [statusBadge, ownerLabel, positionControl, switchBlockedLabel, liveToggleButton].forEach(liveCard.contentView.addSubview)

        recordDot.layer.cornerRadius = 4
        recordDot.backgroundColor = RCColor.danger
        recordDot.isHidden = true
        recordDetailLabel.usesMonospacedDigits = true
        recordButton.onTap = { [weak self] in self?.onToggleRecord?() }
        saveRecordingButton.onTap = { [weak self] in self?.onSaveRecording?() }
        shareRecordingButton.onTap = { [weak self] in
            guard let self else { return }
            self.onShareRecording?(self.shareRecordingButton)
        }
        discardRecordingButton.onTap = { [weak self] in self?.onDiscardRecording?() }
        [recordBlockedLabel, recordDot, recordStatusLabel, recordDetailLabel, recordButton, recordHintLabel,
         exportStatusLabel, saveRecordingButton, shareRecordingButton, discardRecordingButton].forEach(recordCard.contentView.addSubview)

        rearStillButton.onTap = { [weak self] in self?.onCaptureStill?(.back) }
        frontStillButton.onTap = { [weak self] in self?.onCaptureStill?(.front) }
        [stillBlockedLabel, stillNoteLabel, rearStillButton, frontStillButton].forEach(stillCard.contentView.addSubview)

        [titleLabel, subtitleLabel, doneButton, errorCallout, noticeCallout,
         liveHeader, liveCard, recordHeader, recordCard, stillHeader, stillCard].forEach(addSubview)
    }

    func apply(_ vm: RemoteCameraViewModel) {
        if let err = vm.errorMessage, !err.isEmpty {
            errorCallout.text = err
            errorCallout.isHidden = false
        } else {
            errorCallout.isHidden = true
        }

        if let notice = vm.noticeMessage, !notice.isEmpty {
            noticeCallout.text = notice
            noticeCallout.isHidden = false
        } else {
            noticeCallout.isHidden = true
        }

        // Live section. "Local" here means the app starts the camera itself;
        // over the relay the camera track is the lease.
        let isLocal = vm.controlsLiveCapture
        if let status = vm.status {
            switch status.state {
            case .off:
                statusBadge.configure(text: "Off", tone: .neutral, pulsing: false, animated: window != nil)
                ownerLabel.text = "Camera is idle."
            case .waitingForApp:
                statusBadge.configure(text: "Waiting for app", tone: .attention, pulsing: true, animated: window != nil)
                ownerLabel.text = "Open an app on the device to start capture."
            case .live:
                statusBadge.configure(text: "Live · \(status.position.displayName)", tone: .success, pulsing: true, animated: window != nil)
                ownerLabel.text = status.owner.map { "Active in \($0)" } ?? "Streaming from foreground app."
            }
        } else if !isLocal {
            if vm.currentMedia == .camera {
                statusBadge.configure(text: "Watching camera", tone: .success, pulsing: true, animated: window != nil)
                ownerLabel.text = "Camera track is active over relay."
            } else {
                statusBadge.configure(text: "Screen active", tone: .neutral, pulsing: false, animated: window != nil)
                ownerLabel.text = "Switch to camera to watch the last selected lens."
            }
        } else {
            statusBadge.configure(text: vm.isLoadingStatus ? "Checking" : "Off", tone: .neutral, busy: vm.isLoadingStatus, animated: false)
            ownerLabel.text = vm.isLoadingStatus ? "Reading camera status…" : "Camera is idle."
        }

        positionControl.setSelectedIndex(vm.selectedPosition == .front ? 1 : 0, animated: window != nil)
        positionControl.isEnabled = vm.switchAvailability.isAvailable && !vm.isBusy
        if let block = vm.switchAvailability.block {
            switchBlockedLabel.text = block.shortLabel
            switchBlockedLabel.isHidden = false
        } else {
            switchBlockedLabel.isHidden = true
        }

        liveToggleButton.isEnabled = vm.liveAvailability.isAvailable && !vm.isBusy
        liveToggleButton.isLoading = vm.isBusy
        if isLocal {
            liveToggleButton.title = vm.isLiveActive ? "Stop live camera" : "Watch live camera"
            liveToggleButton.icon = vm.isLiveActive ? .videoOff : .video
            liveToggleButton.variant = vm.isLiveActive ? .destructiveSoft : .accent
        } else {
            liveToggleButton.title = vm.currentMedia == .camera ? "Back to screen" : "Watch camera"
            liveToggleButton.icon = vm.currentMedia == .camera ? .monitor : .video
            liveToggleButton.variant = vm.currentMedia == .camera ? .secondary : .accent
        }

        // Recording section
        if let block = vm.recordingAvailability.block {
            recordBlockedLabel.text = block.shortLabel
            recordBlockedLabel.isHidden = false
            recordDot.isHidden = true
            recordStatusLabel.isHidden = true
            recordDetailLabel.isHidden = true
            recordButton.isHidden = true
            recordHintLabel.isHidden = true
            exportStatusLabel.isHidden = true
            saveRecordingButton.isHidden = true
            shareRecordingButton.isHidden = true
            discardRecordingButton.isHidden = true
        } else {
            recordBlockedLabel.isHidden = true
            recordStatusLabel.isHidden = false
            recordButton.isHidden = false

            let isRecording = vm.status?.recording == true
            let hasFinished = vm.hasFinishedRecording
            let exportBlock = vm.recordingExportAvailability.block
            recordDot.isHidden = !isRecording

            if isRecording, let status = vm.status {
                let dur = RemoteCameraViewModel.formatDuration(milliseconds: status.recordMilliseconds)
                let size = ByteCountFormatter.string(fromByteCount: Int64(status.recordBytes), countStyle: .file)
                recordStatusLabel.text = "Recording"
                recordDetailLabel.text = "\(dur) · \(size)"
                recordDetailLabel.isHidden = false
                recordButton.title = "Stop recording"
                recordButton.icon = .square
                recordButton.variant = .destructive
                recordButton.isEnabled = !vm.isBusy
                recordHintLabel.isHidden = true
            } else if hasFinished, let status = vm.status {
                let dur = RemoteCameraViewModel.formatDuration(milliseconds: status.recordMilliseconds)
                let size = ByteCountFormatter.string(fromByteCount: Int64(status.recordBytes), countStyle: .file)
                recordStatusLabel.text = "Recording ready"
                recordDetailLabel.text = "\(dur) · \(size)"
                recordDetailLabel.isHidden = false
                recordButton.title = "Start new recording"
                recordButton.icon = .circleDot
                recordButton.variant = .secondary
                recordButton.isEnabled = vm.isLiveActive && !vm.isBusy && !vm.isExportingRecording
                recordHintLabel.text = vm.isLiveActive ? nil : "Start live camera to record again."
                recordHintLabel.isHidden = vm.isLiveActive
            } else {
                recordStatusLabel.text = "No recording"
                recordDetailLabel.text = nil
                recordDetailLabel.isHidden = true
                recordButton.title = "Start recording"
                recordButton.icon = .circleDot
                recordButton.variant = .secondary
                recordButton.isEnabled = vm.isLiveActive && !vm.isBusy
                recordHintLabel.text = vm.isLiveActive ? nil : "Start live camera before recording."
                recordHintLabel.isHidden = vm.isLiveActive
            }

            if let exportText = vm.exportStatusText, vm.isExportingRecording {
                exportStatusLabel.text = exportText
                exportStatusLabel.color = RCColor.accentText
                exportStatusLabel.isHidden = false
            } else if hasFinished, !isRecording, exportBlock != nil {
                exportStatusLabel.text = "Saving recordings over the relay comes in a later update."
                exportStatusLabel.color = RCColor.textSecondary
                exportStatusLabel.isHidden = false
            } else {
                exportStatusLabel.isHidden = true
            }

            let showExportControls = hasFinished && !isRecording
            let canExport = showExportControls && exportBlock == nil
            let isRawFallback = vm.exportedRecording?.isMP4 == false
            saveRecordingButton.isHidden = !canExport || isRawFallback
            saveRecordingButton.isLoading = vm.isExportingRecording
            saveRecordingButton.isEnabled = !vm.isBusy && !vm.isExportingRecording

            shareRecordingButton.isHidden = !canExport
            shareRecordingButton.title = isRawFallback ? "Share .ts file" : "Share"
            shareRecordingButton.isEnabled = !vm.isBusy && !vm.isExportingRecording

            discardRecordingButton.isHidden = !showExportControls
            discardRecordingButton.isEnabled = !vm.isBusy && !vm.isExportingRecording
        }

        // Still photo section
        if let block = vm.stillAvailability.block {
            stillBlockedLabel.text = block.shortLabel
            stillBlockedLabel.isHidden = false
            stillNoteLabel.isHidden = true
            rearStillButton.isHidden = true
            frontStillButton.isHidden = true
        } else {
            stillBlockedLabel.isHidden = true
            rearStillButton.isHidden = false
            frontStillButton.isHidden = false
            let busy = vm.isCapturingStill || vm.isBusy
            rearStillButton.isEnabled = !busy
            frontStillButton.isEnabled = !busy
            rearStillButton.isLoading = vm.capturingStillPosition == .back
            frontStillButton.isLoading = vm.capturingStillPosition == .front
            if vm.isLiveActive {
                // Over the relay this controller cannot stop a camera another viewer keeps live.
                stillNoteLabel.text = vm.controlsLiveCapture
                    ? "Stop live camera before taking a still photo."
                    : "The camera is live. A still works once no one is watching it."
                stillNoteLabel.isHidden = false
            } else {
                stillNoteLabel.text = "Captures a full-resolution JPEG from the active foreground app."
                stillNoteLabel.isHidden = false
            }
        }

        setNeedsLayout()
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
        let cardInner = max(0, inner - Self.cardPadding * 2)
        let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        func place(_ view: UIView, _ frame: CGRect) {
            if apply { view.frame = frame }
        }

        var y: CGFloat = 24
        let titleHeight = RCTypography.lineHeight(.title2, compatibleWith: traitCollection)
        let subtitleHeight = RCTypography.lineHeight(.subheadline, compatibleWith: traitCollection)
        place(doneButton, CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36))
        place(titleLabel, CGRect(x: x, y: y, width: max(0, inner - 48), height: titleHeight))
        y += titleHeight + 2
        place(subtitleLabel, CGRect(x: x, y: y, width: max(0, inner - 48), height: subtitleHeight))
        y += subtitleHeight + 16

        if !errorCallout.isHidden {
            let h = ceil(errorCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(errorCallout, CGRect(x: x, y: y, width: inner, height: h))
            y += h + 12
        }
        if !noticeCallout.isHidden {
            let h = ceil(noticeCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            place(noticeCallout, CGRect(x: x, y: y, width: inner, height: h))
            y += h + 12
        }

        // Live camera section
        place(liveHeader, CGRect(x: x, y: y, width: inner, height: 32))
        y += 36
        var cy: CGFloat = Self.cardPadding
        let badgeSize = statusBadge.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude))
        place(statusBadge, CGRect(x: Self.cardPadding, y: cy, width: min(cardInner, badgeSize.width), height: badgeSize.height))
        cy += badgeSize.height + 8
        let ownerH = ceil(ownerLabel.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
        place(ownerLabel, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: ownerH))
        cy += ownerH + 14
        let segH = positionControl.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height
        place(positionControl, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: segH))
        cy += segH + 8
        if !switchBlockedLabel.isHidden {
            let h = ceil(switchBlockedLabel.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
            place(switchBlockedLabel, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: h))
            cy += h + 10
        } else {
            cy += 6
        }
        let liveBtnH = ceil(liveToggleButton.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
        place(liveToggleButton, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: liveBtnH))
        cy += liveBtnH + Self.cardPadding
        place(liveCard, CGRect(x: x, y: y, width: inner, height: cy))
        y += cy + 14

        // Recording section
        place(recordHeader, CGRect(x: x, y: y, width: inner, height: 32))
        y += 36
        cy = Self.cardPadding
        if !recordBlockedLabel.isHidden {
            let h = ceil(recordBlockedLabel.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
            place(recordBlockedLabel, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: h))
            cy += h + Self.cardPadding
        } else {
            let dotOffset: CGFloat = recordDot.isHidden ? 0 : 16
            let statusW = max(0, cardInner - dotOffset)
            let statusH = ceil(recordStatusLabel.sizeThatFits(CGSize(width: statusW, height: .greatestFiniteMagnitude)).height)
            if !recordDot.isHidden {
                place(recordDot, CGRect(x: Self.cardPadding, y: cy + (statusH - 8) / 2, width: 8, height: 8))
            }
            place(recordStatusLabel, CGRect(x: Self.cardPadding + dotOffset, y: cy, width: statusW, height: statusH))
            cy += statusH + 4
            if !recordDetailLabel.isHidden {
                let detH = ceil(recordDetailLabel.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
                place(recordDetailLabel, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: detH))
                cy += detH + 12
            } else {
                cy += 8
            }

            let recBtnH = ceil(recordButton.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
            place(recordButton, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: recBtnH))
            cy += recBtnH + 10

            if !recordHintLabel.isHidden {
                let hintH = ceil(recordHintLabel.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
                place(recordHintLabel, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: hintH))
                cy += hintH + 10
            }
            if !exportStatusLabel.isHidden {
                let expH = ceil(exportStatusLabel.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
                place(exportStatusLabel, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: expH))
                cy += expH + 10
            }

            let visibleExportButtons = [saveRecordingButton, shareRecordingButton, discardRecordingButton].filter { !$0.isHidden }
            if !visibleExportButtons.isEmpty {
                if stacked || visibleExportButtons.count == 1 {
                    for btn in visibleExportButtons {
                        let bh = ceil(btn.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
                        place(btn, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: bh))
                        cy += bh + 8
                    }
                    cy -= 8
                } else {
                    // Two primary actions side-by-side; third (Discard) full width below if 3 visible.
                    let topPair = Array(visibleExportButtons.prefix(2))
                    let gap: CGFloat = 10
                    let pairW = (cardInner - gap) / 2
                    let pairH = topPair.map { ceil($0.sizeThatFits(CGSize(width: pairW, height: .greatestFiniteMagnitude)).height) }.max() ?? 44
                    for (idx, btn) in topPair.enumerated() {
                        place(btn, CGRect(x: Self.cardPadding + CGFloat(idx) * (pairW + gap), y: cy, width: pairW, height: pairH))
                    }
                    cy += pairH
                    if visibleExportButtons.count > 2 {
                        let third = visibleExportButtons[2]
                        let bh = ceil(third.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
                        cy += 10
                        place(third, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: bh))
                        cy += bh
                    }
                }
                cy += Self.cardPadding
            } else {
                cy += Self.cardPadding - 10
            }
        }
        place(recordCard, CGRect(x: x, y: y, width: inner, height: cy))
        y += cy + 14

        // Still photo section
        place(stillHeader, CGRect(x: x, y: y, width: inner, height: 32))
        y += 36
        cy = Self.cardPadding
        if !stillBlockedLabel.isHidden {
            let h = ceil(stillBlockedLabel.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
            place(stillBlockedLabel, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: h))
            cy += h + Self.cardPadding
        } else {
            if stacked {
                let rh = ceil(rearStillButton.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
                place(rearStillButton, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: rh))
                cy += rh + 10
                let fh = ceil(frontStillButton.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
                place(frontStillButton, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: fh))
                cy += fh
            } else {
                let gap: CGFloat = 10
                let bw = (cardInner - gap) / 2
                let bh = max(
                    ceil(rearStillButton.sizeThatFits(CGSize(width: bw, height: .greatestFiniteMagnitude)).height),
                    ceil(frontStillButton.sizeThatFits(CGSize(width: bw, height: .greatestFiniteMagnitude)).height)
                )
                place(rearStillButton, CGRect(x: Self.cardPadding, y: cy, width: bw, height: bh))
                place(frontStillButton, CGRect(x: Self.cardPadding + bw + gap, y: cy, width: bw, height: bh))
                cy += bh
            }
            if !stillNoteLabel.isHidden {
                cy += 10
                let nh = ceil(stillNoteLabel.sizeThatFits(CGSize(width: cardInner, height: .greatestFiniteMagnitude)).height)
                place(stillNoteLabel, CGRect(x: Self.cardPadding, y: cy, width: cardInner, height: nh))
                cy += nh
            }
            cy += Self.cardPadding
        }
        place(stillCard, CGRect(x: x, y: y, width: inner, height: cy))
        y += cy + 20

        return ceil(y)
    }
}
