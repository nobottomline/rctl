import Combine
import RctlClient
import RctlProtocol
import RctlRealtime
import UIKit

/// What a remote session connects to.
enum RemoteSessionTarget: Equatable {
    case local(LocalDeviceProfile)
    case relay(deviceID: String)
}

/// Full-screen remote screen/camera session on the black stage.
///
/// Lifecycle:
/// - connects on first appearance; suspends when the scene resigns active and
///   resumes when it becomes active again, only while this screen is in the stack;
/// - disconnects when popped or removed from the stack;
/// - the video view is attached to the session only while it is in a window.
///
/// Safety: every (re)connection, interruption and suspension returns to View
/// (enforced by the model). Control requires an explicit tap and is selectable
/// only while `canControl`. Remote input, Home and the keyboard exist only while
/// controls are enabled; the keyboard panel closes itself when they are not.
@MainActor
final class RemoteSessionViewController: RCViewController, AppRoutable, RemoteInputHost {
    let route: AppRoute
    private let environment: AppEnvironment
    private let target: RemoteSessionTarget
    /// Nil when the relay device disappeared before the screen opened (the
    /// screen then never connects), or in the Debug screenshot demo.
    private let model: RemoteSessionModel?
    private let deviceName: String
    private let accessPath: RemoteAccessPathPresentation?
#if DEBUG
    private var demo: RemoteSessionDemo?
#endif

    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }
    private var lifecycleObservation: AnyCancellable?
    private var diagnosticsObservation: AnyCancellable?

    private var viewport: RemoteViewportView?
    private var header: RemoteSessionHeaderView?
    private let dock = RemoteControlDockView()
    private let statusOverlay = RemoteStatusOverlayView()
    private var keyboardPanel: RemoteKeyboardPanelView?
    private weak var toolsController: RemoteToolsViewController?
    /// Created when the Audio tool first opens (`RemoteAudioStageHosting`).
    private var audioIndicator: RemoteAudioStageIndicator?
    private lazy var toolCoordinator: RemoteToolCoordinator? = makeToolCoordinator()
    private(set) var cameraLeaseController: RemoteCameraLeaseController?
    var lastAppliedQualityPreset: DeviceQualityPreset?
#if DEBUG
    private(set) lazy var demoCameraService = DemoRemoteCameraService(
        initiallyLive: demo?.snapshot.media == .camera
    )
    private(set) lazy var demoClipboardService = DemoRemoteClipboardService()
    private(set) lazy var demoQualityService = DemoRemoteQualityService()
    /// The relay demo device's terminal channel, set with its operations peer.
    private(set) var demoRelayTerminal: RemoteRelayDemoTerminal?
