import Foundation
import RctlClient
import RctlRealtime

/// The model values the remote screen renders, captured once per render pass.
/// Plain data so every presentation rule can be tested without UIKit or a
/// live session.
struct RemoteSessionSnapshot: Equatable {
    var state: RctlRealtimeConnectionState = .idle
    var videoAvailable = false
    var videoHealth: RctlVideoHealth = .waiting
    var media: ControllerMediaRole = .screen
    var interactionMode: RemoteInteractionMode = .view
    var canControl = false
    var reconnecting = false
    var reconnectAttempt = 0
    var errorMessage: String?
    var isLocal: Bool
}

/// Semantic color role of a piece of remote chrome; views map it to `RCColor`.
enum RemoteTone: Equatable, Sendable {
    case success
    case accent
    case danger
    case text
    case secondary
    case tertiary
}

/// Display values for the session chrome, derived from a snapshot: connection
/// label and tone, mode chip and session overlay rules.
struct RemoteSessionPresentation: Equatable {
    enum InterruptionKind: Equatable, Sendable {
        /// The session was closed (explicitly, by suspension, or by the peer).
        case sessionEnded
        /// Connected, but no fresh frames arrive; control is disabled.
        case videoPaused
        /// Failed or disconnected transport.
        case connectionInterrupted
    }

    enum Recovery: Equatable, Sendable {
        /// Bounded automatic retry in progress ("Reconnecting n/3").
        case reconnecting(label: String)
        /// Manual reconnect button.
        case reconnectButton
    }

    struct Interruption: Equatable, Sendable {
        let kind: InterruptionKind
        let title: String
        let message: String
        let recovery: Recovery
    }

    enum Overlay: Equatable, Sendable {
        case hidden
        /// Compact spinner pill while the session is preparing or waiting for video.
        case progress(label: String)
        case interruption(Interruption)
    }

    static let reconnectAttemptLimit = 3

    let connectionLabel: String
    let connectionTone: RemoteTone
    /// Video is flowing on a connected session; the status dot pulses.
    let isLive: Bool
    let modeLabel: String
    let modeTone: RemoteTone
    let media: ControllerMediaRole
    let isControlMode: Bool
    /// Control is negotiated and video is fresh; the Control segment is selectable.
    let canSelectControl: Bool
    /// Screen source, Control selected and allowed: remote input, Home and Keyboard are enabled.
    let controlsEnabled: Bool
    let overlay: Overlay
    let viewportHint: String

    init(_ snapshot: RemoteSessionSnapshot) {
        connectionLabel = Self.connectionLabel(snapshot)
        connectionTone = Self.connectionTone(snapshot)
        isLive = snapshot.state == .connected && snapshot.videoAvailable && snapshot.videoHealth == .flowing
        media = snapshot.media
        isControlMode = snapshot.interactionMode == .control
        canSelectControl = snapshot.canControl
        controlsEnabled = snapshot.media == .screen && snapshot.canControl && snapshot.interactionMode == .control
        if snapshot.media == .camera {
            modeLabel = "CAMERA"
            modeTone = .text
        } else if snapshot.interactionMode == .control {
            modeLabel = "CONTROL"
            modeTone = .accent
        } else {
            modeLabel = "VIEW ONLY"
            modeTone = .secondary
        }
        overlay = Self.overlay(snapshot, connectionLabel: connectionLabel)
        viewportHint = controlsEnabled ? "Touches control the remote device" : "Select Control to enable remote input"
    }

    /// Spoken form of the mode chip ("View only" instead of the uppercase chip text).
    var modeAccessibilityValue: String {
        switch modeLabel {
        case "CAMERA": "Camera"
        case "CONTROL": "Control"
        default: "View only"
        }
    }

    private static func connectionLabel(_ snapshot: RemoteSessionSnapshot) -> String {
        switch snapshot.state {
        case .idle: "Ready"
        case .signaling: snapshot.isLocal ? "Connecting locally" : "Authorizing"
        case .connecting: "Connecting"
        case .connected:
            if snapshot.videoHealth == .stalled {
                "Video paused"
            } else if !snapshot.videoAvailable {
                "Waiting for video"
            } else {
                snapshot.media == .camera ? "Live camera" : "Live screen"
            }
        case .disconnected: "Disconnected"
        case .failed: "Connection failed"
        case .closed: "Closed"
        }
    }

    private static func connectionTone(_ snapshot: RemoteSessionSnapshot) -> RemoteTone {
        switch snapshot.state {
        case .connected: snapshot.videoHealth == .flowing ? .success : .accent
        case .failed, .disconnected: .danger
        case .signaling, .connecting: .accent
        case .idle, .closed: .tertiary
        }
    }

