import Foundation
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
    case cameraLive
    case cameraSwitch
    case cameraStill
    case cameraRecording
    case files
    case filesWrite
    case photos
    case photosDelete
    case terminal
    case console
    case clipboard
    case automation
    case orientation
    case brightness
    case respring
    case system
    case systemDestructive
    /// Full-resolution PNG from the device capture surface (LAN).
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
    /// The controller's relay grant does not include this scope.
    case missingScope(String)
    /// The device does not advertise the feature.
    case deviceUnsupported(String)

    var message: String {
        switch self {
        case .notConnected: "Available once the session is connected."
        case .localNetworkOnly: "Available on a local network connection. The relay does not carry this for app controllers."
        case let .missingScope(scope): "This controller is not allowed to use \(RemoteFeatureBlock.scopeName(scope))."
        case .deviceUnsupported: "The device software does not support this."
        }
    }

    var shortLabel: String {
        switch self {
        case .notConnected: "Not connected"
        case .localNetworkOnly: "Local network only"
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

    static let disconnectedLocal = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: nil, channels: [:], connected: false)

    func open(_ label: String) -> Bool { channels[label] == .open }

    func availability(of capability: RemoteCapability) -> RemoteFeatureAvailability {
        let rule = Self.rule(for: capability)
        if !isLocal {
            guard rule.relay else { return .unavailable(.localNetworkOnly) }
            for scope in rule.scopes where !(scopes?.contains(scope) ?? false) {
                return .unavailable(.missingScope(scope))
            }
        }
        if let feature = rule.deviceFeature {
            // Unknown features fail closed only once the device answered.
            if let deviceFeatures, !deviceFeatures.contains(feature) {
                return .unavailable(.deviceUnsupported(feature))
            }
        }
        for channel in rule.channels where !open(channel) {
            return .unavailable(.notConnected)
        }
        if rule.requiresPeer, !connected {
            return .unavailable(.notConnected)
        }
        return .available
    }

    struct Rule {
        /// The capability exists for relay-native sessions at all.
        var relay = false
        /// Relay scopes required (ignored on LAN).
        var scopes: [String] = []
        var deviceFeature: String?
        /// DataChannels that must all be open on the current peer.
        var channels: [String] = []

        init(relay: Bool = false, scopes: [String] = [], deviceFeature: String? = nil,
             channel: String? = nil, extraChannel: String? = nil, requiresPeer: Bool = false) {
            self.relay = relay
            self.scopes = scopes
            self.deviceFeature = deviceFeature
            self.channels = [channel, extraChannel].compactMap { $0 }
            self.requiresPeer = requiresPeer
        }
        /// Needs the screen peer connected (not only the device HTTP API).
        var requiresPeer = false
    }

    static func rule(for capability: RemoteCapability) -> Rule {
        switch capability {
        case .listen: Rule(deviceFeature: "audio.playback", channel: "audio")
        case .roomMicrophone: Rule(deviceFeature: "audio.room_mic", channel: "room-mic")
        case .talk: Rule(relay: true, scopes: ["microphone.talk"], channel: "mic-in")
        case .talkRoute: Rule(deviceFeature: "audio.virtual_mic")
        case .deviceSpeaker: Rule(deviceFeature: "audio.playback")
        case .microphoneRecording: Rule(deviceFeature: "audio.room_mic")
        // Opening the camera track is itself the capture lease, so relay
        // controllers can watch the last selected camera without HTTP.
        case .cameraLive: Rule(relay: true, scopes: ["camera"], deviceFeature: "camera.live")
        case .cameraSwitch, .cameraRecording, .cameraStill: Rule(deviceFeature: "camera.live")
        case .files: Rule(deviceFeature: "files.streaming")
        case .filesWrite: Rule(deviceFeature: "files.streaming")
        case .photos: Rule(deviceFeature: "media.library")
        case .photosDelete: Rule(deviceFeature: "media.library")
        case .terminal: Rule(deviceFeature: "terminal.pty")
        case .console, .clipboard, .automation, .orientation, .brightness, .system, .quality, .screenshotFull:
            Rule()
        case .respring, .systemDestructive: Rule(deviceFeature: "destructive.confirmation")
        case .screenshotFrame: Rule(relay: true, scopes: ["screen.view"], requiresPeer: true)
        case .pointer: Rule(relay: true, scopes: ["device.control"], channel: "pointer", extraChannel: "pointer-motion")
        case .macros, .hardwareButtons, .keyboard: Rule(relay: true, scopes: ["device.control"], channel: "control")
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

    var capabilities: [RemoteCapability] {
        switch self {
        case .audio: [.listen, .roomMicrophone, .talk, .talkRoute, .deviceSpeaker, .microphoneRecording]
        case .camera: [.cameraLive, .cameraSwitch, .cameraStill, .cameraRecording]
        case .files: [.files, .filesWrite]
        case .photos: [.photos, .photosDelete]
        case .terminal: [.terminal]
        case .console: [.console, .automation, .orientation, .brightness, .respring]
        case .system: [.system, .systemDestructive]
        case .clipboard: [.clipboard]
        case .screenshot: [.screenshotFull, .screenshotFrame]
        case .quality: [.quality]
        case .pointer: [.pointer]
        case .macros: [.macros]
        }
    }
}

extension RemoteFeatureContext {
    /// Available when any capability is. Otherwise the most actionable
    /// block: a capability that exists on this path (missing scope, not
    /// connected, unsupported) explains more than "Local network only" from a
    /// sibling that never works here.
    func availability(of tool: RemoteTool) -> RemoteFeatureAvailability {
        let states = tool.capabilities.map(availability(of:))
        if states.contains(.available) { return .available }
        return states.first { $0.block != .localNetworkOnly } ?? states.first ?? .unavailable(.notConnected)
    }
}
