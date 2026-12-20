import Foundation
import RctlProtocol
import RctlRealtime

/// One device capability the remote session can offer. Each is gated by the
/// access path, the controller's relay scopes, the device's advertised
/// features and the live channel set. Gating here is a UI decision only: the
/// relay and `rctld` enforce authorization again, and every request path
/// below fails closed on its own.
enum RemoteCapability: String, CaseIterable, Sendable {
    case listen
    case roomMicrophone
    case talk
    case talkRoute
    case deviceSpeaker
    case microphoneRecording
    /// Saving the finished microphone recording to this phone.
    case microphoneRecordingExport
    case cameraLive
    case cameraSwitch
    case cameraStill
    case cameraRecording
    /// Saving the finished camera recording to this phone.
    case cameraRecordingExport
    case files
    case filesWrite
    case photos
    case photosDelete
    case terminal
    /// Device information and diagnostics (read-only).
    case deviceInfo
    /// Apps, URLs, typed text, alerts and effects.
    case console
    case clipboard
    case automation
    case orientation
    case brightness
    case respring
    case system
    case systemDestructive
    /// Full-resolution PNG from the device capture surface (LAN, or
    /// `screen.snapshot` over the relay's transfer channel).
    case screenshotFull
    /// The latest decoded video frame, on any path that shows video.
    case screenshotFrame
    case quality
    case pointer
    case macros
    case hardwareButtons
    case keyboard
}

/// Why a capability is unavailable, in the order a person can act on it.
enum RemoteFeatureBlock: Equatable, Sendable {
    /// The session is not connected yet, or the needed channel is not open.
    case notConnected
    /// The relay offers native controllers no route for this feature; it
    /// works over a direct local connection.
    case localNetworkOnly
    /// The relay does not carry this yet; it works over a direct local
    /// connection.
    case relayLater
    /// The relay server needs an update to advertise the required feature.
    case relayUpdateRequired(String)
    /// The device runs an older rctl build without the required relay channel
    /// or controller identity feature.
    case deviceUpdateRequired(String)
    /// Relay operations travel on the screen connection; the session shows
    /// the camera instead.
    case screenViewOnly
    /// The controller's relay grant does not include this scope.
    case missingScope(String)
    /// The device does not advertise the feature.
    case deviceUnsupported(String)

    var message: String {
        switch self {
        case .notConnected: "Available once the session is connected."
        case .localNetworkOnly: "Available on a local network connection. The relay does not carry this for app controllers."
        case .relayLater: "Not available over the relay yet. It works on a local network connection."
        case .relayUpdateRequired: "Update the relay server to use this over the relay. It works on a local network connection."
        case .deviceUpdateRequired: "Update rctl on the device to use this over the relay. It works on a local network connection."
        case .screenViewOnly: "Over the relay this works while the session shows the screen."
        case let .missingScope(scope): "This controller is not allowed to use \(RemoteFeatureBlock.scopeName(scope))."
        case .deviceUnsupported: "The device software does not support this."
        }
    }

    var shortLabel: String {
        switch self {
        case .notConnected: "Not connected"
        case .localNetworkOnly: "Local network only"
        case .relayLater: "Not on the relay yet"
        case .relayUpdateRequired: "Update relay"
        case .deviceUpdateRequired: "Update device"
        case .screenViewOnly: "Screen view only"
        case .missingScope: "Not permitted"
        case .deviceUnsupported: "Not supported"
        }
    }

    static func scopeName(_ scope: String) -> String {
        switch scope {
        case "screen.view": "the screen"
        case "device.control": "device control"
        case "audio.listen": "audio listening"
        case "microphone.talk": "Talk"
        case "camera": "the camera"
        case "files.read": "files"
        case "files.write": "file changes"
        case "terminal": "the terminal"
        case "system.destructive": "system actions"
        default: scope
        }
    }
}

enum RemoteFeatureAvailability: Equatable, Sendable {
    case available
    case unavailable(RemoteFeatureBlock)