    private static func overlay(_ snapshot: RemoteSessionSnapshot, connectionLabel: String) -> Overlay {
        let interrupted = [.closed, .failed, .disconnected].contains(snapshot.state)
        guard interrupted || snapshot.videoHealth == .stalled else {
            return snapshot.videoAvailable ? .hidden : .progress(label: connectionLabel)
        }
        let kind: InterruptionKind = snapshot.state == .closed
            ? .sessionEnded
            : (snapshot.videoHealth == .stalled ? .videoPaused : .connectionInterrupted)
        let title = switch kind {
        case .sessionEnded: "Session ended"
        case .videoPaused: "Video paused"
        case .connectionInterrupted: "Connection interrupted"
        }
        // Stalled video explains itself first; a closed session keeps a
        // model-provided reason (e.g. changed controller access) visible.
        let message: String
        if snapshot.videoHealth == .stalled {
            message = "No fresh frames. Control is disabled."
        } else if snapshot.state == .closed {
            message = snapshot.errorMessage ?? "Reconnect to start a new session."
        } else {
            message = snapshot.errorMessage ?? "The device connection was interrupted."
        }
        let recovery: Recovery = snapshot.reconnecting
            ? .reconnecting(label: "Reconnecting \(snapshot.reconnectAttempt)/\(reconnectAttemptLimit)")
            : .reconnectButton
        return .interruption(Interruption(kind: kind, title: title, message: message, recovery: recovery))
    }
}

/// Read-only facts about the session's route. Deliberately factual: LAN is a
/// trusted network, not an authenticated pairing, and Relay is a route.
struct RemoteAccessPathPresentation: Equatable {
    let isLocal: Bool
    /// Badge text ("LAN" / "Relay").
    let badgeText: String
    let accessibilityLabel: String
    let pathDescription: String
    let endpoint: String
    let trust: String
    let trustTone: RemoteTone

    init(_ path: RemoteAccessPath) {
        switch path {
        case let .lan(address):
            isLocal = true
            endpoint = address.displayAddress
        case let .relay(origin):
            isLocal = false
            if let origin, let host = URLComponents(string: origin)?.host {
                endpoint = host
            } else {
                endpoint = origin ?? "Unavailable"
            }
        }
        badgeText = path.label
        accessibilityLabel = isLocal ? "Connection path: local network" : "Connection path: relay"
        pathDescription = isLocal ? "Local network" : "Relay"
        trust = isLocal ? "Trusted network · not paired" : "Authenticated controller"
        trustTone = isLocal ? .accent : .success
    }
}

/// Formatted live transport metrics. Unknown values stay "Unavailable", never zero.
struct RemoteDiagnosticsPresentation: Equatable {
    struct Metric: Equatable {
        let title: String
        let value: String
    }

    static let unavailable = "Unavailable"

    let framesPerSecond: Metric
    let bitrate: Metric
    let packetLoss: Metric
    let roundTrip: Metric
    let route: Metric

    var metrics: [Metric] { [framesPerSecond, bitrate, packetLoss, roundTrip, route] }

    init(_ diagnostics: RctlRealtimeDiagnostics, locale: Locale = .current) {
        let (fpsText, bitrateText, lossText, rttText) = Self.formatMetrics(diagnostics, locale: locale)
        framesPerSecond = Metric(title: "Decoded FPS", value: fpsText)
        bitrate = Metric(title: "Video bitrate", value: bitrateText)
        packetLoss = Metric(title: "Packet loss", value: lossText)
        roundTrip = Metric(title: "RTT", value: rttText)
        route = Metric(title: "Media route", value: diagnostics.route.rawValue)
    }

    private struct CachedLocaleFormatters {
        let whole: NumberFormatter
        let tenths: NumberFormatter
        /// True when the locale uses standard ASCII digits `0…9` with standard
        /// 3-digit grouping (`1,234.5` or `1.234,5`), enabling a zero-ICU fast path.
        let supportsASCIIFastPath: Bool
        let groupingSeparator: String
        let decimalSeparator: String
    }

    /// Diagnostics render every second while the sheet is open; formatters
    /// are expensive to create, so reuse one per locale while holding
    /// `formatterLock` for thread safety.
    private static let formatterLock = NSLock()
    private static let maxCachedLocales = 16
    nonisolated(unsafe) private static var localeCache: [String: CachedLocaleFormatters] = [:]

    /// Clears cached locale formatters when user region/number-format overrides change.
    nonisolated(unsafe) private static let localeInvalidationObserver: NSObjectProtocol = {
        NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            invalidateFormatterCache()
        }
    }()

    static func invalidateFormatterCache() {
        formatterLock.lock()
        localeCache.removeAll(keepingCapacity: true)
        formatterLock.unlock()
    }

#if DEBUG
    static var cachedLocaleFormatterCountForTesting: Int {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return localeCache.count
    }
