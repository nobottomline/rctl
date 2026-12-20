import Combine
import RctlProtocol
import UIKit

/// Tools → Audio: Listen (device audio, room microphone), Talk with its
/// route, the device speaker, and device-side microphone recording. Always
/// dark like the session stage. Audio keeps running after the sheet closes;
/// the stage indicator then shows it and can stop it.
@MainActor
final class RemoteAudioViewController: UIViewController, RCSheetScrollable {
    let controller: RemoteAudioController
    private let shareFiles: TemporaryShareFiles
    private let scrollView = UIScrollView()
    private let content: RemoteAudioContentView
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private let meterLink = MeterLinkHolder()
    private var lastMessage: String?
    /// The press started Talk (hold); its release decides hold vs latch.
    private var pressStartedTalk = false
    /// The press began while Talk was latched on; its release stops Talk.
    private var pressStopsTalk = false
    private var talkTask: Task<Void, Never>?
    private var shareTask: Task<Void, Never>?
    /// A press shorter than this is a tap and latches Talk on.
    static let tapThreshold: TimeInterval = 0.35

    var sheetScrollView: UIScrollView? { scrollView }

    init(controller: RemoteAudioController, shareFiles: TemporaryShareFiles) {
        self.controller = controller
        self.shareFiles = shareFiles
        content = RemoteAudioContentView(deviceName: controller.deviceName)
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        talkTask?.cancel()
        shareTask?.cancel()
        meterLink.invalidate()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(content)
        view.addSubview(scrollView)

        content.onDone = { [weak self] in self?.close() }
        content.listenRow.onChange = { [weak self] on in self?.controller.setListen(on) }
        content.roomRow.onChange = { [weak self] on in self?.controller.setRoomMicrophone(on) }
        content.speakerRow.onChange = { [weak self] on in self?.controller.setDeviceSpeaker(on) }
        content.routeControl.onChange = { [weak self] index in
            guard RemoteTalkRoute.allCases.indices.contains(index) else { return }
            self?.controller.setTalkRoute(RemoteTalkRoute.allCases[index])
        }
        content.talkButton.onPressBegan = { [weak self] in self?.talkPressBegan() }
        content.talkButton.onPressEnded = { [weak self] duration in self?.talkPressEnded(after: duration) }
        content.talkButton.onPressCancelled = { [weak self] in self?.talkPressCancelled() }
        content.talkButton.onAccessibilityToggle = { [weak self] in self?.toggleLatchedTalk() }
        content.recordingView.onAction = { [weak self] action in self?.perform(action) }
        content.onContentHeightChange = { [weak self] in self?.view.setNeedsLayout() }

        renderer.observe(controller)
        lastMessage = controller.message
        renderer.renderNow()
        // A recording download (LAN or the relay's transfer channel) stops
        // with the app; its partial file is deleted.
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidEnterBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func applicationDidEnterBackground() {
        cancelExport()
    }

    func cancelExport() {
        shareTask?.cancel()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        controller.setVisible(true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateMeterLink()
#if DEBUG
        runDemoScript()
#endif
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // A hold that is still down when the sheet leaves ends with it.
        if pressStartedTalk, controller.talkMode == .hold { controller.stopTalk() }
        pressStartedTalk = false
        pressStopsTalk = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { cancelExport() }
        controller.setVisible(false)
        updateMeterLink()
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

    // MARK: Render

    private func render() {
        content.apply(RemoteAudioPresentation(controller))
        if let message = controller.message, message != lastMessage, view.window != nil {
            RCToast.show(message, tone: .warning, icon: .volume2, duration: 4)
        }
        lastMessage = controller.message
        updateMeterLink()
    }

    // MARK: Meters

    private func updateMeterLink() {
        let wanted = view.window != nil && controller.liveSources.contains { controller.state(of: $0) == .on }
        if wanted, !meterLink.isActive {
            let link = CADisplayLink(target: MeterLinkTarget(self), selector: #selector(MeterLinkTarget.tick(_:)))
            link.preferredFramesPerSecond = 20
            link.add(to: .main, forMode: .common)
            meterLink.set(link)
        } else if !wanted, meterLink.isActive {
            meterLink.invalidate()
        }
    }

    fileprivate func tickMeters() {
        guard view.window != nil else {
            updateMeterLink()
            return
        }
        content.listenRow.meter.setLevel(controller.level(of: .listen))
        content.roomRow.meter.setLevel(controller.level(of: .roomMicrophone))
        content.talkButton.meter.setLevel(controller.level(of: .talk))
    }

    // MARK: Talk

    func talkPressBegan() {
        pressStartedTalk = false
        pressStopsTalk = false
        switch controller.talk {
        case .on, .starting:
            // A press on running Talk stops it on release.
            pressStopsTalk = true
        case .off:
            pressStartedTalk = true
            startTalk(mode: .hold)
        }
    }

    func talkPressEnded(after duration: TimeInterval) {
        if pressStopsTalk {
            pressStopsTalk = false
            controller.stopTalk()
            return
        }
        guard pressStartedTalk else { return }
        pressStartedTalk = false
        if duration < Self.tapThreshold {
            controller.latchTalk()
        } else {
            controller.stopTalk()
        }
    }

    /// A cancelled press never latches. Talk this press started stops; Talk
    /// that was already running before the press keeps running.
    func talkPressCancelled() {
        pressStopsTalk = false
        guard pressStartedTalk else { return }
        pressStartedTalk = false
        controller.stopTalk()
    }

    private func toggleLatchedTalk() {
        if controller.talk == .off {
            startTalk(mode: .latched)
        } else {
            controller.stopTalk()
        }
    }

    private func startTalk(mode: RemoteAudioController.TalkMode) {
        talkTask?.cancel()
        talkTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.controller.startTalk(mode: mode)
            switch result {
            case .permissionDenied:
                self.pressStartedTalk = false
                self.explainMicrophoneDenied()
            case .permissionGranted:
                self.pressStartedTalk = false
                RCToast.show("Microphone allowed", message: "Tap Talk to keep talking, or hold it to talk.",
                             tone: .success, icon: .mic, duration: 3)
            case .started, .superseded, .unavailable, .failed:
                break
            }
        }
    }

    private func explainMicrophoneDenied() {
        RCHaptics.play(.warning)
        RCDialog.present(
            title: "Microphone access is off",
            message: "Talk needs the microphone. Turn on Microphone for this app in Settings.",
            icon: .micOff,
            tone: .neutral,
            actions: [
                RCDialogAction("Not Now", style: .cancel),
                RCDialogAction("Open Settings") {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                },
            ],
            from: self
        )
    }

    // MARK: Recording

    private func perform(_ action: RemoteAudioRecordingView.Action) {
        switch action {
        case .record: controller.startRecording()
        case .stop: controller.stopRecording()
        case .save: saveRecording()
        case .delete: confirmDelete()
        }
    }

    private func confirmDelete() {
        RCHaptics.play(.warning)
        let detail = controller.recording.map { RemoteAudioPresentation.recordingSummary($0) } ?? ""
        RCDialog.present(
            title: "Delete the recording on \(controller.deviceName)?",
            message: detail.isEmpty ? "The file is removed from the device." : "\(detail). The file is removed from the device.",
            icon: .trash2,
            tone: .danger,
            actions: [
                RCDialogAction("Cancel", style: .cancel),
                RCDialogAction("Delete Recording", style: .destructive) { [weak self] in
                    self?.controller.discardRecording()
                },
            ],
            from: self
        )
    }

    private func saveRecording() {
        guard shareTask == nil else { return }
        shareTask = Task { [weak self] in
            guard let self else { return }
            defer { self.shareTask = nil }
            do {
                let file = try await self.controller.exportRecording(into: self.shareFiles)
                guard !Task.isCancelled, self.view.window != nil else {
                    self.shareFiles.remove(file)
                    return
                }
                self.shareFiles.presentShareSheet(for: file, from: self, sourceView: self.content.recordingView)
            } catch is CancellationError {
                return
            } catch {
                RCToast.show("The recording was not saved", message: RemoteAudioController.describe(error),
                             tone: .error, icon: .fileAudio, duration: 4)
            }
        }
    }

#if DEBUG
    private static var demoScriptRan = false

    /// Screenshot hooks for the demo (`--rctl-remote-audio=live|stage`):
    /// `live` turns on Listen and Talk; `stage` does the same and closes the
    /// sheet so the stage indicator shows. Runs once per launch.
    private func runDemoScript() {
        guard controller.services?.isDemo == true, !Self.demoScriptRan,
              let script = DebugLaunch.argument("rctl-remote-audio"), script == "live" || script == "stage" else { return }
        Self.demoScriptRan = true
        controller.setListen(true)
        startTalk(mode: .latched)
        guard script == "stage" else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated { self?.close() }
        }
    }
#endif
}

/// Owns the meter display link so `RemoteAudioViewController.deinit` always
/// invalidates it even if teardown skips `viewDidDisappear`.
private final class MeterLinkHolder: @unchecked Sendable {
    // Only accessed on the main thread (UIKit lifecycle + deinit).
    private var link: CADisplayLink?

    var isActive: Bool { link != nil }

    func set(_ next: CADisplayLink) {
        link?.invalidate()
        link = next
    }

    func invalidate() {
        link?.invalidate()
        link = nil
    }

    deinit {
        link?.invalidate()
    }
}

/// Breaks the display link's strong reference to its target and self-invalidates
/// if the view controller was already released.
@MainActor
private final class MeterLinkTarget: NSObject {
    weak var owner: RemoteAudioViewController?

    init(_ owner: RemoteAudioViewController) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.tickMeters()
    }
}

// MARK: - Presentation

/// What the sheet shows for one controller state.
struct RemoteAudioPresentation: Equatable {
    var listen: RemoteAudioLaneRow.Content
    var room: RemoteAudioLaneRow.Content
    var talkPhase: RemoteTalkButton.Phase
    var talkEnabled: Bool
    var talkNote: String
    var routeIndex: Int?
    var routeEnabled: Bool
    var routeNote: String
    var speaker: RemoteAudioLaneRow.Content
    var recording: RemoteAudioRecordingView.Content

