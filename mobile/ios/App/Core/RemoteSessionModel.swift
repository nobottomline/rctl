import Combine
import Foundation
import RctlClient
import RctlProtocol
import RctlRealtime

enum RemoteConnectionTarget {
    case relay(String)
    case local(LocalDeviceAddress)
}

enum RemoteAccessPath: Equatable {
    case lan(LocalDeviceAddress)
    case relay(origin: String?)

    var label: String { if case .lan = self { "LAN" } else { "Relay" } }
    var endpoint: String {
        switch self {
        case .lan(let address): address.displayAddress
        case .relay(let origin): origin ?? "Unavailable"
        }
    }
}

enum RemoteInteractionMode: String, CaseIterable, Identifiable {
    case view
    case control

    var id: Self { self }
}

enum RemoteHardwareAction {
    case home
    case lock
    case volumeUp
    case volumeDown
    case controlCenter
    case notificationCenter

    fileprivate var command: (page: Int, usage: Int, releases: Bool) {
        switch self {
        case .home: (0x0c, 0x40, true)
        case .lock: (0x0c, 0x30, true)
        case .volumeUp: (0x0c, 0xe9, true)
        case .volumeDown: (0x0c, 0xea, true)
        case .controlCenter: (0xf0, 1, false)
        case .notificationCenter: (0xf0, 2, false)
        }
    }
}

enum RemoteKeyboardKey: String, CaseIterable, Identifiable {
    case escape
    case tab
    case enter
    case backspace
    case deleteForward
    case left
    case up
    case down
    case right

    var id: Self { self }

    fileprivate var usage: Int {
        switch self {
        case .escape: 0x29
        case .tab: 0x2b
        case .enter: 0x28
        case .backspace: 0x2a
        case .deleteForward: 0x4c
        case .left: 0x50
        case .up: 0x52
        case .down: 0x51
        case .right: 0x4f
        }
    }
}

enum RemoteTextInputResult: Equatable {
    case sent(characterCount: Int)
    case rejected(message: String)
    /// Accepted and still on its way (non-ASCII text pasted through the
    /// device pasteboard); the final result arrives separately.
    case pending
}

@MainActor
final class RemoteSessionModel: ObservableObject {
    private static let textKeyInterval = 0.040

    @Published private(set) var state: RctlRealtimeConnectionState = .idle
    @Published private(set) var videoAvailable = false
    @Published private(set) var videoHealth: RctlVideoHealth = .waiting
    private(set) var diagnostics = RctlRealtimeDiagnostics()
    /// Emits when `diagnostics` changes without triggering `objectWillChange`,
    /// so 1 Hz telemetry ticks do not re-render main session chrome when Tools is closed.
    let diagnosticsDidChange = PassthroughSubject<Void, Never>()
    @Published private(set) var reconnecting = false
    @Published private(set) var reconnectAttempt = 0
    @Published private(set) var channelStates: [String: RctlRealtimeChannelState] = [:]
    @Published private(set) var errorMessage: String?
    @Published var media: ControllerMediaRole = .screen
    @Published private(set) var deviceOrientation: Int = 1
    @Published private(set) var interactionMode: RemoteInteractionMode = .view
    /// Features the device advertised (LAN capabilities or the relay device
    /// list). Nil until known; tools treat unknown features as unconfirmed.
    @Published private(set) var deviceFeatures: Set<String>?
    /// The device's protocol level (LAN capabilities or the relay device
    /// list). Nil until known. A different major never connects.
    @Published private(set) var deviceProtocol: WireProtocolVersion?
    /// Every touch and key actually sent in Control, for macro recording.
    var onInputSent: ((RemoteMacroInput) -> Void)?
    /// Fires whenever Control ends (mode change, connection change, stall,
    /// suspension, rejected input). Input tools stop and release with it.
    let controlEnded = PassthroughSubject<Void, Never>()