    var isAvailable: Bool { self == .available }
    var block: RemoteFeatureBlock? {
        if case let .unavailable(block) = self { return block }
        return nil
    }
}

/// Everything availability depends on, captured as a value so screens can
/// diff it and tests can enumerate it.
struct RemoteFeatureContext: Equatable, Sendable {
    /// True for a direct LAN session (full trust, device HTTP API reachable).
    var isLocal: Bool
    /// Relay grant. Nil on LAN, where the trusted-LAN contract grants all.
    var scopes: Set<String>?
    /// Device-advertised features. Nil while unknown.
    var deviceFeatures: Set<String>?
    /// Live DataChannel states of the current peer.
    var channels: [String: RctlRealtimeChannelState]
    /// The screen peer is connected.
    var connected: Bool
    /// The session shows the camera. Current devices also open the
    /// operations channel on the camera peer (the open channel is the signal);
    /// older ones open it only on the screen peer.
    var showsCamera = false
    /// Features the relay advertised at `/v1/capabilities`. Nil on LAN and
    /// while unknown.
    var relayFeatures: Set<String>? = nil

    /// Controller identity v1 (protocol/signaling-v1.md): the relay names
    /// this controller to the device, which then lets the screen and camera
    /// peers share camera control and recordings.
    static let controllerIdentityFeature = "controller.identity_v1"

    /// The relay and the device both advertise controller identity, so a
    /// recording made on either peer belongs to this controller and survives
    /// a peer that closes while the other is open. Unknown counts as no.
    var sharesControllerResources: Bool {
        !isLocal && relayFeatures?.contains(Self.controllerIdentityFeature) == true &&
            deviceFeatures?.contains(Self.controllerIdentityFeature) == true
    }

