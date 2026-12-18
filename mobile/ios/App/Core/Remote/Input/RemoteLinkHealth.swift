import Foundation
import RctlRealtime

/// One glance at the link: is it live, which way does media travel, how far
/// away is the device, and when it is not well, one line saying why. A port
/// of the browser client's `web/src/lib/link.ts` thresholds, fed by the
/// native session state instead of status strings. Pure, so every rule is
/// testable; the stage and Session Controls render whatever this returns.
enum RemoteLinkLevel: String, Equatable, Sendable {
    case connecting, good, fair, poor, down
}

/// How media travels. A LAN session is the local network; a relay session can
/// still negotiate a direct peer-to-peer path. Only a TURN candidate means
/// media is relayed.
enum RemoteLinkRoute: String, Equatable, Sendable {
    case lan = "LAN"
    case direct = "Direct"
    case relay = "Relay"

    var detail: String {
        switch self {
        case .lan: "Local network"
        case .direct: "Peer to peer"
        case .relay: "TURN relay"
        }
    }
}

struct RemoteLinkHealth: Equatable, Sendable {
    /// The transport facts the health depends on.
    struct Input: Equatable, Sendable {
        var state: RctlRealtimeConnectionState
        var reconnecting = false
        var videoHealth: RctlVideoHealth = .waiting
        var videoAvailable = false
        var diagnostics = RctlRealtimeDiagnostics()
        var isLocal: Bool
        /// A video freeze happened within `freezeWindow` (see `RemoteFreezeTracker`).
        var recentFreeze = false
    }

    /// Round trips under 80 ms feel attached to the finger; past 200 ms a drag
    /// visibly trails it.
    static let fairRoundTrip: Double = 80
    static let poorRoundTrip: Double = 200
    /// How long a freeze keeps the status amber.
    static let freezeWindow: TimeInterval = 10

    let level: RemoteLinkLevel
    /// Nil while the route is not known yet.
    let route: RemoteLinkRoute?
    /// "24 ms", "<1 ms", or nil when the round trip is unknown.
    let latency: String?
    /// One short sentence for the accessible name and the details row.
    let summary: String
    /// Why the link is not well, in one line; nil while it is (or still connecting).
    let reason: String?

    var routeDetail: String { route?.detail ?? "—" }
    /// The notice is shown only for trouble, never for connecting.
    var isTrouble: Bool { [.fair, .poor, .down].contains(level) && reason != nil }

    static func formatLatency(_ milliseconds: Double) -> String {
        if milliseconds < 1 { return "<1 ms" }
        if milliseconds < 999.5 { return "\(Int(milliseconds.rounded())) ms" }
        return String(format: "%.1f s", milliseconds / 1000)
    }

    static func route(isLocal: Bool, media: RctlMediaRoute) -> RemoteLinkRoute? {
        if isLocal { return .lan }
        switch media {
        case .turn: return .relay
        case .direct: return .direct
        case .unknown: return nil
        }
    }

    init(level: RemoteLinkLevel, route: RemoteLinkRoute?, latency: String?, summary: String, reason: String?) {
        self.level = level
        self.route = route
        self.latency = latency
        self.summary = summary
        self.reason = reason
    }