#endif

    var currentMediaRole: ControllerMediaRole {
#if DEBUG
        if let demo { return demo.snapshot.media }
#endif
        return model?.media ?? .screen
    }

    var currentDeviceOrientation: Int {
#if DEBUG
        if let demo, demo.orientation == .landscapeRight { return 4 }
#endif
        return model?.deviceOrientation ?? 1
    }

    var latestDiagnostics: RctlRealtimeDiagnostics { currentDiagnostics }

    func captureViewportFrame() async -> UIImage? {
        await viewport?.snapshotCurrentFrame()
    }

    func selectMediaRole(_ media: ControllerMediaRole) {
        selectMedia(media)
    }
    /// Trackpad, physical keyboard, pasted text and macros for this session.
    private(set) var inputController: RemoteInputController?
    private let trackpadOverlay = RemoteTrackpadOverlayView()
    private let inputLayer = RemoteStageInputLayer()
    private var linkObservation: AnyCancellable?
    private var featureContextObservation: AnyCancellable?
    private var freezeTracker = RemoteFreezeTracker()
    private var linkNotice = RemoteLinkNoticePolicy()
    private(set) var linkHealth: RemoteLinkHealth?
    private var linkRefresh: DispatchWorkItem?
    private var compatibilityDismissed = false

    private func makeToolCoordinator() -> RemoteToolCoordinator? {
        let authentication = environment.deviceOwnerAuthentication
        if let model {
            return RemoteToolCoordinator(services: model.services, model: model, host: self, authentication: authentication)
        }
#if DEBUG
        if demo != nil, let context = currentFeatureContext {
            // The relay demo talks to an in-memory device behind the
            // operations, transfer and terminal channels.
            let device = context.isLocal ? nil : RemoteRelayDemoOperations.makeDevice()
            demoRelayTerminal = device?.terminal
            let services = RemoteDeviceServices(
                http: nil, operations: device?.client, transfers: device?.transfers,
                realtime: RctlRealtimeSession { _ in }, deviceName: deviceName,
                featureContext: context, isDemo: true
            )
            return RemoteToolCoordinator(services: services, model: nil, host: self, authentication: authentication)
        }
#endif
        return nil
    }

    private func configureCameraLease() {
        guard cameraLeaseController == nil, let services = toolCoordinator?.services, services.featureContext.isLocal else {
            return
        }
        let service: (any RemoteCameraServicing)?
#if DEBUG
        if services.isDemo {
            service = demoCameraService
        } else {
            service = services.http.map(LiveRemoteCameraService.init)
        }
#else
        service = services.http.map(LiveRemoteCameraService.init)
#endif
        let lease = RemoteCameraLeaseController(services: services, service: service)
        lease.setSessionMedia(currentMediaRole)
        services.onInvalidate { [weak lease] in
            MainActor.assumeIsolated { lease?.invalidate() }
        }
        cameraLeaseController = lease
    }
    private var missingState: (topBar: RCTopBar, empty: RCEmptyStateView)?

    private var presentation: RemoteSessionPresentation?
    private var toolsDiagnostics: RctlRealtimeDiagnostics?
    private var toolsFeatureContext: RemoteFeatureContext?
    private var cachedToolEntries: [RemoteToolEntryPresentation] = []
    /// The user wants the keyboard panel (it may still be waiting for the keyboard).
    private var keyboardVisible = false
    private var keyboardOverlap: CGFloat = 0
    private var panelPhase: KeyboardPanelPhase = .hidden
    /// The panel is visible or animating out.
    private var panelOnScreen = false
    /// Invalidates deferred focus and fallback reveals from an earlier toggle.
    private var keyboardToggle = 0

    private enum KeyboardPanelPhase {
        case hidden
        /// Focus was requested; the panel appears with the keyboard's own animation.
        case awaitingKeyboard
        case shown
    }

    private struct KeyboardTiming {
        let duration: TimeInterval
        let options: UIView.AnimationOptions
    }
    private var didStartSession = false
    private var tornDown = false

    init(environment: AppEnvironment, target: RemoteSessionTarget) {
        self.environment = environment
        self.target = target
        var name = ""
        var path: RemoteAccessPathPresentation?
        var relayDevice: ControllerDevice?
        switch target {
        case let .local(device):
            route = .localControl(device)
            name = device.name
            path = RemoteAccessPathPresentation(.lan(device.address))
        case let .relay(deviceID):
            route = .relayControl(deviceID: deviceID)
            // The name is captured once. A device that
            // is gone at creation shows an explanation and never connects.
            relayDevice = environment.appModel.devices.first { $0.id == deviceID }
            if let relayDevice {
                name = relayDevice.name
                path = RemoteAccessPathPresentation(.relay(origin: environment.appModel.profile?.origin))
            }
        }
#if DEBUG
        var demo = RemoteSessionDemo.fromLaunchArguments(target: target)
        if demo?.state == .missing {
            demo = nil
            path = nil
        }
        self.demo = demo
        let forcesMissing = DebugLaunch.argument("rctl-remote-demo") == "missing"
        if let demo {
            if name.isEmpty { name = "Studio iPad" }
            path = RemoteAccessPathPresentation(demo.accessPath)
        }
        let createsModel = demo == nil && !forcesMissing
#else
        let createsModel = true
#endif
        var model: RemoteSessionModel?
        if createsModel {
            switch target {
            case let .local(device):
                model = RemoteSessionModel(
                    appModel: environment.appModel,
                    target: .local(device.address),
                    localClient: environment.localDevices.client,
                    deviceName: device.name
                )
            case .relay:
                model = relayDevice.map { RemoteSessionModel(appModel: environment.appModel, deviceID: $0.id, deviceName: $0.name) }
            }
        }
        if let model { path = RemoteAccessPathPresentation(model.accessPath) }
        self.model = model
        deviceName = name
        accessPath = path
        super.init(chrome: .stage)
    }

    private var isSessionScreen: Bool {
#if DEBUG
        if demo != nil { return true }
#endif
        return model != nil
    }

    // MARK: View lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        guard isSessionScreen, let path = accessPath else {
            buildMissingState()
            return
        }
        let viewport = RemoteViewportView()
        let header = RemoteSessionHeaderView(deviceName: deviceName, path: path)
        self.viewport = viewport
        self.header = header
        view.addSubview(viewport)
        trackpadOverlay.isHidden = true
        view.addSubview(trackpadOverlay)
        view.addSubview(statusOverlay)
        view.addSubview(inputLayer)
        view.addSubview(dock)
        view.addSubview(header)
        updateAccessibilityOrder()

        header.onBack = { [weak self] in self?.environment.router.pop() }
        statusOverlay.onReconnect = { [weak self] in self?.reconnect() }
        dock.onSelectMedia = { [weak self] media in self?.selectMedia(media) }
        dock.onSelectMode = { [weak self] mode in self?.selectMode(mode) }
        dock.onHome = { [weak self] in self?.sendHardware(.home) }
        dock.onKeyboard = { [weak self] in self?.setKeyboardVisible(self?.presentation?.controlsEnabled == true) }
        dock.onTools = { [weak self] in
            self?.setKeyboardVisible(false)
            self?.presentTools()
        }

        if let model {
            viewport.session = model.session
            viewport.onTouch = { [weak model] event in
                model?.sendTouch(phase: event.phase.rawValue, finger: event.finger, x: event.x, y: event.y)
            }
            renderer.observe(model)
            featureContextObservation = model.services.$featureContext
                .dropFirst()
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.renderer.setNeedsRender() }
                }
            linkObservation = model.diagnosticsDidChange.sink { [weak self] in
                MainActor.assumeIsolated { self?.updateLinkHealth() }
            }
        }