    let session: RctlRealtimeSession
    /// Device access for the remote tools; ends with `endSession()`.
    let services: RemoteDeviceServices
    private var featureObservation: AnyCancellable?
    let accessPath: RemoteAccessPath
    private let appModel: ControllerAppModel
    private let target: RemoteConnectionTarget
    private let relayProfile: ControllerProfile?
    private let localClient: LocalDeviceClient
    private var suspended = false
    private var connectionAttempt: UInt64 = 0
    nonisolated(unsafe) private var preparationTask: Task<URLRequest, Error>?
    private var keyboardAvailableAt: TimeInterval = 0
    nonisolated(unsafe) private var reconnectTask: Task<Void, Never>?
    private var wantsConnection = false
    private var retryableFailure = true
    private var authorizationObserver: AnyCancellable?
    private var activeTouches: Set<Int> = []
    private static let maximumKeyboardBacklog: TimeInterval = 10.5

    var canControl: Bool {
        state == .connected && videoAvailable && videoHealth == .flowing &&
            media == .screen && channelStates["control"] == .open
    }

    convenience init(appModel: ControllerAppModel, deviceID: String, deviceName: String = "") {
        self.init(appModel: appModel, target: .relay(deviceID), deviceName: deviceName)
    }

    init(appModel: ControllerAppModel, target: RemoteConnectionTarget, localClient: LocalDeviceClient = LocalDeviceClient(),
         deviceName: String = "") {
        self.appModel = appModel
        self.target = target
        self.relayProfile = appModel.profile
        self.sessionScopes = appModel.profile?.controller.scopes
        self.sessionAuthorizationRevision = appModel.profile?.controller.authorizationRevision
        switch target {
        case .local(let address): accessPath = .lan(address)
        case .relay: accessPath = .relay(origin: appModel.profile?.origin)
        }
        self.localClient = localClient
        let router = EventRouter()
        session = RctlRealtimeSession { [router] event in
            router.send(event)
        }
        let http: LocalDeviceHTTP?
        let relayFeatures: Set<String>?
        var relayProtocol: WireProtocolVersion?
        switch target {
        case let .local(address):
            http = LocalDeviceHTTP(address: address)
            relayFeatures = nil
        case let .relay(deviceID):
            http = nil
            let device = appModel.devices.first { $0.id == deviceID }
            relayFeatures = device.map { Set($0.features) }
            relayProtocol = RemoteCompatibilityNotice.version(major: device?.protocolMajor, minor: device?.protocolMinor)
        }
        deviceFeatures = relayFeatures
        deviceProtocol = relayProtocol
        let scopes: Set<String>? = http == nil ? Set((appModel.profile?.controller.scopes ?? []).map(\.rawValue)) : nil
        services = RemoteDeviceServices(
            http: http, operations: http == nil ? session.controllerOperations : nil,
            transfers: http == nil ? session.controllerTransfers : nil, realtime: session, deviceName: deviceName,
            featureContext: RemoteFeatureContext(isLocal: http != nil, scopes: scopes, deviceFeatures: relayFeatures,
                                                 channels: [:], connected: false)
        )
        router.owner = self
        featureObservation = Publishers.CombineLatest4($state, $channelStates, $deviceFeatures, $media)
            .sink { [weak self] state, channels, features, media in
                MainActor.assumeIsolated {
                    self?.publishFeatureContext(state: state, channels: channels, features: features, media: media)
                }
            }
        if case let .relay(deviceID) = target {
            authorizationObserver = appModel.$profile.dropFirst().sink { [weak self] updated in
                guard let self, let original = self.relayProfile else { return }
                let sameIdentity = updated?.hasSameIdentity(as: original) == true
                let scopes = updated?.controller.scopes
                // Existing channels retain their negotiated permissions. A new
                // grant must never silently turn an existing viewer into Control.
                let negotiated = [.connecting, .connected, .disconnected].contains(self.state) ||
                    (self.state == .signaling && self.preparationTask == nil)
                let revision = updated?.controller.authorizationRevision
                let mustDisconnect = !sameIdentity ||
                    (negotiated && (scopes != self.sessionScopes || revision != self.sessionAuthorizationRevision))
                // The grant is updated before disconnecting, so nothing the
                // disconnect publishes still carries a revoked scope. Another
                // identity's grant never applies to this session.
                self.sessionScopes = sameIdentity ? scopes : []
                self.sessionAuthorizationRevision = sameIdentity ? revision : nil
                if mustDisconnect {
                    self.disconnect()
                    self.errorMessage = "Controller access changed. Reconnect to use current permissions."
                }
                self.republishFeatureContext()
            }
            // The relay device list is the only source of a relay device's
            // features and protocol; follow it instead of the copy at init.
            devicesObserver = appModel.$devices.dropFirst().sink { [weak self] devices in
                self?.refreshRelayDevice(from: devices, id: deviceID)
            }
            // The app model drops a previous relay's capabilities before it
            // publishes another profile, so these always belong to this relay
            // or are unknown.
            relayCapabilitiesObserver = appModel.$relayCapabilities.sink { [weak self] capabilities in
                MainActor.assumeIsolated {
                    guard let self, self.relayCapabilityFeatures != capabilities?.features else { return }
                    self.relayCapabilityFeatures = capabilities?.features
                    self.republishFeatureContext()
                }
            }
        }
    }