    @MainActor
    init(_ controller: RemoteAudioController) {
        func note(_ capability: RemoteCapability) -> String? {
            controller.availability(of: capability).block?.shortLabel
        }
        let listenBlock = note(.listen)
        listen = RemoteAudioLaneRow.Content(
            title: "Device audio",
            // Fixed text: a status change never changes the row height.
            detail: listenBlock ?? "Hear what the device is playing.",
            glyph: .headphones,
            isOn: controller.listen != .off,
            isBusy: controller.listen == .starting,
            isEnabled: listenBlock == nil || controller.listen != .off
        )
        let roomBlock = note(.roomMicrophone)
        room = RemoteAudioLaneRow.Content(
            title: "Room microphone",
            detail: roomBlock ?? "Hear the room through the device microphone.",
            glyph: .ear,
            isOn: controller.roomMicrophone != .off,
            isBusy: controller.roomMicrophone == .starting,
            isEnabled: roomBlock == nil || controller.roomMicrophone != .off
        )

        let talkBlock = controller.availability(of: .talk).block
        switch controller.talk {
        case .off: talkPhase = .idle
        case .starting: talkPhase = .starting
        case .on: talkPhase = .talking(latched: controller.talkMode == .latched)
        }
        talkEnabled = talkBlock == nil || controller.talk != .off
        talkNote = talkBlock?.message ?? "Your microphone is sent to the device as is, without echo cancellation."

        let routeBlock = note(.talkRoute)
        routeIndex = controller.talkRoute.flatMap { RemoteTalkRoute.allCases.firstIndex(of: $0) }
        routeEnabled = routeBlock == nil && controller.talkRoute != nil && !controller.talkRouteBusy
        if let routeBlock {
            routeNote = "\(routeBlock). Talk uses the route set on the device."
        } else {
            routeNote = controller.talkRoute?.detail ?? "Reading the current route."
        }

        let speakerBlock = note(.deviceSpeaker)
        // Unknown (not read yet, or not reachable) shows off, never a guess.
        let speakerOn = speakerBlock == nil && controller.deviceSpeaker == true
        speaker = RemoteAudioLaneRow.Content(
            title: "Device speaker",
            detail: speakerBlock ?? "Off mutes the device. Listening here still works.",
            glyph: controller.deviceSpeaker == false ? .volumeX : .volume2,
            isOn: speakerOn,
            isBusy: controller.deviceSpeakerBusy,
            isEnabled: speakerBlock == nil && controller.deviceSpeaker != nil,
            showsMeter: false
        )

        let recordingBlock = note(.microphoneRecording)
        let status = controller.recording
        // Without a way to save it, a finished recording still exists and
        // can be deleted; it is never hidden behind an idle row.
        let exportBlock = controller.availability(of: .microphoneRecordingExport).block
        let canSave = exportBlock == nil
        let ready = canSave ? status?.hasFile == true : status?.hasArtifact == true
        let busyAction: RemoteAudioRecordingView.Action? = controller.exportingRecording ? .save
            : (controller.recordingBusy ? (status?.recording == true ? .stop : (ready ? .delete : .record)) : nil)
        if let recordingBlock {
            recording = .init(title: "Record room audio", detail: recordingBlock, glyph: .mic, live: false,
                              actions: [.record], busy: nil, isEnabled: false)
        } else if let status, status.recording {
            recording = .init(title: "Recording on the device", detail: Self.recordingSummary(status), glyph: .circleDot,
                              live: true, actions: [.stop], busy: busyAction, isEnabled: true)
        } else if let status, ready {
            recording = .init(title: "Recording ready",
                              detail: Self.recordingSummary(status) + (exportBlock.map { ". " + $0.message } ?? Self.readyRecordingSuffix),
                              glyph: .fileAudio, live: false, actions: canSave ? [.save, .delete] : [.delete],
                              busy: busyAction, isEnabled: true)
        } else {
            recording = .init(title: "Record room audio", detail: Self.idleRecordingDetail,
                              glyph: .mic, live: false, actions: [.record], busy: busyAction,
                              isEnabled: status != nil)
        }
    }