#endif

    private static func formatMetrics(
        _ diagnostics: RctlRealtimeDiagnostics,
        locale: Locale
    ) -> (fps: String, bitrate: String, loss: String, rtt: String) {
        _ = localeInvalidationObserver
        let localeID = locale.identifier
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let entry = cachedLocaleLocked(localeID: localeID, locale: locale)

        func formatWhole(_ value: Double?, suffix: String) -> String {
            guard let value, value.isFinite else { return Self.unavailable }
            if entry.supportsASCIIFastPath, value >= 0, value < 999_999.5 {
                let rounded = Int(value.rounded(.toNearestOrEven))
                return formatGroupedASCII(rounded, grouping: entry.groupingSeparator) + suffix
            }
            guard let text = entry.whole.string(from: NSNumber(value: value)) else { return Self.unavailable }
            return suffix.isEmpty ? text : text + suffix
        }

        func formatTenths(_ value: Double?, suffix: String) -> String {
            guard let value, value.isFinite else { return Self.unavailable }
            if entry.supportsASCIIFastPath, value >= 0, value < 999_999.95 {
                let scaled = Int((value * 10.0).rounded(.toNearestOrEven))
                let intPart = scaled / 10
                let fracPart = scaled % 10
                return "\(formatGroupedASCII(intPart, grouping: entry.groupingSeparator))\(entry.decimalSeparator)\(fracPart)\(suffix)"
            }
            guard let text = entry.tenths.string(from: NSNumber(value: value)) else { return Self.unavailable }
            return suffix.isEmpty ? text : text + suffix
        }

        return (
            fps: formatTenths(diagnostics.framesPerSecond, suffix: ""),
            bitrate: formatWhole(diagnostics.bitsPerSecond.map { $0 / 1000 }, suffix: " kbps"),
            loss: formatTenths(diagnostics.packetLossPercent, suffix: "%"),
            rtt: formatWhole(diagnostics.roundTripMilliseconds, suffix: " ms")
        )
    }

    private static func formatGroupedASCII(_ value: Int, grouping: String) -> String {
        guard value >= 1_000, !grouping.isEmpty else { return String(value) }
        let thousands = value / 1_000
        let remainder = value % 1_000
        let r2 = remainder / 100
        let r1 = (remainder / 10) % 10
        let r0 = remainder % 10
        if thousands < 1_000 {
            return "\(thousands)\(grouping)\(r2)\(r1)\(r0)"
        }
        let millions = thousands / 1_000
        let remThousands = thousands % 1_000
        let t2 = remThousands / 100
        let t1 = (remThousands / 10) % 10
        let t0 = remThousands % 10
        return "\(millions)\(grouping)\(t2)\(t1)\(t0)\(grouping)\(r2)\(r1)\(r0)"
    }

    private static func cachedLocaleLocked(
        localeID: String,
        locale: Locale
    ) -> CachedLocaleFormatters {
        if let cached = localeCache[localeID] { return cached }
        if localeCache.count >= maxCachedLocales {
            localeCache.removeAll(keepingCapacity: true)
        }
        let whole = makeFormatter(fractionDigits: 0, locale: locale)
        let tenths = makeFormatter(fractionDigits: 1, locale: locale)
        let grouping = whole.groupingSeparator ?? ""
        let decimal = tenths.decimalSeparator ?? "."
        let probe = tenths.string(from: NSNumber(value: 123_456.7))
        let expected = "123\(grouping)456\(decimal)7"
        let supportsFast = probe == expected
            && whole.groupingSize == 3
            && (whole.secondaryGroupingSize == 0 || whole.secondaryGroupingSize == 3)
            && whole.string(from: NSNumber(value: 1_000)) == "1\(grouping)000"
        let created = CachedLocaleFormatters(
            whole: whole,
            tenths: tenths,
            supportsASCIIFastPath: supportsFast,
            groupingSeparator: grouping,
            decimalSeparator: decimal
        )
        localeCache[localeID] = created
        return created
    }

    private static func makeFormatter(fractionDigits: Int, locale: Locale) -> NumberFormatter {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.minimumFractionDigits = fractionDigits
        formatter.maximumFractionDigits = fractionDigits
        formatter.roundingMode = .halfEven
        return formatter
    }
}

/// State of the Session Controls sheet.
struct RemoteToolsPresentation: Equatable {
    let diagnostics: RemoteDiagnosticsPresentation
    /// Hardware actions and Lock require Control on the screen source.
    let actionsEnabled: Bool
    /// Every remote tool with its current availability, in display order.
    var tools: [RemoteToolEntryPresentation] = []
    /// Link status line ("Connected · Local network · 12 ms"); nil while unknown.
    var link: RemoteLinkHealth?
}

extension RemoteLinkHealth {
    /// The status line for Session Controls: the quality, then the round
    /// trip. The route has its own row there, so it is left out.
    var statusText: String {
        let quality: Substring = if let range = summary.range(of: " · ") {
            summary[..<range.lowerBound]
        } else {
            summary[...]
        }
        guard let latency, level != .connecting, level != .down else { return String(quality) }
        return "\(quality) · \(latency)"
    }

    var tone: RemoteTone {
        switch level {
        case .good: .success
        case .fair: .accent
        case .poor, .down: .danger
        case .connecting: .secondary
        }
    }
}

struct RemoteToolEntryPresentation: Equatable {
    let tool: RemoteTool
    let availability: RemoteFeatureAvailability

    static func all(in context: RemoteFeatureContext?) -> [RemoteToolEntryPresentation] {
        RemoteTool.allCases.map { tool in
            RemoteToolEntryPresentation(tool: tool, availability: context?.availability(of: tool) ?? .unavailable(.notConnected))
        }
    }
}