    init(_ input: Input) {
        let way = Self.route(isLocal: input.isLocal, media: input.diagnostics.route)
        let rtt = input.diagnostics.roundTripMilliseconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let latency = rtt.map(Self.formatLatency)
        let place: String = switch way {
        case .lan: " · Local network"
        case .relay: " · Through the relay"
        case .direct: " · Direct"
        case nil: ""
        }

        if input.reconnecting {
            self.init(level: .fair, route: way, latency: nil, summary: "Reconnecting", reason: "Reconnecting to the device")
            return
        }
        switch input.state {
        case .idle, .signaling, .connecting:
            self.init(level: .connecting, route: way, latency: nil, summary: "Connecting", reason: nil)
            return
        case .failed:
            self.init(level: .down, route: way, latency: nil, summary: "Not connected", reason: "Connection failed")
            return
        case .disconnected:
            self.init(level: .down, route: way, latency: nil, summary: "Not connected", reason: "Not connected")
            return
        case .closed:
            self.init(level: .down, route: way, latency: nil, summary: "Not connected", reason: "Session ended")
            return
        case .connected:
            break
        }
        // Connected, but the decoder is starved right now: the picture is not live.
        if input.videoHealth == .stalled {
            self.init(level: .poor, route: way, latency: latency, summary: "Video paused\(place)", reason: "Video paused · no fresh frames")
            return
        }
        guard input.videoAvailable else {
            self.init(level: .connecting, route: way, latency: nil, summary: "Waiting for video", reason: nil)
            return
        }
        // Frame rate is not a health signal: a still screen sends almost no
        // frames. A fresh freeze is.
        let froze = input.recentFreeze
        let slow = rtt.map { $0 > Self.fairRoundTrip } ?? false
        var level: RemoteLinkLevel = .good
        if slow || froze { level = .fair }
        if (rtt.map { $0 > Self.poorRoundTrip } ?? false) || (froze && slow) { level = .poor }
        let quality = switch level {
        case .good: "Connected"
        case .fair: "Slow connection"
        default: "Poor connection"
        }
        let slowReason = slow ? "Long round trip · \(latency ?? "")" : nil
        let reason: String? = froze
            ? (slow ? "Video froze · \(latency ?? "") round trip" : "The video froze a moment ago")
            : slowReason
        self.init(level: level, route: way, latency: latency, summary: "\(quality)\(place)", reason: reason)
    }
}

/// Remembers when the video last froze. A freeze is a transition from flowing
/// to stalled frames; the time survives a reconnect so the status stays amber
/// for the whole window, as in the browser client.
struct RemoteFreezeTracker: Equatable, Sendable {
    private var last: RctlVideoHealth = .waiting
    private(set) var frozeAt: TimeInterval?

    mutating func observe(_ health: RctlVideoHealth, at now: TimeInterval) {
        if health == .stalled, last == .flowing { frozeAt = now }
        last = health
    }

    func recentFreeze(at now: TimeInterval, window: TimeInterval = RemoteLinkHealth.freezeWindow) -> Bool {
        guard let frozeAt else { return false }
        return now >= frozeAt && now - frozeAt < window
    }

    /// When the amber window ends, so a caller can re-render once instead of polling.
    func freezeWindowEnd(window: TimeInterval = RemoteLinkHealth.freezeWindow) -> TimeInterval? {
        frozeAt.map { $0 + window }
    }
}

/// When trouble starts, one line shows for a few seconds. A new kind of
/// trouble shows it again; the same trouble with a new round-trip figure only
/// updates the text.
struct RemoteLinkNoticePolicy: Equatable, Sendable {
    static let showDuration: TimeInterval = 6

    private var kind: String?
    private(set) var shownUntil: TimeInterval = 0

    static func kind(of reason: String?) -> String? {
        guard let reason else { return nil }
        // Each run of digits becomes one mark, so "12 ms" and "120 ms" are the same kind.
        var result = ""
        var inNumber = false
        for character in reason {
            if character.isASCII, character.isNumber {
                if !inNumber { result.append("#") }
                inNumber = true
            } else {
                result.append(character)
                inNumber = false
            }
        }
        return result
    }

    /// Returns the reason to show now, or nil when the notice is hidden.
    mutating func update(_ health: RemoteLinkHealth, at now: TimeInterval) -> String? {
        let reason = health.isTrouble ? health.reason : nil
        let next = Self.kind(of: reason)
        if next != kind {
            kind = next
            shownUntil = next == nil ? 0 : now + Self.showDuration
        }
        guard let reason, now < shownUntil else { return nil }
        return reason
    }
}