    static let idleRecordingDetail = "Records the device microphone to a file on the device. It keeps recording if you leave."
    static let readyRecordingSuffix = ". Delete it to record again."
    static let unsavableRecordingSuffix = ". " + RemoteFeatureBlock.deviceUpdateRequired(ControllerOperationsContract.transferFeature).message

    /// Worst-case texts of each recording state, for a fixed card height.
    static let recordingTexts: [(title: String, detail: String)] = [
        ("Record room audio", idleRecordingDetail),
        ("Recording on the device", "00:00:00 · 999.9 MB"),
        ("Recording ready", "00:00:00 · 999.9 MB" + readyRecordingSuffix),
        ("Recording ready", "00:00:00 · 999.9 MB" + unsavableRecordingSuffix),
    ]

    static func recordingSummary(_ status: RemoteMicRecordingStatus) -> String {
        let hours = status.seconds / 3_600
        let minutes = status.seconds / 60 % 60
        let seconds = status.seconds % 60
        let duration = hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
        let size = ByteCountFormatter.string(fromByteCount: status.bytes, countStyle: .file)
        return "\(duration) · \(size)"
    }
}

// MARK: - Content

@MainActor
private final class RemoteAudioContentView: RCView {
    var onDone: (() -> Void)?
    var onContentHeightChange: (() -> Void)?