    static let disconnectedLocal = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: nil, channels: [:], connected: false)

    func open(_ label: String) -> Bool { channels[label] == .open }

    func availability(of capability: RemoteCapability) -> RemoteFeatureAvailability {
        let rule = Self.rule(for: capability)
        if !isLocal {
            if rule.relayLater { return .unavailable(.relayLater) }
            if !rule.relayOperations.isEmpty {
                if let block = relayOperationsGrantBlock(rule.relayOperations, kind: rule.relayKind) { return .unavailable(block) }
                if rule.relayNeedsControllerIdentity, let block = controllerIdentityBlock { return .unavailable(block) }
                if let block = relayOperationsChannelBlock(rule.relayOperations) { return .unavailable(block) }
                if let channel = rule.relayChannel, !open(channel) { return .unavailable(.notConnected) }
            } else {
                guard rule.relay else { return .unavailable(.localNetworkOnly) }
                if let scope = rule.scope, scopes?.contains(scope) != true {
                    return .unavailable(.missingScope(scope))
                }
                if let extraScope = rule.extraScope, scopes?.contains(extraScope) != true {
                    return .unavailable(.missingScope(extraScope))
                }
                if rule.relayNeedsControllerIdentity, let block = controllerIdentityBlock { return .unavailable(block) }
                if let channel = rule.relayChannel {
                    if !open(channel) {
                        return .unavailable(showsCamera ? .screenViewOnly : .notConnected)
                    }
                    if !connected {
                        return .unavailable(.notConnected)
                    }
                }
            }
        }
        if let feature = rule.deviceFeature {
            // On LAN an unknown feature waits for the device's answer. On the
            // relay the device list is the only answer, so unknown fails closed.
            if let deviceFeatures {
                if !deviceFeatures.contains(feature) { return .unavailable(.deviceUnsupported(feature)) }
            } else if !isLocal {
                return .unavailable(.deviceUnsupported(feature))
            }
        }
        if let channel = rule.channel, !open(channel) {
            return .unavailable(.notConnected)
        }
        if let extraChannel = rule.extraChannel, !open(extraChannel) {
            return .unavailable(.notConnected)
        }
        if rule.requiresPeer, !connected {
            return .unavailable(.notConnected)
        }
        return .available
    }

    /// Why a capability that needs controller identity is not offered: an
    /// older relay does not name the controller yet, an older device cannot
    /// use the name. Nil when both support it.
    private var controllerIdentityBlock: RemoteFeatureBlock? {
        guard relayFeatures?.contains(Self.controllerIdentityFeature) == true else {
            return .relayUpdateRequired(Self.controllerIdentityFeature)
        }
        guard deviceFeatures?.contains(Self.controllerIdentityFeature) == true else {
            return .deviceUpdateRequired(Self.controllerIdentityFeature)
        }
        return nil
    }

    /// Operations the device refuses on the camera peer, which carries only
    /// the operations channel: listening starts and Talk routing need its
    /// packet channels, transfer and terminal operations their channels.
    /// Recordings work there only when the relay names this controller
    /// (`sharedPrincipal`): the recording then belongs to the controller and
    /// is exported on the screen peer.
    static func isScreenPeerOnly(_ operation: String, sharedPrincipal: Bool = false) -> Bool {
        if operation == "talk.route.set" || operation == "audio.playback.start" || operation == "audio.microphone.start" {
            return true
        }
        if let contract = ControllerOperationsContract.operation(named: operation),
           contract.feature != ControllerOperationsContract.operationsFeature {
            return true
        }
        if operation.hasPrefix("audio.record.") || operation.hasPrefix("camera.record.") { return !sharedPrincipal }
        return false
    }

    // A relay capability carried by controller operations exists only when
    // the device advertises every operation's feature in the relay device
    // list, the controller holds every operation's scope (both from the
    // generated table; `kind` picks the scope of `capture.download`), and
    // this peer has the operations channel open, plus the transfer channel
    // for operations of the transfer feature. There is no fallback to any
    // other route.

    /// The device serves every operation and the grant holds every scope.
    private func relayOperationsGrantBlock(_ names: [String], kind: String?) -> RemoteFeatureBlock? {
        let operations = names.compactMap(ControllerOperationsContract.operation(named:))
        guard operations.count == names.count else { return .localNetworkOnly }
        // Every operation travels on `controller-operations`, whatever
        // feature carries its effect (a transfer's bytes, the terminal's).
        guard deviceFeatures?.contains(ControllerOperationsContract.operationsFeature) ?? false else {
            return .deviceUpdateRequired(ControllerOperationsContract.operationsFeature)
        }
        for operation in operations where !(deviceFeatures?.contains(operation.feature) ?? false) {
            return .deviceUpdateRequired(operation.feature)
        }
        for operation in operations {
            guard let scope = ControllerOperationsContract.scope(of: operation, kind: kind) else { return .localNetworkOnly }
            if !(scopes?.contains(scope) ?? false) { return .missingScope(scope) }
        }
        return nil
    }

    /// This peer has the operations channel open and may carry them, plus
    /// the transfer channel for operations of the transfer feature.
    private func relayOperationsChannelBlock(_ names: [String]) -> RemoteFeatureBlock? {
        let channelOpen = open(ControllerOperationsContract.operationsChannel)
        let needsTransfer = names.contains {
            ControllerOperationsContract.operation(named: $0)?.feature == ControllerOperationsContract.transferFeature
        }
        if showsCamera {
            // Current devices also open the channel on the camera peer (no
            // feature is advertised: the open channel is the signal); older
            // ones do not. That peer has no audio, room-mic or transfer
            // channel, so Talk routing, listening starts and every transfer
            // stay on the screen peer, and recordings too unless the relay
            // names this controller to the device.
            let shared = sharesControllerResources
            if !channelOpen || names.contains(where: { Self.isScreenPeerOnly($0, sharedPrincipal: shared) }) {
                return .screenViewOnly
            }
        }
        guard channelOpen else { return .notConnected }
        if needsTransfer, !open(ControllerOperationsContract.transferChannel) { return .notConnected }
        return nil
    }

    struct Rule {
        /// The capability exists for relay-native sessions at all, over its
        /// own DataChannels (`channels`, `scopes`).
        var relay = false
        var scope: String?
        var extraScope: String?
        var deviceFeature: String?
        var channel: String?
        var extraChannel: String?
        /// Controller operations that carry the capability over the relay,
        /// by their names in `protocol/controller-operations.json`. Their
        /// scopes and device features come from the generated table.
        var relayOperations: [String] = []
        /// The `kind` argument of a kind-scoped operation (`capture.download`).
        var relayKind: String?
        /// A DataChannel besides `controller-operations` that must be open on
        /// the relay (the terminal's byte stream). Ignored on LAN.
        var relayChannel: String?
        /// Not offered over the relay yet.
        var relayLater = false
        /// Over the relay, offered only when the relay and the device both
        /// support controller identity.
        var relayNeedsControllerIdentity = false
        /// Needs the screen peer connected (not only the device HTTP API).
        var requiresPeer = false

        /// Relay scopes required (ignored on LAN).
        var scopes: [String] {
            if let scope {
                if let extraScope { return [scope, extraScope] }
                return [scope]
            }
            return extraScope.map { [$0] } ?? []
        }

        /// DataChannels that must all be open on the current peer.
        var channels: [String] {
            if let channel {
                if let extraChannel { return [channel, extraChannel] }
                return [channel]
            }
            return extraChannel.map { [$0] } ?? []
        }

        init(relay: Bool = false, scope: String? = nil, extraScope: String? = nil,
             deviceFeature: String? = nil, channel: String? = nil, extraChannel: String? = nil,
             requiresPeer: Bool = false, relayOperations: [String] = [], relayKind: String? = nil,
             relayChannel: String? = nil, relayLater: Bool = false, relayNeedsControllerIdentity: Bool = false) {
            self.relayOperations = relayOperations
            self.relayKind = relayKind
            self.relayChannel = relayChannel
            self.relayLater = relayLater
            self.relayNeedsControllerIdentity = relayNeedsControllerIdentity
            self.relay = relay
            self.scope = scope
            self.extraScope = extraScope
            self.deviceFeature = deviceFeature
            self.channel = channel
            self.extraChannel = extraChannel
            self.requiresPeer = requiresPeer
        }

        init(relay: Bool = false, scopes: [String], deviceFeature: String? = nil,
             channel: String? = nil, extraChannel: String? = nil, requiresPeer: Bool = false) {
            self.relay = relay
            self.scope = scopes.first
            self.extraScope = scopes.count > 1 ? scopes[1] : nil
            self.deviceFeature = deviceFeature
            self.channel = channel
            self.extraChannel = extraChannel
            self.requiresPeer = requiresPeer
        }
    }

    static func rule(for capability: RemoteCapability) -> Rule {
        switch capability {
        case .listen:
            Rule(deviceFeature: "audio.playback", channel: "audio",
                 relayOperations: ["audio.playback.start", "audio.playback.stop", "audio.playback.status"])
        case .roomMicrophone:
            Rule(deviceFeature: "audio.room_mic", channel: "room-mic",
                 relayOperations: ["audio.microphone.start", "audio.microphone.stop", "audio.microphone.status"])
        case .talk: Rule(relay: true, scope: "microphone.talk", channel: "mic-in")
        case .talkRoute: Rule(deviceFeature: "audio.virtual_mic", relayOperations: ["talk.route.get", "talk.route.set"])
        case .deviceSpeaker: Rule(deviceFeature: "audio.playback", relayOperations: ["audio.output.get", "audio.output.set"])
        case .microphoneRecording:
            Rule(deviceFeature: "audio.room_mic",
                 relayOperations: ["audio.record.start", "audio.record.stop", "audio.record.discard", "audio.record.status"])
        // `capture.download` streams the session's recording on the transfer channel.
        case .microphoneRecordingExport:
            Rule(deviceFeature: "audio.room_mic", relayOperations: ["capture.download"], relayKind: "microphone")
        // Opening the camera track is itself the capture lease, so relay
        // controllers can watch the last selected camera without HTTP.
        case .cameraLive: Rule(relay: true, scope: "camera", deviceFeature: "camera.live")
        case .cameraSwitch:
            Rule(deviceFeature: "camera.live", relayOperations: ["camera.live.status", "camera.live.position"])
        // The camera is live over the relay only while this app shows it on
        // the camera peer, so recording there needs the recording to belong
        // to the controller rather than that peer (controller identity), or
        // it could never be exported.
        case .cameraRecording:
            Rule(deviceFeature: "camera.live",
                 relayOperations: ["camera.record.start", "camera.record.stop", "camera.record.discard", "camera.record.status"],
                 relayNeedsControllerIdentity: true)
        // `capture.download` on the screen peer's controller-transfer
        // channel. It needs controller identity too: a recording made on the
        // camera peer is the controller's, and the screen peer is the only
        // one that can export it.
        case .cameraRecordingExport:
            Rule(deviceFeature: "camera.live", relayOperations: ["capture.download"], relayKind: "camera",
                 relayNeedsControllerIdentity: true)
        // A private still through the foreground app, on the screen peer.
        case .cameraStill: Rule(deviceFeature: "camera.live", relayOperations: ["camera.snapshot"])
        // Reads see the whole filesystem except protected paths; writes stay
        // inside /var/mobile unless the controller also holds `terminal`.
        case .files: Rule(deviceFeature: "files.streaming", relayOperations: ["files.list", "files.stat", "files.open"])
        case .filesWrite:
            Rule(deviceFeature: "files.streaming",
                 relayOperations: ["files.upload.begin", "files.upload.commit", "files.upload.cancel", "files.delete"])
        case .photos: Rule(deviceFeature: "media.library", relayOperations: ["media.browse", "media.preview", "media.original"])
        case .photosDelete: Rule(deviceFeature: "media.library", relayOperations: ["media.delete"])
        // The shell opens with a confirmed `terminal.open` (the app asks for
        // Face ID or the passcode first); its bytes need the terminal channel,
        // which the device opens on the screen peer only.
        case .terminal:
            Rule(deviceFeature: "terminal.pty",
                 relayOperations: ["terminal.open", "terminal.resize", "terminal.close", "terminal.status"],
                 relayChannel: ControllerOperationsContract.terminalChannel)
        case .deviceInfo: Rule(relayOperations: ["device.info", "device.diagnostics"])
        case .console:
            Rule(relayOperations: ["apps.list", "apps.launch", "apps.open_url", "input.text",
                                   "device.alert", "device.toast", "device.fx"])
        case .clipboard: Rule(relayOperations: ["clipboard.read", "clipboard.write"])
        case .orientation: Rule(relayOperations: ["device.orientation.get", "device.orientation.set"])
        case .brightness: Rule(relayOperations: ["device.brightness"])
        case .system: Rule(relayOperations: ["system.inventory", "system.pkg_meta", "system.pkg_files", "system.owner"])
        case .quality: Rule(relayOperations: ["screen.quality.get", "screen.quality.set"])
        // On LAN, scripts run via `/v1/script`. Over the relay, scripts run
        // client-side over `control` (plus `apps.launch` on `controller-operations`
        // when launching apps) so revocation or disconnect stops them immediately.
        case .automation: Rule(relay: true, scope: "device.control", relayChannel: "control")
        case .screenshotFull: Rule(relayOperations: ["screen.snapshot"])
        // Confirmed operations: a single-use device token per action.
        case .respring: Rule(deviceFeature: "destructive.confirmation", relayOperations: ["system.respring"])
        case .systemDestructive:
            Rule(deviceFeature: "destructive.confirmation", relayOperations: ["system.tweak_toggle", "system.package_remove"])
        case .screenshotFrame: Rule(relay: true, scope: "screen.view", requiresPeer: true)
        case .pointer: Rule(relay: true, scope: "device.control", channel: "pointer", extraChannel: "pointer-motion")
        case .macros, .hardwareButtons, .keyboard: Rule(relay: true, scope: "device.control", channel: "control")
        }
    }
}