    private var devicesObserver: AnyCancellable?
    /// What the relay itself advertises at `/v1/capabilities` (relay
    /// sessions only); some relay capabilities need the relay and the device
    /// to agree on a feature.
    private var relayCapabilityFeatures: Set<String>?
    private var relayCapabilitiesObserver: AnyCancellable?

    /// Updates the relay device's features and protocol when the device list
    /// knows it. A device missing from the list keeps its last known values.
    private func refreshRelayDevice(from devices: [ControllerDevice], id: String) {
        guard let device = devices.first(where: { $0.id == id }) else { return }
        let features = Set(device.features)
        let version = RemoteCompatibilityNotice.version(major: device.protocolMajor, minor: device.protocolMinor)
        if deviceFeatures != features { deviceFeatures = features }
        if deviceProtocol != version { deviceProtocol = version }
    }

    private func republishFeatureContext() {
        publishFeatureContext(state: state, channels: channelStates, features: deviceFeatures, media: media)
    }

    private var sessionScopes: [ControllerScope]?
    private var sessionAuthorizationRevision: Int64?

    deinit {
        preparationTask?.cancel()
        reconnectTask?.cancel()
    }

    private func publishFeatureContext(state: RctlRealtimeConnectionState,
                                       channels: [String: RctlRealtimeChannelState],
                                       features: Set<String>?, media: ControllerMediaRole) {
        var next = services.featureContext
        next.connected = state == .connected
        next.channels = channels
        next.deviceFeatures = features
        next.showsCamera = media == .camera
        next.relayFeatures = next.isLocal ? nil : relayCapabilityFeatures
        if !next.isLocal {
            // Scopes are the negotiated grant: a changed grant ends the session
            // (see authorizationObserver), so the context never widens live.
            next.scopes = Set((sessionScopes ?? []).map(\.rawValue))
        }
        services.updateFeatureContext(next)
    }

    /// Ends the session for good: disconnects and stops every tool's work.
    func endSession() {
        disconnect()
        services.invalidate()
        featureObservation = nil
    }

    func connect() async {
        await connect(handover: false)
    }

    /// `handover`: a media switch. The connected peer stays open, detached,
    /// until the new one connects (make before break), so the device never
    /// sees this controller without a session in between: a recording the
    /// controller owns survives the switch instead of being discarded with
    /// its last peer. The old peer ends when the new one connects or fails,
    /// on any stop, or after the session's bound.
    private func connect(handover: Bool) async {
        cancelReconnect()
        reconnectAttempt = 0
        wantsConnection = true
        await startConnection(handover: handover)
    }