#if DEBUG
        if let demo { viewport.showDemoPlaceholder(RemoteSessionDemo.placeholderImage(media: demo.snapshot.media)) }
#endif
        setUpInput(viewport: viewport)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)

        // Only changes matter; the
        // first appearance connects on its own.
        lifecycleObservation = environment.lifecycle.$isActive
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] active in
                MainActor.assumeIsolated { self?.sceneActivityChanged(active) }
            }
        configureCameraLease()
        renderer.renderNow()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateKeyFocus()
        guard !didStartSession, !tornDown, isSessionScreen else { return }
        didStartSession = true
        if let model {
            Task { await model.connect() }
        }
#if DEBUG
        // A forced demo orientation rotates after appearance; hooks that present
        // or focus something wait until it settled.
        let settle: TimeInterval = demo?.orientation == nil ? 0 : 1
        switch demo?.state {
        case .keyboard:
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
                MainActor.assumeIsolated { self?.setKeyboardVisible(true) }
            }
        case .tools:
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
                MainActor.assumeIsolated { self?.presentTools() }
            }
        case .lock:
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
                MainActor.assumeIsolated { self?.presentTools() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + settle + 0.8) { [weak self] in
                MainActor.assumeIsolated { self?.toolsController?.presentLockConfirmation() }
            }
        case .sourceMenu:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                MainActor.assumeIsolated { self?.dock.openSourceMenu() }
            }
        case .cycle: runDemoCycle(step: 0)
        default: break
        }
        if let raw = DebugLaunch.argument("rctl-remote-tool"), let tool = RemoteTool(rawValue: raw) {
            DispatchQueue.main.asyncAfter(deadline: .now() + settle + 0.4) { [weak self] in
                MainActor.assumeIsolated { self?.toolCoordinator?.open(tool) }
            }
        }
#endif
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || parent == nil {
            tearDown()
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        // Covers stack replacement while this screen was not visible.
        if parent == nil { tearDown() }
    }

#if DEBUG
    private func runDemoCycle(step: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.tornDown, self.demo != nil else { return }
                let state = RemoteSessionDemo.cycleScript[step % RemoteSessionDemo.cycleScript.count]
                self.demo?.show(state)
                self.viewport?.showDemoPlaceholder(RemoteSessionDemo.placeholderImage(media: self.demo?.snapshot.media ?? .screen))
                self.renderer.renderNow()
                if state == .keyboard { self.setKeyboardVisible(true) }
                self.runDemoCycle(step: step + 1)
            }
        }
    }