/// Entries in Session Controls → Tools. Each tool opens one surface and is
/// available when any of its capabilities is.
enum RemoteTool: String, CaseIterable, Sendable {
    case audio
    case camera
    case files
    case photos
    case terminal
    case console
    case system
    case clipboard
    case screenshot
    case quality
    case pointer
    case macros

    var title: String {
        switch self {
        case .audio: "Audio"
        case .camera: "Camera"
        case .files: "Files"
        case .photos: "Photos"
        case .terminal: "Terminal"
        case .console: "Console"
        case .system: "System"
        case .clipboard: "Clipboard"
        case .screenshot: "Screenshot"
        case .quality: "Quality"
        case .pointer: "Trackpad"
        case .macros: "Macros"
        }
    }

    var icon: RCIconGlyph {
        switch self {
        case .audio: .volume2
        case .camera: .camera
        case .files: .folder
        case .photos: .image
        case .terminal: .terminal
        case .console: .squareTerminal
        case .system: .package
        case .clipboard: .clipboard
        case .screenshot: .scan
        case .quality: .gauge
        case .pointer: .mousePointer
        case .macros: .repeat
        }
    }

    private static let audioCapabilities: [RemoteCapability] = [.listen, .roomMicrophone, .talk, .talkRoute, .deviceSpeaker, .microphoneRecording]
    private static let cameraCapabilities: [RemoteCapability] = [.cameraLive, .cameraSwitch, .cameraStill, .cameraRecording]
    private static let filesCapabilities: [RemoteCapability] = [.files, .filesWrite]
    private static let photosCapabilities: [RemoteCapability] = [.photos, .photosDelete]
    private static let terminalCapabilities: [RemoteCapability] = [.terminal]
    private static let consoleCapabilities: [RemoteCapability] = [.deviceInfo, .console, .automation, .orientation, .brightness, .respring]
    private static let systemCapabilities: [RemoteCapability] = [.system, .systemDestructive]
    private static let clipboardCapabilities: [RemoteCapability] = [.clipboard]
    private static let screenshotCapabilities: [RemoteCapability] = [.screenshotFull, .screenshotFrame]
    private static let qualityCapabilities: [RemoteCapability] = [.quality]
    private static let pointerCapabilities: [RemoteCapability] = [.pointer]
    private static let macrosCapabilities: [RemoteCapability] = [.macros]