    private func startConnection(handover: Bool = false) async {
        preparationTask?.cancel()
        suspended = false
        connectionAttempt &+= 1
        let currentAttempt = connectionAttempt
        endControl()
        if handover {
            // The session keeps only a connected peer, and keeps a peer it
            // already holds when a second switch comes before the first
            // connected; stopping here would release it.
            session.retainCurrentPeerForHandover(limit: Self.handoverLimit)
        } else {
            session.stop(notify: false)
        }
        state = .signaling
        videoAvailable = false
        videoHealth = .waiting
        setDiagnostics(RctlRealtimeDiagnostics())
        retryableFailure = true
        channelStates = [:]
        deviceOrientation = 1
        interactionMode = .view
        errorMessage = nil
        let selectedMedia = media
        if case let .relay(deviceID) = target {
            refreshRelayDevice(from: appModel.devices, id: deviceID)
            appModel.refreshRelayCapabilities(force: true)
        }
        let preparation = Task { [weak self, appModel, target, localClient, relayProfile] in
            switch target {
            case let .relay(deviceID):
                guard let relayProfile else { throw ControllerClientError.corruptCredential }
                return try await appModel.signalingRequest(deviceID: deviceID, media: selectedMedia, expectedProfile: relayProfile)
            case let .local(address):
                let capabilities = try await localClient.capabilities(at: address, camera: selectedMedia == .camera)
                let features = Set(capabilities.features)
                let version = capabilities.protocolVersion
                await MainActor.run { [weak self] in
                    if self?.deviceFeatures != features { self?.deviceFeatures = features }
                    if self?.deviceProtocol != version { self?.deviceProtocol = version }
                }
                return address.signalingRequest(camera: selectedMedia == .camera)
            }
        }
        preparationTask = preparation
        defer {
            if connectionAttempt == currentAttempt { preparationTask = nil }
        }
        do {
            let request = try await withTaskCancellationHandler {
                try await preparation.value
            } onCancel: { preparation.cancel() }
            let localAddress: LocalDeviceAddress?
            switch target {
            case .relay:
                localAddress = nil
            case let .local(address):
                localAddress = address
            }
            guard !suspended, connectionAttempt == currentAttempt else { return }
            try Task.checkCancellation()
            try session.start(with: request, localAddress: localAddress)
        } catch is CancellationError {
            guard !suspended, connectionAttempt == currentAttempt else { return }
            session.releaseRetainedPeer()
            handle(.connection(.closed))
        } catch {
            guard !suspended, connectionAttempt == currentAttempt else { return }
            // The switch failed before its peer started: nothing to hand over to.
            session.releaseRetainedPeer()
            state = .failed
            if case .local = target { errorMessage = LocalDevicesModel.message(for: error) }
            else { errorMessage = ControllerAppModel.message(for: error) }
            if let error = error as? URLError,
               [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                .dnsLookupFailed, .notConnectedToInternet].contains(error.code) {
                scheduleReconnect()
            }
        }
    }

    func disconnect() {
        wantsConnection = false
        cancelReconnect()
        endControl()
        preparationTask?.cancel()
        preparationTask = nil
        connectionAttempt &+= 1
        suspended = false
        deviceOrientation = 1
        interactionMode = .view
        cancelKeyboardInput()
        session.stop()
        handle(.connection(.closed))
    }

    func suspend() {
        guard !suspended else { return }
        cancelReconnect()
        endControl()
        preparationTask?.cancel()
        preparationTask = nil
        connectionAttempt &+= 1
        suspended = true
        videoAvailable = false
        deviceOrientation = 1
        interactionMode = .view
        cancelKeyboardInput()
        session.stop()
        handle(.connection(.closed))
    }

    func resume() async {
        guard suspended else { return }
        suspended = false
        await connect()
    }

    func dismissError() {
        errorMessage = nil
    }

    func selectMedia(_ value: ControllerMediaRole) async {
        guard media != value else { return }
        interactionMode = .view
        cancelKeyboardInput()
        media = value
        await connect(handover: true)
    }

    /// The longest two peers are held for one switch: the new peer's
    /// connection timeout plus signaling preparation.
    static let handoverLimit: TimeInterval = 25

    func setInteractionMode(_ value: RemoteInteractionMode) {
        let resolvedValue: RemoteInteractionMode = value == .control && canControl ? .control : .view
        if interactionMode == .control, resolvedValue != .control {
            endControl()
        }
        interactionMode = resolvedValue
    }

    func sendTouch(phase: Int, finger: Int, x: Double, y: Double) {
        // UI cancellation can arrive after the mode changed to View.
        if phase == 2 {
            guard activeTouches.remove(finger) != nil else { return }
            if session.enqueueControl(.touch(phase: phase, finger: finger, x: x, y: y)) {
                onInputSent?(.touch(phase: phase, finger: finger, x: x, y: y))
            } else { inputRejected() }
            return
        }
        guard interactionMode == .control, canControl else { return }
        guard phase == 0 || (phase == 1 && activeTouches.contains(finger)) else { return }
        if session.enqueueControl(.touch(phase: phase, finger: finger, x: x, y: y)) {
            activeTouches.insert(finger)
            onInputSent?(.touch(phase: phase, finger: finger, x: x, y: y))
        } else { inputRejected() }
    }