#endif

    private func sceneActivityChanged(_ active: Bool) {
        guard !tornDown else { return }
        cameraLeaseController?.setAppActive(active)
        guard let model else { return }
        if active {
            Task { await model.resume() }
        } else {
            model.suspend()
        }
    }

    private func tearDown() {
        guard !tornDown else { return }
        tornDown = true
        lifecycleObservation = nil
        diagnosticsObservation = nil
        NotificationCenter.default.removeObserver(self)
        keyboardPanel?.resignFocus()
        featureContextObservation = nil
        linkObservation = nil
        linkRefresh?.cancel()
        linkRefresh = nil
        // Release held touches and keys through the model before the session closes.
        inputController?.invalidate()
        trackpadOverlay.reset()
        viewport?.inputEnabled = false
        cameraLeaseController?.invalidate()
        cameraLeaseController = nil
        // Ends every tool's transfers, sockets and media with the session.
        model?.endSession()
        toolCoordinator?.services.invalidate()
        renderer.cancelAll()
    }

    // MARK: Render

    private func currentSnapshot() -> RemoteSessionSnapshot? {
#if DEBUG
        if let demo { return demo.snapshot }
#endif
        guard let model, let accessPath else { return nil }
        return RemoteSessionSnapshot(
            state: model.state,
            videoAvailable: model.videoAvailable,
            videoHealth: model.videoHealth,
            media: model.media,
            interactionMode: model.interactionMode,
            canControl: model.canControl,
            reconnecting: model.reconnecting,
            reconnectAttempt: model.reconnectAttempt,
            errorMessage: model.errorMessage,
            isLocal: accessPath.isLocal
        )
    }

    private var currentFeatureContext: RemoteFeatureContext? {
#if DEBUG
        if let demo {
            let local = demo.accessPath.label == "LAN"
            let open: RctlRealtimeChannelState = .open
            return RemoteFeatureContext(
                isLocal: local,
                scopes: local ? nil : ["screen.view", "device.control", "audio.listen", "microphone.talk", "camera", "terminal",
                                       "files.read", "files.write", "system.destructive"],
                deviceFeatures: ["screen.webrtc", "camera.live", "audio.playback", "audio.room_mic", "audio.virtual_mic",
                                 "files.streaming", "media.library", "terminal.pty", "destructive.confirmation",
                                 "controller.operations_v1", "controller.transfer_v2", "controller.terminal_v1",
                                 RemoteFeatureContext.controllerIdentityFeature],
                // Like a device, the camera peer has no transfer channel.
                channels: ["control": open, "audio": open, "room-mic": open, "mic-in": open, "pointer": open, "pointer-motion": open,
                           "state": open, "controller-operations": open, "controller-terminal": open]
                    .merging(demo.snapshot.media == .camera ? [:] : ["controller-transfer": open]) { $1 },
                connected: demo.snapshot.state == .connected,
                showsCamera: demo.snapshot.media == .camera,
                relayFeatures: local ? nil : [RemoteFeatureContext.controllerIdentityFeature]
            )
        }
#endif
        return model?.services.featureContext
    }

    private var currentDiagnostics: RctlRealtimeDiagnostics {
#if DEBUG
        if let demo { return demo.diagnostics }
#endif
        return model?.diagnostics ?? RctlRealtimeDiagnostics()
    }

    private func render() {
        guard !tornDown, let snapshot = currentSnapshot() else { return }
        let next = RemoteSessionPresentation(snapshot)
        let previous = presentation
        if next != previous {
            presentation = next
            let animated = previous != nil && view.window != nil
            header?.apply(next, animated: animated)
            dock.apply(next)
            statusOverlay.apply(next.overlay, animated: animated)
            if !next.controlsEnabled, keyboardVisible {
                setKeyboardVisible(false)
            }
            if previous?.isControlMode != next.isControlMode {
                updateSystemGestureDeferral()
            }
        }
        renderInput()
        updateLinkHealth()
        renderTools()
    }

    private func resolvedToolEntries() -> [RemoteToolEntryPresentation] {
        let context = currentFeatureContext
        if context == toolsFeatureContext && !cachedToolEntries.isEmpty {
            return cachedToolEntries
        }
        toolsFeatureContext = context
        let entries = RemoteToolEntryPresentation.all(in: context)
        cachedToolEntries = entries
        return entries
    }

    private func renderTools() {
        guard let toolsController, let presentation else { return }
        let diagnostics = currentDiagnostics
        let tools = RemoteToolsPresentation(
            diagnostics: diagnostics == toolsDiagnostics ? toolsController.currentDiagnostics : RemoteDiagnosticsPresentation(diagnostics),
            actionsEnabled: presentation.controlsEnabled,
            tools: resolvedToolEntries(),
            link: linkHealth
        )
        toolsDiagnostics = diagnostics
        toolsController.update(tools)
    }

    // MARK: Actions

    private func selectMedia(_ media: ControllerMediaRole) {
        setKeyboardVisible(false)
        cameraLeaseController?.setSessionMedia(media)
#if DEBUG
        if demo != nil {
            demo?.selectMedia(media)
            viewport?.showDemoPlaceholder(RemoteSessionDemo.placeholderImage(media: media))
            renderer.setNeedsRender()
            return
        }
#endif
        guard let model else { return }
        Task { await model.selectMedia(media) }
    }

    private func selectMode(_ mode: RemoteInteractionMode) {
        if mode != .control { setKeyboardVisible(false) }
#if DEBUG
        if demo != nil {
            demo?.selectMode(mode)
            renderer.setNeedsRender()
            return
        }
#endif
        model?.setInteractionMode(mode)
        // A refused Control request still re-renders and snaps the segment back.
        renderer.setNeedsRender()
    }

    private func sendHardware(_ action: RemoteHardwareAction) {
        model?.sendHardware(action)
    }

    private func reconnect() {
#if DEBUG
        if demo != nil {
            demo?.reconnect()
            renderer.setNeedsRender()
            return
        }
#endif
        guard let model else { return }
        Task { await model.connect() }
    }

    private func sendText(_ text: String) -> RemoteTextInputResult {
        guard let inputController else {
            return model?.sendText(text) ?? .rejected(message: "Control mode is required for keyboard input.")
        }
        return inputController.sendText(text) { [weak self] result in
            self?.keyboardPanel?.completePendingSend(result)
        }
    }

    private func presentTools() {
        guard toolsController == nil, !tornDown, let path = accessPath, let presentation else { return }
        let diagnostics = currentDiagnostics
        let controller = RemoteToolsViewController(
            deviceName: deviceName,
            path: path,
            tools: RemoteToolsPresentation(diagnostics: RemoteDiagnosticsPresentation(diagnostics), actionsEnabled: presentation.controlsEnabled,
                                           tools: resolvedToolEntries(), link: linkHealth)
        )
        toolsDiagnostics = diagnostics
        controller.onHardware = { [weak self] action in self?.sendHardware(action) }
        controller.onReconnect = { [weak self] in self?.reconnect() }
        controller.onOrientation = { [weak self] in
            guard let self, !self.tornDown else { return }
            self.toolCoordinator?.openOrientation()
        }
        controller.onOpenTool = { [weak self] tool in
            guard let self, !self.tornDown else { return }
            self.toolCoordinator?.open(tool)
        }
        toolsController = controller
        if let model {
            diagnosticsObservation = model.diagnosticsDidChange.sink { [weak self] in
                MainActor.assumeIsolated { self?.handleDiagnosticsUpdate() }
            }
        }
        RCSheet.present(controller, from: self, detents: [.fitting, .large])
    }

    private func handleDiagnosticsUpdate() {
        guard !tornDown, toolsController != nil else {
            diagnosticsObservation = nil
            return
        }
        renderTools()
    }

    // MARK: Input tools

    private func setUpInput(viewport: RemoteViewportView) {
        guard let services = toolCoordinator?.services else { return }
#if DEBUG
        let demoControl: (() -> Bool)? = demo == nil ? nil : { [weak self] in self?.presentation?.controlsEnabled == true }
#else
        let demoControl: (() -> Bool)? = nil
#endif
        let controller = RemoteInputController(services: services, model: model, demoControl: demoControl)
        inputController = controller
        trackpadOverlay.controller = controller
        controller.onChange = { [weak self] in self?.renderInput() }
        controller.onNotice = { message, icon in
            RCHaptics.play(.warning)
            RCToast.show(message, tone: .warning, icon: icon, duration: 3)
        }
        inputLayer.onExitTrackpad = { [weak controller] in controller?.setTrackpad(false) }
        inputLayer.onTogglePause = { [weak controller] in
            guard let controller else { return }
            if controller.isRecording { controller.toggleRecordingPause() } else { controller.togglePlaybackPause() }
        }
        inputLayer.onStop = { [weak controller] in
            guard let controller else { return }
            if controller.isRecording { controller.stopRecording() } else { controller.stopPlayback() }
        }
        inputLayer.onDismissCompatibility = { [weak self] in
            self?.compatibilityDismissed = true
            self?.renderInput()
        }
#if DEBUG
        if demo != nil {
            viewport.onTouch = { [weak controller] event in
                controller?.recordDemo(.touch(phase: event.phase.rawValue, finger: event.finger, x: event.x, y: event.y))
            }
        }
#endif
    }

    private func updateAccessibilityOrder() {
        view.accessibilityElements = [header, statusOverlay, audioIndicator, inputLayer,
                                      trackpadOverlay.isHidden ? nil : trackpadOverlay,
                                      viewport, keyboardPanel, dock].compactMap { $0 }
    }

    /// Stage chrome for the input tools and which surface takes touches.
    private func renderInput() {
        guard !tornDown, let presentation else { return }
        let animated = view.window != nil
        let activity = inputController?.activity ?? .none
        inputLayer.apply(activity: activity, animated: animated)
        let trackpad = inputController?.trackpadEnabled == true
        if trackpadOverlay.isHidden == trackpad {
            trackpadOverlay.isHidden = !trackpad
            if trackpad { trackpadOverlay.showGuide() } else { trackpadOverlay.reset() }
            updateAccessibilityOrder()
        }
        viewport?.inputEnabled = presentation.controlsEnabled && (inputController?.stageTouchesEnabled ?? true)
        // Clipboard availability (and with it Unicode paste) changes with the
        // channels and device features, after the panel was built.
        keyboardPanel?.allowsUnicode = inputController?.acceptsUnicodeText ?? false
        inputLayer.apply(compatibility: compatibilityDismissed ? nil : RemoteCompatibilityNotice.message(device: deviceProtocol),
                         animated: animated)
        updateKeyFocus()
    }

    private var deviceProtocol: WireProtocolVersion? {
#if DEBUG
        if demo != nil, DebugLaunch.argument("rctl-remote-demo-compat") == "newer" {
            return WireProtocolVersion(major: WireProtocolVersion.current.major, minor: WireProtocolVersion.current.minor + 1)
        }
#endif
        return model?.deviceProtocol
    }

    private var linkInput: RemoteLinkHealth.Input? {
#if DEBUG
        if let demo {
            var diagnostics = demo.diagnostics
            if DebugLaunch.argument("rctl-remote-demo-link") == "slow", diagnostics.roundTripMilliseconds != nil {
                diagnostics.roundTripMilliseconds = 142
            }
            return RemoteLinkHealth.Input(state: demo.snapshot.state, reconnecting: demo.snapshot.reconnecting,
                                          videoHealth: demo.snapshot.videoHealth, videoAvailable: demo.snapshot.videoAvailable,
                                          diagnostics: diagnostics, isLocal: demo.snapshot.isLocal)
        }
#endif
        guard let model, let accessPath else { return nil }
        return RemoteLinkHealth.Input(state: model.state, reconnecting: model.reconnecting, videoHealth: model.videoHealth,
                                      videoAvailable: model.videoAvailable, diagnostics: model.diagnostics,
                                      isLocal: accessPath.isLocal)
    }

    /// Recomputes the link status; the notice shows trouble for a few seconds
    /// and a freeze keeps the status amber for its window.
    private func updateLinkHealth() {
        guard !tornDown, var input = linkInput else { return }
        let now = ProcessInfo.processInfo.systemUptime
        freezeTracker.observe(input.videoHealth, at: now)
        input.recentFreeze = freezeTracker.recentFreeze(at: now)
        let health = RemoteLinkHealth(input)
        let reason = linkNotice.update(health, at: now)
        inputLayer.apply(linkReason: reason, animated: view.window != nil)
        if health != linkHealth {
            linkHealth = health
            renderTools()
        }
        // Re-evaluate once when the notice or the freeze window ends.
        let deadlines = [reason == nil ? nil : linkNotice.shownUntil,
                         input.recentFreeze ? freezeTracker.freezeWindowEnd() : nil].compactMap { $0 }
        linkRefresh?.cancel()
        linkRefresh = nil
        if let next = deadlines.min() {
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.updateLinkHealth() } }
            linkRefresh = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, next - now + 0.02), execute: work)
        }
    }

    // MARK: Physical keyboard

    override var canBecomeFirstResponder: Bool { presentation?.controlsEnabled == true }

    /// The stage takes physical key presses while Control is on and the text
    /// panel does not have focus.
    private func updateKeyFocus() {
        // A sheet over the stage owns focus (it may have its own text field).
        guard !tornDown, view.window != nil, presentedViewController == nil else { return }
        let wantsKeys = presentation?.controlsEnabled == true && keyboardPanel?.hasFocus != true
        if wantsKeys, !isFirstResponder {
            becomeFirstResponder()
        } else if !wantsKeys, isFirstResponder {
            resignFirstResponder()
        }
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { inputController?.releaseKeyboard() }
        return resigned
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // Keys the text panel did not consume bubble up here; they belong to it.
        let panelFocused = keyboardPanel?.hasFocus == true
        let unhandled = presses.filter { press in
            guard #available(iOS 13.4, *), !panelFocused, let key = press.key, let input = inputController else { return true }
            return !input.keyPressed(usage: key.keyCode.rawValue)
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releasePresses(presses, event: event, cancelled: false)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releasePresses(presses, event: event, cancelled: true)
    }

    private func releasePresses(_ presses: Set<UIPress>, event: UIPressesEvent?, cancelled: Bool) {
        let unhandled = presses.filter { press in
            guard #available(iOS 13.4, *), let key = press.key, let input = inputController else { return true }
            return !input.keyReleased(usage: key.keyCode.rawValue)
        }
        guard !unhandled.isEmpty else { return }
        if cancelled { super.pressesCancelled(unhandled, with: event) } else { super.pressesEnded(unhandled, with: event) }
    }

    // MARK: Keyboard panel

    private func makeKeyboardPanel() -> RemoteKeyboardPanelView {
        if let keyboardPanel { return keyboardPanel }
        let panel = RemoteKeyboardPanelView()
        panel.isHidden = true
        panel.alpha = 0
        panel.onSendText = { [weak self] text in
            self?.sendText(text) ?? .rejected(message: "Control mode is required for keyboard input.")
        }
        panel.onSendKey = { [weak self] key in
#if DEBUG
            if self?.demo != nil { return }
#endif
            self?.model?.sendKeyboard(key)
        }
        panel.allowsUnicode = inputController?.acceptsUnicodeText ?? false
        panel.onClose = { [weak self] in self?.setKeyboardVisible(false) }
        panel.onHeightChange = { [weak self] in
            guard let self, self.panelPhase == .shown else { return }
            self.view.setNeedsLayout()
            RCMotion.animate(RCMotion.snappy) { self.view.layoutIfNeeded() }
        }
        view.insertSubview(panel, belowSubview: header ?? dock)
        keyboardPanel = panel
        updateAccessibilityOrder()
        return panel
    }

    /// Opening waits for the system keyboard and then moves the panel with the
    /// keyboard's own duration and curve, so it arrives attached to it instead
    /// of appearing first and riding up afterwards. Without a docked keyboard
    /// (hardware keyboard, floating iPad keyboard) the panel springs in on its own.
    private func setKeyboardVisible(_ visible: Bool, animated: Bool = true) {
        guard visible != keyboardVisible else { return }
        if visible, presentation?.controlsEnabled != true { return }
        keyboardVisible = visible
        keyboardToggle &+= 1
        let toggle = keyboardToggle
        let animate = animated && view.window != nil
        if visible {
            let panel = makeKeyboardPanel()
            panelPhase = .awaitingKeyboard
            // Parks the hidden panel where it starts from.
            view.setNeedsLayout()
            view.layoutIfNeeded()
            guard animate else {
                revealKeyboardPanel(timing: nil, animated: false)
                return
            }
            // Becoming first responder loads the keyboard (hundreds of ms the
            // first time); the tap's feedback is committed before it blocks.
            DispatchQueue.main.async { [weak self, weak panel] in
                MainActor.assumeIsolated {
                    guard let self, let panel, self.keyboardToggle == toggle else { return }
                    panel.focus()
                    guard self.panelPhase == .awaitingKeyboard else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.keyboardToggle == toggle, self.panelPhase == .awaitingKeyboard else { return }
                            self.revealKeyboardPanel(timing: nil, animated: true)
                        }
                    }
                }
            }
        } else {
            panelPhase = .hidden
            // A docked keyboard reports its hide synchronously and the panel leaves with it.
            keyboardPanel?.resignFocus()
            if panelOnScreen {
                concealKeyboardPanel(timing: nil, animated: animate)
            }
            updateKeyFocus()
        }
    }

    private func revealKeyboardPanel(timing: KeyboardTiming?, animated: Bool) {
        guard let panel = keyboardPanel else { return }
        panelPhase = .shown
        panelOnScreen = true
        panel.isHidden = false
        view.setNeedsLayout()
        if animated {
            // The dock leaves quickly so the two never read as stacked.
            RCMotion.animate(duration: 0.12, animations: { self.dock.alpha = 0 }, completion: { [weak self] _ in
                guard let self, self.panelPhase == .shown else { return }
                self.dock.isHidden = true
            })
            if let timing {
                UIView.animate(withDuration: timing.duration, delay: 0, options: timing.options, animations: { self.view.layoutIfNeeded() })
                RCMotion.animate(duration: min(0.2, max(timing.duration, 0.1))) { panel.alpha = 1 }
            } else {
                if !RCMotion.reduceMotion { panel.transform = CGAffineTransform(translationX: 0, y: 14) }
                RCMotion.animate(RCMotion.standard) {
                    self.view.layoutIfNeeded()
                    panel.alpha = 1
                    panel.transform = .identity
                }
            }
        } else {
            dock.alpha = 0
            dock.isHidden = true
            panel.alpha = 1
            panel.transform = .identity
            view.layoutIfNeeded()
            panel.focus()
        }
        UIAccessibility.post(notification: .layoutChanged, argument: panel)
    }

    private func concealKeyboardPanel(timing: KeyboardTiming?, animated: Bool) {
        guard let panel = keyboardPanel, panelOnScreen else { return }
        panelOnScreen = false
        dock.isHidden = false
        view.setNeedsLayout()
        if animated {
            RCMotion.animate(duration: 0.12, animations: { panel.alpha = 0 }, completion: { [weak self] _ in
                guard let self, self.panelPhase == .hidden else { return }
                panel.isHidden = true
                panel.transform = .identity
            })
            if let timing {
                UIView.animate(withDuration: timing.duration, delay: 0, options: timing.options, animations: { self.view.layoutIfNeeded() })
            } else {
                RCMotion.animate(RCMotion.standard) { self.view.layoutIfNeeded() }
            }
            if dock.alpha < 1, !RCMotion.reduceMotion { dock.transform = CGAffineTransform(translationX: 0, y: 14) }
            RCMotion.animate(RCMotion.standard) {
                self.dock.alpha = 1
                self.dock.transform = .identity
            }
        } else {
            panel.alpha = 0
            panel.isHidden = true
            dock.alpha = 1
            dock.transform = .identity
            view.layoutIfNeeded()
        }
        UIAccessibility.post(notification: .layoutChanged, argument: dock)
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard let info = notification.userInfo,
              let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        // Only a keyboard docked to the bottom edge overlaps the chrome; floating
        // and split iPad keyboards report frames that must not lift the panel.
        let overlap = notification.name == UIResponder.keyboardWillHideNotification
            ? 0
            : RCKeyboardObserver.overlap(of: endFrame, in: view)
        let changed = abs(overlap - keyboardOverlap) > 0.5
        keyboardOverlap = overlap
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        let curve = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 7
        let timing = KeyboardTiming(
            duration: duration,
            options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState, .allowUserInteraction]
        )
        let animated = view.window != nil && duration > 0
        switch panelPhase {
        case .awaitingKeyboard:
            if overlap > 0 { revealKeyboardPanel(timing: timing, animated: animated) }
        case .shown:
            guard changed else { return }
            view.setNeedsLayout()
            if animated {
                UIView.animate(withDuration: timing.duration, delay: 0, options: timing.options, animations: { self.view.layoutIfNeeded() })
            }
        case .hidden:
            if panelOnScreen {
                concealKeyboardPanel(timing: timing, animated: animated)
            } else if changed {
                view.setNeedsLayout()
            }
        }
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let header, let viewport else {
            layoutMissingState()
            return
        }
        let size = view.bounds.size
        let safe = view.safeAreaInsets
        let style = RemoteSessionLayout.style(for: size)
        header.style = style == .rail ? .rail : .bar
        dock.axis = style == .rail ? .vertical : .horizontal

        let headerSize = header.sizeThatFits(CGSize(width: size.width, height: .greatestFiniteMagnitude))
        let dockSize = style == .bars
            ? dock.sizeThatFits(CGSize(width: RemoteSessionLayout.dockAvailableWidth(size: size, safeArea: safe), height: .greatestFiniteMagnitude))
            : dock.sizeThatFits(.zero)
        var input = RemoteSessionLayout.Input(
            size: size,
            safeArea: safe,
            style: style,
            headerHeight: headerSize.height,
            headerWidth: headerSize.width,
            dockSize: dockSize,
            keyboardOverlap: keyboardOverlap
        )
        let resting = RemoteSessionLayout(input)
        var active = resting
        if let panel = keyboardPanel {
            panel.isCompact = style == .rail
            let panelWidth = style == .bars
                ? RemoteSessionLayout.dockAvailableWidth(size: size, safeArea: safe)
                : RemoteSessionLayout.railPanelAvailableWidth(size: size, safeArea: safe, headerWidth: headerSize.width)
            input.keyboardPanelHeight = panel.sizeThatFits(CGSize(width: panelWidth, height: .greatestFiniteMagnitude)).height
            if panelPhase == .shown {
                active = RemoteSessionLayout(input)
                place(panel, active.dock)
            } else {
                // Parked where the dock rests, so it rises from there with the keyboard.
                input.keyboardOverlap = 0
                place(panel, RemoteSessionLayout(input).dock)
            }
        }
        place(header, active.header)
        place(dock, resting.dock)
        place(viewport, active.viewport)
        place(statusOverlay, active.viewport)
        place(trackpadOverlay, active.viewport)
        place(inputLayer, active.viewport)
        layoutAudioIndicator(in: active.viewport)
        viewport.inputExclusion = active.viewportOcclusion.isNull
            ? .null
            : active.viewportOcclusion.offsetBy(dx: -active.viewport.minX, dy: -active.viewport.minY)
        trackpadOverlay.inputExclusion = viewport.inputExclusion
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // Header and dock sizes follow Dynamic Type; the screen owns their frames.
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    /// Frame assignment that stays correct while a view carries a transition transform.
    private func place(_ target: UIView, _ frame: CGRect) {
        let aligned = RCLayout.pixelAligned(frame)
        if target.bounds.size != aligned.size { target.bounds = CGRect(origin: .zero, size: aligned.size) }
        let center = CGPoint(x: aligned.midX, y: aligned.midY)
        if target.center != center { target.center = center }
    }

    // MARK: System gestures

    override var allowsInteractivePop: Bool { presentation?.isControlMode != true }

    override var prefersHomeIndicatorAutoHidden: Bool { presentation?.isControlMode == true }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        presentation?.isControlMode == true ? .all : []
    }

    private func updateSystemGestureDeferral() {
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        navigationController?.setNeedsUpdateOfHomeIndicatorAutoHidden()
        navigationController?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
#if DEBUG
        if let orientation = demo?.orientation { return orientation }
#endif
        return super.supportedInterfaceOrientations
    }

    override func accessibilityPerformEscape() -> Bool {
        if inputController?.trackpadEnabled == true {
            inputController?.setTrackpad(false)
            return true
        }
        if keyboardVisible {
            setKeyboardVisible(false)
            return true
        }
        guard allowsInteractivePop else { return false }
        environment.router.pop()
        return true
    }

    // MARK: Missing relay device

    private func buildMissingState() {
        // The same overlay back control as the scanner's camera states.
        let topBar = RCTopBar()
        topBar.isOverlayStyle = true
        topBar.showsBackButton = true
        topBar.backButton.accessibilityLabel = "Back to devices"
        topBar.onBack = { [weak self] in self?.environment.router.pop() }
        let action = RCButton(title: "Back to devices", variant: .primary, size: .medium)
        action.onTap = { [weak self] in self?.environment.router.pop() }
        let empty = RCEmptyStateView(
            icon: .unplug,
            title: "Device no longer available",
            message: "It was removed from this controller's device list. Refresh and try again.",
            actions: [action]
        )
        view.addSubview(empty)
        view.addSubview(topBar)
        missingState = (topBar, empty)
    }

    private func layoutMissingState() {
        guard let (topBar, empty) = missingState else { return }
        let bounds = view.bounds
        let safe = bounds.inset(by: view.safeAreaInsets)
        let barHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        // Centered below the bar, like the scanner's camera states.
        empty.frame = CGRect(x: safe.minX + RCSpace.xl, y: barHeight, width: max(0, safe.width - 2 * RCSpace.xl), height: max(0, safe.maxY - barHeight - RCSpace.lg))
    }
}

// MARK: - Audio indicator

extension RemoteSessionViewController: RemoteAudioStageHosting {
    func attachAudioIndicator(_ controller: RemoteAudioController) {
        guard !tornDown, let header else { return }
        if audioIndicator == nil {
            let indicator = RemoteAudioStageIndicator()
            indicator.onOpen = { [weak self] in self?.toolCoordinator?.open(.audio) }
            view.insertSubview(indicator, belowSubview: keyboardPanel ?? header)
            audioIndicator = indicator
            updateAccessibilityOrder()
            view.setNeedsLayout()
        }
        audioIndicator?.bind(controller)
    }

    /// Top trailing corner of the video, clear of the header and dock.
    private func layoutAudioIndicator(in viewport: CGRect) {
        guard let indicator = audioIndicator else { return }
        let size = indicator.sizeThatFits(.zero)
        let inset: CGFloat = 10
        place(indicator, CGRect(x: viewport.maxX - inset - size.width, y: viewport.minY + inset,
                                width: size.width, height: size.height))
    }
}