    let listenRow = RemoteAudioLaneRow(.init(title: "Device audio", detail: "", glyph: .headphones))
    let roomRow = RemoteAudioLaneRow(.init(title: "Room microphone", detail: "", glyph: .ear))
    let talkButton = RemoteTalkButton()
    let routeControl = RCSegmentedControl(items: RemoteTalkRoute.allCases.map { RCSegmentedControl.Item(title: $0.title) })
    let speakerRow = RemoteAudioLaneRow(.init(title: "Device speaker", detail: "", glyph: .volume2, showsMeter: false))
    let recordingView = RemoteAudioRecordingView()

    private let titleLabel = RCLabel("Audio", style: .title2)
    private let subtitleLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary)
    private let doneButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Done")
    private let listenHeader = RCSectionHeader(title: "Listen")
    private let listenCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let listenSeparator = RCSeparator()
    private let talkHeader = RCSectionHeader(title: "Talk")
    private let talkNote = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let routeLabel = RCLabel("Send to", style: .footnoteStrong, color: RCColor.textSecondary)
    private let routeNote = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)
    private let deviceHeader = RCSectionHeader(title: "On the device")
    private let deviceCard = RCSurfaceView(style: .card, cornerRadius: RCRadius.lg)
    private let deviceSeparator = RCSeparator()
    private var presentation: RemoteAudioPresentation?
    private static let gutter: CGFloat = 20

    init(deviceName: String) {
        super.init(frame: .zero)
        subtitleLabel.text = deviceName
    }

    override func setUp() {
        titleLabel.accessibilityTraits = .header
        doneButton.haptic = .selection
        doneButton.onTap = { [weak self] in self?.onDone?() }
        routeControl.accessibilityHint = "Where your voice plays on the device."
        [titleLabel, subtitleLabel, doneButton, listenHeader, listenCard, talkHeader, talkButton, talkNote,
         routeLabel, routeControl, routeNote, deviceHeader, deviceCard].forEach(addSubview)
        [listenRow, listenSeparator, roomRow].forEach(listenCard.contentView.addSubview)
        [speakerRow, deviceSeparator, recordingView].forEach(deviceCard.contentView.addSubview)
        recordingView.reservedTexts = RemoteAudioPresentation.recordingTexts
    }

    func apply(_ next: RemoteAudioPresentation) {
        guard next != presentation else { return }
        let previous = presentation
        presentation = next
        listenRow.configure(next.listen)
        roomRow.configure(next.room)
        talkButton.configure(phase: next.talkPhase, enabled: next.talkEnabled)
        talkNote.text = next.talkNote
        if let index = next.routeIndex { routeControl.setSelectedIndex(index, animated: previous != nil && window != nil) }
        routeControl.isEnabled = next.routeEnabled
        routeControl.alpha = next.routeEnabled || next.routeIndex != nil ? 1 : 0.6
        routeNote.text = next.routeNote
        speakerRow.configure(next.speaker)
        recordingView.configure(next.recording)
        if previous == nil || previous?.talkNote != next.talkNote || previous?.routeNote != next.routeNote ||
            previous?.listen.detail != next.listen.detail || previous?.room.detail != next.room.detail ||
            previous?.speaker.detail != next.speaker.detail || previous?.recording.detail != next.recording.detail ||
            previous?.recording.actions != next.recording.actions {
            setNeedsLayout()
            onContentHeightChange?()
        }
    }

    // MARK: Layout

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: layout(width: size.width, apply: false))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        _ = layout(width: bounds.width, apply: true)
    }

    private func layout(width: CGFloat, apply: Bool) -> CGFloat {
        let available = width - Self.gutter * 2
        let inner = min(available, RCLayout.maxFormWidth)
        let x = Self.gutter + (available - inner) / 2
        func place(_ view: UIView, _ frame: CGRect) {
            if apply { view.frame = frame }
        }
        func height(_ view: UIView, _ width: CGFloat) -> CGFloat {
            ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        var y: CGFloat = 24
        let titleHeight = RCTypography.lineHeight(.title2, compatibleWith: traitCollection)
        let subtitleHeight = RCTypography.lineHeight(.subheadline, compatibleWith: traitCollection)
        place(doneButton, CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36))
        place(titleLabel, CGRect(x: x, y: y, width: inner - 48, height: titleHeight))
        y += titleHeight + 2
        place(subtitleLabel, CGRect(x: x, y: y, width: inner - 48, height: subtitleHeight))
        y += subtitleHeight + 20

        // Listen
        place(listenHeader, CGRect(x: x, y: y, width: inner, height: 32))
        y += 32 + 4
        let listenHeight = height(listenRow, inner)
        let roomHeight = height(roomRow, inner)
        place(listenRow, CGRect(x: 0, y: 0, width: inner, height: listenHeight))
        place(listenSeparator, CGRect(x: 64, y: listenHeight - RCLayout.hairline / 2, width: inner - 64, height: RCLayout.hairline))
        place(roomRow, CGRect(x: 0, y: listenHeight, width: inner, height: roomHeight))
        place(listenCard, CGRect(x: x, y: y, width: inner, height: listenHeight + roomHeight))
        y += listenHeight + roomHeight + 20

        // Talk
        place(talkHeader, CGRect(x: x, y: y, width: inner, height: 32))
        y += 32 + 4
        let buttonHeight = height(talkButton, inner)
        place(talkButton, CGRect(x: x, y: y, width: inner, height: buttonHeight))
        y += buttonHeight + 8
        let talkNoteHeight = height(talkNote, inner - 4)
        place(talkNote, CGRect(x: x + 2, y: y, width: inner - 4, height: talkNoteHeight))
        y += talkNoteHeight + 14
        let routeLabelHeight = RCTypography.lineHeight(.footnoteStrong, compatibleWith: traitCollection)
        place(routeLabel, CGRect(x: x + 2, y: y, width: inner - 4, height: routeLabelHeight))
        y += routeLabelHeight + 6
        let routeHeight = max(40, ceil(routeControl.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height))
        place(routeControl, CGRect(x: x, y: y, width: inner, height: routeHeight))
        y += routeHeight + 8
        let routeNoteHeight = height(routeNote, inner - 4)
        place(routeNote, CGRect(x: x + 2, y: y, width: inner - 4, height: routeNoteHeight))
        y += routeNoteHeight + 20

        // On the device
        place(deviceHeader, CGRect(x: x, y: y, width: inner, height: 32))
        y += 32 + 4
        let speakerHeight = height(speakerRow, inner)
        let recordingHeight = height(recordingView, inner)
        place(speakerRow, CGRect(x: 0, y: 0, width: inner, height: speakerHeight))
        place(deviceSeparator, CGRect(x: 64, y: speakerHeight - RCLayout.hairline / 2, width: inner - 64, height: RCLayout.hairline))
        place(recordingView, CGRect(x: 0, y: speakerHeight, width: inner, height: recordingHeight))
        place(deviceCard, CGRect(x: x, y: y, width: inner, height: speakerHeight + recordingHeight))
        y += speakerHeight + recordingHeight + 24
        return ceil(y)
    }
}