    /// One keyboard-page key from a physical keyboard or a macro: `down` 1
    /// presses, 0 releases, 2 taps. Presses need Control; a release is always
    /// allowed so a key held before Control ended can still come up.
    @discardableResult
    func sendKey(usage: Int, down: Int) -> Bool {
        guard (0...2).contains(down), (0...0xffff).contains(usage) else { return false }
        if down != 0 { guard interactionMode == .control, canControl else { return false } }
        let message: ControlMessage = down == 2
            ? .keyTap(page: HIDKeyboard.page, usage: usage)
            : .key(page: HIDKeyboard.page, usage: usage, down: down == 1)
        guard session.enqueueControl(message) else {
            inputRejected()
            return false
        }
        onInputSent?(.key(usage: usage, down: down))
        return true
    }

    /// Command-V on the device, after the text was placed on its pasteboard
    /// (non-ASCII text on a LAN session). Queued behind pending typing.
    func sendPasteShortcut() -> Bool {
        guard interactionMode == .control, canControl,
              let delay = reserveKeyboardWindow(duration: Self.textKeyInterval * 2) else { return false }
        let command = 0xe3
        let messages = [
            ScheduledControlMessage(.key(page: HIDKeyboard.page, usage: command, down: true), after: delay),
            ScheduledControlMessage(.keyTap(page: HIDKeyboard.page, usage: 0x19), after: delay + 0.012),
            ScheduledControlMessage(.key(page: HIDKeyboard.page, usage: command, down: false), after: delay + 0.036),
        ]
        guard session.enqueueKeyboardControls(messages) else {
            inputRejected()
            return false
        }
        return true
    }

    /// Text input can reach the device now (Control on a live screen).
    var acceptsInput: Bool { interactionMode == .control && canControl }

    func sendHardware(_ action: RemoteHardwareAction) {
        guard interactionMode == .control, canControl else { return }
        let command = action.command
        guard session.enqueueControl(.key(page: command.page, usage: command.usage, down: true)) else {
            inputRejected(); return
        }
        if command.releases {
            if !session.enqueueControl(
                .key(page: command.page, usage: command.usage, down: false),
                after: 0.07
            ) { inputRejected() }
        }
    }

    func sendKeyboard(_ key: RemoteKeyboardKey) {
        guard interactionMode == .control, canControl else { return }
        guard let delay = reserveKeyboardWindow(duration: Self.textKeyInterval),
              session.enqueueKeyboardControl(.keyTap(page: HIDKeyboard.page, usage: key.usage), after: delay) else {
            inputRejected(); return
        }
    }

    func sendText(_ text: String) -> RemoteTextInputResult {
        guard interactionMode == .control, canControl else {
            return .rejected(message: "Control mode is required for keyboard input.")
        }
        guard !text.isEmpty else {
            return .rejected(message: "Enter text before sending.")
        }

        let strokes: [HIDKeyStroke]
        do {
            strokes = try HIDKeyboard.strokes(for: text)
        } catch let error as HIDKeyboardMappingError {
            switch error {
            case let .tooLong(maximumCharacters):
                return .rejected(message: "Text is limited to \(maximumCharacters) characters per send.")
            case let .unsupportedCharacter(character):
                if accessPath.label == "LAN" {
                    return .rejected(message: "The character '\(character)' cannot be typed as a key press.")
                }
                if let block = services.availability(of: RemoteCapability.clipboard).block {
                    return .rejected(message: "The character '\(character)' cannot be typed as a key press. \(block.message)")
                }
                return .rejected(message: "The character '\(character)' cannot be typed as a key press.")
            }
        } catch {
            return .rejected(message: "The text could not be converted to keyboard input.")
        }

        guard let baseDelay = reserveKeyboardWindow(
            duration: Double(strokes.count) * Self.textKeyInterval
        ) else { return .rejected(message: "The keyboard queue is full. Wait for pending text to finish.") }
        var messages: [ScheduledControlMessage] = []
        for (index, stroke) in strokes.enumerated() {
            let start = baseDelay + Double(index) * Self.textKeyInterval
            if stroke.requiresShift {
                messages.append(ScheduledControlMessage(
                    .key(page: HIDKeyboard.page, usage: HIDKeyboard.leftShift, down: true),
                    after: start
                ))
            }
            messages.append(ScheduledControlMessage(.keyTap(page: HIDKeyboard.page, usage: stroke.usage),
                after: start + (stroke.requiresShift ? 0.006 : 0)))
            if stroke.requiresShift {
                messages.append(ScheduledControlMessage(
                    .key(page: HIDKeyboard.page, usage: HIDKeyboard.leftShift, down: false),
                    after: start + 0.024
                ))
            }
        }
        guard session.enqueueKeyboardControls(messages) else {
            inputRejected()
            return .rejected(message: "Text was not queued. The control connection is unavailable or congested.")
        }
        return .sent(characterCount: strokes.count)
    }