    var capabilities: [RemoteCapability] {
        switch self {
        case .audio: Self.audioCapabilities
        case .camera: Self.cameraCapabilities
        case .files: Self.filesCapabilities
        case .photos: Self.photosCapabilities
        case .terminal: Self.terminalCapabilities
        case .console: Self.consoleCapabilities
        case .system: Self.systemCapabilities
        case .clipboard: Self.clipboardCapabilities
        case .screenshot: Self.screenshotCapabilities
        case .quality: Self.qualityCapabilities
        case .pointer: Self.pointerCapabilities
        case .macros: Self.macrosCapabilities
        }
    }
}

extension RemoteFeatureContext {
    /// Available when any capability is. Otherwise the most actionable
    /// block: a capability that exists on this path (missing scope, not
    /// connected, unsupported) explains more than "Local network only" from a
    /// sibling that never works here.
    func availability(of tool: RemoteTool) -> RemoteFeatureAvailability {
        var firstState: RemoteFeatureAvailability?
        var updateState: RemoteFeatureAvailability?
        var actionableState: RemoteFeatureAvailability?
        for capability in tool.capabilities {
            let state = availability(of: capability)
            if state == .available { return .available }
            if firstState == nil { firstState = state }
            switch state.block {
            case .localNetworkOnly, .relayLater, nil:
                break
            case .deviceUpdateRequired, .relayUpdateRequired:
                if updateState == nil { updateState = state }
            default:
                if actionableState == nil { actionableState = state }
            }
        }
        return actionableState ?? updateState ?? firstState ?? .unavailable(.notConnected)
    }
}