    private func reserveKeyboardWindow(duration: TimeInterval) -> TimeInterval? {
        let now = ProcessInfo.processInfo.systemUptime
        let start = max(now, keyboardAvailableAt)
        guard start + duration - now <= Self.maximumKeyboardBacklog else { return nil }
        keyboardAvailableAt = start + duration
        return start - now
    }

    private func cancelKeyboardInput() {
        keyboardAvailableAt = 0
        session.cancelQueuedKeyboardControl()
    }

    private func setDiagnostics(_ next: RctlRealtimeDiagnostics) {
        guard next != diagnostics else { return }
        diagnostics = next
        diagnosticsDidChange.send()
    }

    private func endControl() {
        if interactionMode != .view { interactionMode = .view }
        activeTouches.removeAll()
        keyboardAvailableAt = 0
        session.releaseAllControl()
        controlEnded.send()
    }

    private func inputRejected() {
        endControl()
        errorMessage = "Input stopped: the control connection is unavailable or congested."
        retryableFailure = false
        session.stop(notify: false)
        handle(.connection(.failed))
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnecting = false
    }

    private func scheduleReconnect() {
        guard wantsConnection, !suspended, reconnectTask == nil, reconnectAttempt < 3 else { return }
        reconnectAttempt += 1
        reconnecting = true
        let revision = connectionAttempt
        let delay = UInt64(1 << (reconnectAttempt - 1))
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(seconds: TimeInterval(delay)) } catch { return }
            guard let self, !Task.isCancelled, self.wantsConnection, !self.suspended,
                  self.connectionAttempt == revision else { return }
            self.reconnectTask = nil
            self.reconnecting = false
            await self.startConnection()
        }
    }

    func handle(_ event: RctlRealtimeEvent) {
        switch event {
        case let .connection(value):
            if state != value { state = value }
            if value != .connected {
                endControl()
            }
            if value == .failed || value == .closed || value == .idle {
                if !channelStates.isEmpty { channelStates = [:] }
                if videoAvailable { videoAvailable = false }
                if videoHealth != .waiting { videoHealth = .waiting }
                setDiagnostics(RctlRealtimeDiagnostics())
            }
            if (value == .failed || value == .closed), retryableFailure { scheduleReconnect() }
        case .firstVideoFrame:
            // A first-frame callback may already be stale when delivered.
            // Only the separately evaluated health event enables control.
            break
        case let .videoHealth(health):
            if videoHealth != health { videoHealth = health }
            let available = health == .flowing
            if videoAvailable != available { videoAvailable = available }
            if !available { endControl() }
        case let .diagnostics(value):
            setDiagnostics(value)
        case let .orientation(value):
            if deviceOrientation != value { deviceOrientation = value }
        case let .channel(label, value):
            if channelStates[label] != value { channelStates[label] = value }
            if label == "control", value != .open {
                endControl()
            }
        case let .failure(error):
            let message = error.localizedDescription
            if errorMessage != message { errorMessage = message }
            if error == .authorizationChanged {
                wantsConnection = false
                cancelReconnect()
                if case .relay = target {
                    Task { [weak self] in
                        guard let self, let original = self.relayProfile,
                              self.appModel.profile?.hasSameIdentity(as: original) == true else { return }
                        await self.appModel.refreshDevices()
                    }
                }
            }
            switch error {
            case .negotiationFailed, .signalingFailed, .signalingClosed, .videoStalled:
                retryableFailure = true
            default: retryableFailure = false
            }
        }
    }

    @MainActor
    private final class EventRouter {
        weak var owner: RemoteSessionModel?

        func send(_ event: RctlRealtimeEvent) {
            owner?.handle(event)
        }
    }
}
