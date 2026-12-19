import Foundation

// Typed responses of the native relay administration contract
// (protocol/controller-admin-v1.md). Field names mirror the browser admin's
// JSON. Timestamps are unix seconds. See RelayAdminDecoding.swift for the
// leniency rules; properties are `var` with neutral defaults so fixtures and
// the demo relay can build values field by field.

// MARK: - Relay status

public struct RelayAdminStatus: Decodable, Equatable, Sendable {
    public struct DevicePackage: Decodable, Equatable, Sendable {
        public var architecture: RelayAdminPackageArchitecture
        public var version: String

        public init(architecture: RelayAdminPackageArchitecture, version: String) {
            self.architecture = architecture
            self.version = version
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            architecture = try c.decode(RelayAdminPackageArchitecture.self, forKey: .architecture)
            version = c.lenient(.version, "")
        }

        private enum CodingKeys: String, CodingKey { case architecture, version }
    }

    public var version: String
    public var goVersion: String?
    public var startedAt: Int64?
    public var uptimeSeconds: Int64 = 0
    public var devicesTotal = 0
    public var devicesOnline = 0
    public var devicesPending = 0
    /// Open browser admin sessions.
    public var sessions = 0
    public var protocolMajor = 0
    public var protocolMinor = 0
    public var features: [String] = []
    public var updateConfigured = false
    public var updateTargetVersion: String?
    public var rootlessUpdateConfigured = false
    public var rootlessUpdateTargetVersion: String?
    public var devicePackageAvailable = false
    public var devicePackages: [DevicePackage] = []
    public var devicePackageVersion: String?
    /// Zero disables the automatic purge of revoked and used history.
    public var historyRetentionSeconds: Int64 = 0
    public var memoryAllocatedBytes: Int64?
    public var memorySystemBytes: Int64?
    public var goroutines: Int?

    public init(version: String) {
        self.version = version
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = c.lenient(.version, "")
        goVersion = c.lenientText(.goVersion)
        startedAt = c.lenient(.startedAt)
        uptimeSeconds = c.lenient(.uptimeSeconds, 0)
        devicesTotal = c.lenient(.devicesTotal, 0)
        devicesOnline = c.lenient(.devicesOnline, 0)
        devicesPending = c.lenient(.devicesPending, 0)
        sessions = c.lenient(.sessions, 0)
        protocolMajor = c.lenient(.protocolMajor, 0)
        protocolMinor = c.lenient(.protocolMinor, 0)
        features = c.lenient(.features, [])
        updateConfigured = c.lenient(.updateConfigured, false)
        updateTargetVersion = c.lenientText(.updateTargetVersion)
        rootlessUpdateConfigured = c.lenient(.rootlessUpdateConfigured, false)
        rootlessUpdateTargetVersion = c.lenientText(.rootlessUpdateTargetVersion)
        devicePackageAvailable = c.lenient(.devicePackageAvailable, false)
        devicePackages = c.lenientList(.devicePackages)
        devicePackageVersion = c.lenientText(.devicePackageVersion)
        historyRetentionSeconds = c.lenient(.historyRetentionSeconds, 0)
        memoryAllocatedBytes = c.lenient(.memoryAllocatedBytes)
        memorySystemBytes = c.lenient(.memorySystemBytes)
        goroutines = c.lenient(.goroutines)
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case goVersion = "go_version"
        case startedAt = "started_at"
        case uptimeSeconds = "uptime_seconds"
        case devicesTotal = "devices_total"
        case devicesOnline = "devices_online"
        case devicesPending = "devices_pending"
        case sessions
        case protocolMajor = "protocol_major"
        case protocolMinor = "protocol_minor"
        case features
        case updateConfigured = "update_configured"
        case updateTargetVersion = "update_target_version"
        case rootlessUpdateConfigured = "rootless_update_configured"
        case rootlessUpdateTargetVersion = "rootless_update_target_version"
        case devicePackageAvailable = "device_package_available"
        case devicePackages = "device_packages"
        case devicePackageVersion = "device_package_version"
        case historyRetentionSeconds = "history_retention_seconds"
        case memoryAllocatedBytes = "mem_alloc_bytes"
        case memorySystemBytes = "mem_sys_bytes"
        case goroutines
    }
}

public enum RelayAdminPackageArchitecture: RelayAdminValue {
    /// Rootful jailbreaks.
    case rootful
    /// Rootless jailbreaks.
    case rootless
    case unrecognized(String)

    public init(rawValue: String) {
        switch rawValue {
        case "iphoneos-arm": self = .rootful
        case "iphoneos-arm64": self = .rootless
        default: self = .unrecognized(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .rootful: "iphoneos-arm"
        case .rootless: "iphoneos-arm64"
        case let .unrecognized(value): value
        }
    }
}

// MARK: - Relay server updates

public struct RelayAdminHostUpdates: Decodable, Equatable, Sendable {
    public enum Phase: RelayAdminValue {
        case idle, checking, downloading, installing, recovering, succeeded, failed, interrupted
        case recoveryRequired, checkFailed, storageError
        /// The supervisor itself reports `unknown`: its status is unavailable.
        case unavailable
        case unrecognized(String)

        public init(rawValue: String) {
            switch rawValue {
            case "idle": self = .idle
            case "checking": self = .checking
            case "downloading": self = .downloading
            case "installing": self = .installing
            case "recovering": self = .recovering
            case "succeeded": self = .succeeded
            case "failed": self = .failed
            case "interrupted": self = .interrupted
            case "recovery_required": self = .recoveryRequired
            case "check_failed": self = .checkFailed
            case "storage_error": self = .storageError
            case "unknown": self = .unavailable
            default: self = .unrecognized(rawValue)
            }
        }

        public var rawValue: String {
            switch self {
            case .idle: "idle"
            case .checking: "checking"
            case .downloading: "downloading"
            case .installing: "installing"
            case .recovering: "recovering"
            case .succeeded: "succeeded"
            case .failed: "failed"
            case .interrupted: "interrupted"
            case .recoveryRequired: "recovery_required"
            case .checkFailed: "check_failed"
            case .storageError: "storage_error"
            case .unavailable: "unknown"
            case let .unrecognized(value): value
            }
        }

        /// A job is running; controls that start another one stay disabled.
        public var isBusy: Bool {
            switch self {
            case .checking, .downloading, .installing, .recovering: true
            default: false
            }
        }
    }

    public struct Job: Decodable, Equatable, Sendable {
        public var target: String
        public var phase: Phase
        public var error: String?
        public var startedAt: Int64 = 0
        public var completedAt: Int64?

        public init(target: String, phase: Phase) {
            self.target = target
            self.phase = phase
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            target = c.lenient(.target, "")
            phase = c.lenient(.phase, .unavailable)
            error = c.lenientText(.error)
            startedAt = c.lenient(.startedAt, 0)
            completedAt = c.lenient(.completedAt)
        }

        private enum CodingKeys: String, CodingKey {
            case target, phase, error
            case startedAt = "started_at"
            case completedAt = "completed_at"
        }
    }

    public struct Policy: Codable, Equatable, Sendable {
        public var automatic: Bool
        /// 0...23, UTC.
        public var hourUTC: Int

        public init(automatic: Bool, hourUTC: Int) {
            self.automatic = automatic
            self.hourUTC = hourUTC
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            automatic = c.lenient(.automatic, false)
            hourUTC = min(23, max(0, c.lenient(.hourUTC, 0)))
        }

        private enum CodingKeys: String, CodingKey {
            case automatic
            case hourUTC = "hour_utc"
        }
    }

    public var agentVersion: String = ""
    public var installed: String
    public var latest: String?
    public var available = false
    public var checkedAt: Int64?
    public var phase: Phase = .idle
    public var target: String?
    public var error: String?
    public var job: Job?
    public var policy = Policy(automatic: false, hourUTC: 3)

    public init(installed: String) {
        self.installed = installed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agentVersion = c.lenient(.agentVersion, "")
        installed = c.lenient(.installed, "")
        latest = c.lenientText(.latest)
        available = c.lenient(.available, false)
        checkedAt = c.lenient(.checkedAt)
        phase = c.lenient(.phase, .unavailable)
        target = c.lenientText(.target)
        error = c.lenientText(.error)
        job = c.lenient(.job)
        policy = c.lenient(.policy, Policy(automatic: false, hourUTC: 0))
    }

    private enum CodingKeys: String, CodingKey {
        case agentVersion = "agent_version"
        case installed, latest, available
        case checkedAt = "checked_at"
        case phase, target, error, job, policy
    }
}

// MARK: - Browser admin sessions

public struct RelayAdminBrowserSession: Decodable, Equatable, Identifiable, Sendable {
    public var id: String
    /// Always false for a native controller: it holds no browser session.
    public var current = false
    public var createdAt: Int64 = 0
    public var lastSeenAt: Int64 = 0
    public var expiresAt: Int64 = 0
    public var ip: String = ""
    public var userAgent: String = ""
    public var clientHints: String?
    /// `navigator.maxTouchPoints` of the browser; above 1 identifies an iPad.
    public var touchPoints: Int?

    public init(id: String) {
        self.id = id
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        current = c.lenient(.current, false)
        createdAt = c.lenient(.createdAt, 0)
        lastSeenAt = c.lenient(.lastSeenAt, 0)
        expiresAt = c.lenient(.expiresAt, 0)
        ip = c.lenient(.ip, "")
        userAgent = c.lenient(.userAgent, "")
        clientHints = c.lenientText(.clientHints)
        touchPoints = c.lenient(.touchPoints)
    }

    private enum CodingKeys: String, CodingKey {
        case id, current, ip
        case createdAt = "created_at"
        case lastSeenAt = "last_seen_at"
        case expiresAt = "expires_at"
        case userAgent = "user_agent"
        case clientHints = "client_hints"
        case touchPoints = "touch_points"
    }
}

public struct RelayAdminRevokeResult: Decodable, Equatable, Sendable {
    public var revoked: Int?

    public init(revoked: Int? = nil) {
        self.revoked = revoked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revoked = c.lenient(.revoked)
    }

    private enum CodingKeys: String, CodingKey { case revoked }
}

// MARK: - Activity

public enum RelayAdminActorKind: RelayAdminValue {
    case admin, controller, device, system, guest
    case unrecognized(String)

    public init(rawValue: String) {
        switch rawValue {
        case "admin": self = .admin
        case "controller": self = .controller
        case "device": self = .device
        case "system": self = .system
        case "guest": self = .guest
        default: self = .unrecognized(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .admin: "admin"
        case .controller: "controller"
        case .device: "device"
        case .system: "system"
        case .guest: "guest"
        case let .unrecognized(value): value
        }
    }
}

public struct RelayAdminAuditEntry: Decodable, Equatable, Identifiable, Sendable {
    public var id: Int64
    public var timestamp: Int64 = 0
    /// Event name as written by the relay (`admin_device_approved`, ...). Kept
    /// raw so events added by newer relays still list; the app maps labels.
    public var event: String
    public var ip: String = ""
    public var sessionID: String?
    public var method: String = ""
    public var path: String = ""
    /// JSON object text with event-specific details, when present.
    public var detail: String? {
        didSet {
            if detail != oldValue {
                detailCache = detail != nil ? AuditDetailFieldsCache() : nil
            }
        }
    }
    public var actorKind: RelayAdminActorKind?
    public var actorID: String?
    public var actorLabel: String?
    public var actorUserAgent: String?
    public var actorHints: String?
    public var actorTouchPoints: Int?

    private var detailCache: AuditDetailFieldsCache?

    public init(id: Int64, event: String) {
        self.id = id
        self.event = event
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int64.self, forKey: .id)
        timestamp = c.lenient(.timestamp, 0)
        event = c.lenient(.event, "")
        ip = c.lenient(.ip, "")
        sessionID = c.lenientText(.sessionID)
        method = c.lenient(.method, "")
        path = c.lenient(.path, "")
        let decodedDetail = c.lenientText(.detail)
        detail = decodedDetail
        detailCache = decodedDetail != nil ? AuditDetailFieldsCache() : nil
        actorKind = c.lenient(.actorKind)
        actorID = c.lenientText(.actorID)
        actorLabel = c.lenientText(.actorLabel)
        actorUserAgent = c.lenientText(.actorUserAgent)
        actorHints = c.lenientText(.actorHints)
        actorTouchPoints = c.lenient(.actorTouchPoints)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id &&
            lhs.timestamp == rhs.timestamp &&
            lhs.event == rhs.event &&
            lhs.ip == rhs.ip &&
            lhs.sessionID == rhs.sessionID &&
            lhs.method == rhs.method &&
            lhs.path == rhs.path &&
            lhs.detail == rhs.detail &&
            lhs.actorKind == rhs.actorKind &&
            lhs.actorID == rhs.actorID &&
            lhs.actorLabel == rhs.actorLabel &&
            lhs.actorUserAgent == rhs.actorUserAgent &&
            lhs.actorHints == rhs.actorHints &&
            lhs.actorTouchPoints == rhs.actorTouchPoints
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp = "ts"
        case event, ip
        case sessionID = "session_id"
        case method, path, detail
        case actorKind = "actor_kind"
        case actorID = "actor_id"
        case actorLabel = "actor_label"
        case actorUserAgent = "actor_ua"
        case actorHints = "actor_hints"
        case actorTouchPoints = "actor_touch"
    }

    /// The detail object as string values (numbers and booleans rendered as
    /// text, nested values dropped). Empty when there is no valid detail.
    public var detailFields: [String: String] {
        guard let detail, !detail.isEmpty else { return [:] }
        if let detailCache {
            return detailCache.fields(for: detail)
        }
        return Self.parseDetailFields(detail)
    }

    fileprivate static func parseDetailFields(_ detail: String) -> [String: String] {
        if let fast = parseDetailFieldsFast(detail) {
            return fast
        }
        guard let data = detail.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var fields: [String: String] = [:]
        fields.reserveCapacity(object.count)
        for (key, value) in object {
            switch value {
            case let string as String: fields[key] = string
            case let number as NSNumber:
                fields[key] = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
            default: continue
            }
        }
        return fields
    }

    private static func parseDetailFieldsFast(_ detail: String) -> [String: String]? {
        var copy = detail
        return copy.withUTF8 { utf8 in
            let len = utf8.count
            var i = 0

            @inline(__always)
            func skipWS() {
                while i < len {
                    let b = utf8[i]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i &+= 1 }
                    else { break }
                }
            }

            @inline(__always)
            func readPlainASCIIString() -> Range<Int>? {
                guard i < len, utf8[i] == 0x22 else { return nil }
                i &+= 1
                let start = i
                while i < len {
                    let b = utf8[i]
                    if b == 0x22 {
                        let end = i
                        i &+= 1
                        return start..<end
                    }
                    if b == 0x5C || b < 0x20 || b >= 0x80 { return nil }
                    i &+= 1
                }
                return nil
            }

            @inline(__always)
            func makeString(_ range: Range<Int>) -> String {
                guard !range.isEmpty, let base = utf8.baseAddress else { return "" }
                return String(decoding: UnsafeBufferPointer(start: base.advanced(by: range.lowerBound), count: range.count), as: UTF8.self)
            }

            /// Validates and skips any nested JSON value (object, array, primitive).
            func skipValue(depth: Int) -> Bool {
                guard depth <= 16 else { return false }
                skipWS()
                guard i < len else { return false }
                let b = utf8[i]
                switch b {
                case 0x22: // string
                    return readPlainASCIIString() != nil
                case 0x7B: // object
                    i &+= 1
                    skipWS()
                    if i < len, utf8[i] == 0x7D { i &+= 1; return true }
                    while true {
                        guard readPlainASCIIString() != nil else { return false }
                        skipWS()
                        guard i < len, utf8[i] == 0x3A else { return false }
                        i &+= 1
                        guard skipValue(depth: depth &+ 1) else { return false }
                        skipWS()
                        guard i < len else { return false }
                        if utf8[i] == 0x2C { i &+= 1; skipWS(); continue }
                        if utf8[i] == 0x7D { i &+= 1; return true }
                        return false
                    }
                case 0x5B: // array
                    i &+= 1
                    skipWS()
                    if i < len, utf8[i] == 0x5D { i &+= 1; return true }
                    while true {
                        guard skipValue(depth: depth &+ 1) else { return false }
                        skipWS()
                        guard i < len else { return false }
                        if utf8[i] == 0x2C { i &+= 1; continue }
                        if utf8[i] == 0x5D { i &+= 1; return true }
                        return false
                    }
                case 0x74: // true
                    guard i &+ 4 <= len, utf8[i &+ 1] == 0x72, utf8[i &+ 2] == 0x75, utf8[i &+ 3] == 0x65 else { return false }
                    i &+= 4; return true
                case 0x66: // false
                    guard i &+ 5 <= len, utf8[i &+ 1] == 0x61, utf8[i &+ 2] == 0x6C, utf8[i &+ 3] == 0x73, utf8[i &+ 4] == 0x65 else { return false }
                    i &+= 5; return true
                case 0x6E: // null
                    guard i &+ 4 <= len, utf8[i &+ 1] == 0x75, utf8[i &+ 2] == 0x6C, utf8[i &+ 3] == 0x6C else { return false }
                    i &+= 4; return true
                case 0x2D, 0x30...0x39:
                    if b == 0x2D { i &+= 1; guard i < len else { return false } }
                    let d0 = utf8[i]
                    guard d0 >= 0x30, d0 <= 0x39 else { return false }
                    i &+= 1
                    var digits = 1
                    if d0 == 0x30 {
                        if i < len, utf8[i] >= 0x30, utf8[i] <= 0x39 { return false }
                    } else {
                        while i < len, utf8[i] >= 0x30, utf8[i] <= 0x39 {
                            digits &+= 1
                            if digits > 18 { return false }
                            i &+= 1
                        }
                    }
                    if i < len, utf8[i] == 0x2E {
                        i &+= 1
                        guard i < len, utf8[i] >= 0x30, utf8[i] <= 0x39 else { return false }
                        while i < len, utf8[i] >= 0x30, utf8[i] <= 0x39 {
                            digits &+= 1
                            if digits > 18 { return false }
                            i &+= 1
                        }
                    }
                    // Fall back to JSONSerialization for exponents (e.g. overflow validation).
                    if i < len, (utf8[i] == 0x65 || utf8[i] == 0x45) { return false }
                    return true
                default:
                    return false
                }
            }

            skipWS()
            guard i < len, utf8[i] == 0x7B else { return nil }
            i &+= 1
            skipWS()
            if i < len, utf8[i] == 0x7D {
                i &+= 1
                skipWS()
                return i == len ? [:] : nil
            }

            var fields: [String: String] = [:]
            var droppedKeys: Set<String>?

            @inline(__always)
            func recordField(_ key: String, _ value: String) -> Bool {
                if let droppedKeys, droppedKeys.contains(key) { return false }
                return fields.updateValue(value, forKey: key) == nil
            }

            @inline(__always)
            func recordDropped(_ key: String) -> Bool {
                if !fields.isEmpty, fields[key] != nil { return false }
                if droppedKeys == nil {
                    droppedKeys = [key]
                    return true
                }
                return droppedKeys!.insert(key).inserted
            }

            while true {
                guard let keyRange = readPlainASCIIString() else { return nil }
                skipWS()
                guard i < len, utf8[i] == 0x3A else { return nil }
                i &+= 1
                skipWS()
                guard i < len else { return nil }

                let key = makeString(keyRange)
                let b = utf8[i]
                if b == 0x22 {
                    guard let valRange = readPlainASCIIString(),
                          recordField(key, makeString(valRange)) else { return nil }
                } else if b == 0x74 { // true
                    guard i &+ 4 <= len, utf8[i &+ 1] == 0x72, utf8[i &+ 2] == 0x75, utf8[i &+ 3] == 0x65,
                          recordField(key, "true") else { return nil }
                    i &+= 4
                } else if b == 0x66 { // false
                    guard i &+ 5 <= len, utf8[i &+ 1] == 0x61, utf8[i &+ 2] == 0x6C, utf8[i &+ 3] == 0x73, utf8[i &+ 4] == 0x65,
                          recordField(key, "false") else { return nil }
                    i &+= 5
                } else if b == 0x6E { // null -> dropped
                    guard i &+ 4 <= len, utf8[i &+ 1] == 0x75, utf8[i &+ 2] == 0x6C, utf8[i &+ 3] == 0x6C,
                          recordDropped(key) else { return nil }
                    i &+= 4
                } else if b == 0x7B || b == 0x5B { // nested object or array -> validated & dropped
                    guard skipValue(depth: 0), recordDropped(key) else { return nil }
                } else if b == 0x2D || (b >= 0x30 && b <= 0x39) {
                    let numStart = i
                    var isNeg = false
                    if b == 0x2D {
                        isNeg = true
                        i &+= 1
                        guard i < len else { return nil }
                    }
                    let d0 = utf8[i]
                    guard d0 >= 0x30, d0 <= 0x39 else { return nil }
                    i &+= 1
                    if d0 == 0x30 {
                        // Reject "-0", leading zeros, or floats (let JSONSerialization handle)
                        if isNeg { return nil }
                        if i < len {
                            let next = utf8[i]
                            if (next >= 0x30 && next <= 0x39) || next == 0x2E || next == 0x65 || next == 0x45 { return nil }
                        }
                    } else {
                        var digits = 1
                        while i < len {
                            let c = utf8[i]
                            if c >= 0x30 && c <= 0x39 {
                                digits &+= 1
                                if digits > 18 { return nil }
                                i &+= 1
                            } else if c == 0x2E || c == 0x65 || c == 0x45 {
                                return nil // float/exponent -> fall back for exact NSNumber formatting
                            } else {
                                break
                            }
                        }
                    }
                    guard recordField(key, makeString(numStart..<i)) else { return nil }
                } else {
                    return nil
                }

                skipWS()
                guard i < len else { return nil }
                let sep = utf8[i]
                if sep == 0x2C {
                    i &+= 1
                    skipWS()
                    continue
                }
                if sep == 0x7D {
                    i &+= 1
                    break
                }
                return nil
            }
            skipWS()
            return i == len ? fields : nil
        }
    }
}

private final class AuditDetailFieldsCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: [String: String]?

    func fields(for detail: String) -> [String: String] {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let parsed = RelayAdminAuditEntry.parseDetailFields(detail)
        lock.lock()
        if let existing = cached {
            lock.unlock()
            return existing
        }
        cached = parsed
        lock.unlock()
        return parsed
    }
}

// MARK: - Devices

public enum RelayAdminDeviceStatus: RelayAdminValue {
    case pending, approved, revoked
    case unrecognized(String)

    public init(rawValue: String) {
        switch rawValue {
        case "pending": self = .pending
        case "approved": self = .approved
        case "revoked": self = .revoked
        default: self = .unrecognized(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .pending: "pending"
        case .approved: "approved"
        case .revoked: "revoked"
        case let .unrecognized(value): value
        }
    }
}

/// A device as relay administration sees it: every status, every platform.
/// Unlike `ControllerDevice`, nothing here is rejected for being pending,
/// revoked or incompatible.
public struct RelayAdminDevice: Decodable, Equatable, Identifiable, Sendable {
    public static let transactionalUpdateFeature = "update.transactional"
    public static let rootlessUpdateFeature = "update.transactional.rootless"
    public static let localAccessPolicyFeature = "network.local_access_policy"
    public static let guestSessionsFeature = "guest.scoped_sessions_v1"
    public static let guestOperationsFeature = "guest.operations_v1"

    public var id: String
    public var name: String
    public var status: RelayAdminDeviceStatus
    public var online = false
    public var createdAt: Int64 = 0
    public var updatedAt: Int64 = 0
    public var lastSeenAt: Int64?
    public var approvedAt: Int64?
    public var revokedAt: Int64?
    public var daemonVersion: String?
    public var packageVersion: String?
    public var browserVersion: String?
    public var protocolMajor: Int?
    public var protocolMinor: Int?
    public var features: [String] = []
    public var compatible = true
    public var compatibilityError: String?
    /// Connected through the legacy compatibility bridge.
    public var legacyProtocol = false
    /// Relay's own answer, when it computed one.
    public var updateAvailable: Bool?

    public init(id: String, name: String, status: RelayAdminDeviceStatus) {
        self.id = id
        self.name = name
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = c.lenientText(.name) ?? id
        status = c.lenient(.status, .unrecognized(""))
        online = c.lenient(.online, false)
        createdAt = c.lenient(.createdAt, 0)
        updatedAt = c.lenient(.updatedAt, 0)
        lastSeenAt = c.lenient(.lastSeenAt)
        approvedAt = c.lenient(.approvedAt)
        revokedAt = c.lenient(.revokedAt)
        daemonVersion = c.lenientText(.daemonVersion)
        packageVersion = c.lenientText(.packageVersion)
        browserVersion = c.lenientText(.browserVersion)
        protocolMajor = c.lenient(.protocolMajor)
        protocolMinor = c.lenient(.protocolMinor)
        features = c.lenient(.features, [])
        compatible = c.lenient(.compatible, true)
        compatibilityError = c.lenientText(.compatibilityError)
        legacyProtocol = c.lenient(.legacyProtocol, false)
        updateAvailable = c.lenient(.updateAvailable)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, status, online, features, compatible
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastSeenAt = "last_seen_at"
        case approvedAt = "approved_at"
        case revokedAt = "revoked_at"
        case daemonVersion = "daemon_version"
        case packageVersion = "package_version"
        case browserVersion = "browser_version"
        case protocolMajor = "protocol_major"
        case protocolMinor = "protocol_minor"
        case compatibilityError = "compatibility_error"
        case legacyProtocol = "legacy_protocol"
        case updateAvailable = "update_available"
    }

    public func supports(_ feature: String) -> Bool { features.contains(feature) }
}

public struct RelayAdminDeviceUpdateJob: Decodable, Equatable, Sendable {
    public var accepted: Bool
    public var jobID: String

    public init(accepted: Bool, jobID: String) {
        self.accepted = accepted
        self.jobID = jobID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accepted = c.lenient(.accepted, true)
        jobID = c.lenient(.jobID, "")
    }

    private enum CodingKeys: String, CodingKey {
        case accepted
        case jobID = "job_id"
    }
}

/// Live facts read from the device through the relay (`/v1/deviceinfo`).
public struct RelayAdminDeviceInfo: Decodable, Equatable, Sendable {
    public var name: String?
    public var model: String?
    public var modelID: String?
    public var iOSVersion: String?
    public var build: String?
    public var battery: String?
    public var batteryState: String?
    /// 0...1.
    public var brightness: Double?
    public var cpu: String?
    public var memory: String?
    public var storage: String?
    public var uptime: String?
    public var udid: String?
    public var serial: String?
    public var imei: String?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.lenientText(.name)
        model = c.lenientText(.model)
        modelID = c.lenientText(.modelID)
        iOSVersion = c.lenientText(.iOSVersion)
        build = c.lenientText(.build)
        battery = c.lenientText(.battery)
        batteryState = c.lenientText(.batteryState)
        brightness = c.lenient(.brightness)
        cpu = c.lenientText(.cpu)
        memory = c.lenientText(.memory)
        storage = c.lenientText(.storage)
        uptime = c.lenientText(.uptime)
        udid = c.lenientText(.udid)
        serial = c.lenientText(.serial)
        imei = c.lenientText(.imei)
    }

    private enum CodingKeys: String, CodingKey {
        case name, model, build, battery, brightness, cpu, memory, storage, uptime, udid, serial, imei
        case modelID = "model_id"
        case iOSVersion = "ios"
        case batteryState = "battery_state"
    }
}

/// Grouped diagnostics from the device (`/v1/diagnostics`). Rendered as
/// reported, so new device data needs no app change.
public struct RelayAdminDiagnostics: Decodable, Equatable, Sendable {
    public struct Field: Decodable, Equatable, Sendable {
        public var label: String
        public var value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = try c.decode(String.self, forKey: .label)
            if let text = try? c.decode(String.self, forKey: .value) {
                value = text
            } else if let number = try? c.decode(Double.self, forKey: .value) {
                value = number.rounded() == number && abs(number) < 1e15 ? String(Int64(number)) : String(number)
            } else if let flag = try? c.decode(Bool.self, forKey: .value) {
                value = flag ? "Yes" : "No"
            } else {
                value = ""
            }
        }

        private enum CodingKeys: String, CodingKey { case label, value }
    }

    public struct Category: Decodable, Equatable, Sendable {
        public var title: String
        public var fields: [Field]

        public init(title: String, fields: [Field]) {
            self.title = title
            self.fields = fields
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try c.decode(String.self, forKey: .title)
            fields = c.lenientList(.fields)
        }

        private enum CodingKeys: String, CodingKey { case title, fields }
    }

    public var categories: [Category]

    public init(categories: [Category]) {
        self.categories = categories
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categories = c.lenientList(.categories)
    }

    private enum CodingKeys: String, CodingKey { case categories }
}

/// Whether the device accepts direct LAN connections (`/v1/local_access`).
public struct RelayAdminLocalAccess: Decodable, Equatable, Sendable {
    public enum Mode: RelayAdminValue {
        case lan
        case relayOnly
        case unrecognized(String)

        public init(rawValue: String) {
            switch rawValue {
            case "lan": self = .lan
            case "relay-only": self = .relayOnly
            default: self = .unrecognized(rawValue)
            }
        }

        public var rawValue: String {
            switch self {
            case .lan: "lan"
            case .relayOnly: "relay-only"
            case let .unrecognized(value): value
            }
        }
    }

    public var enabled: Bool
    public var mode: Mode
    public var listen: String?
    /// The device is restarting its listener after a change.
    public var restarting = false

    public init(enabled: Bool, mode: Mode? = nil) {
        self.enabled = enabled
        self.mode = mode ?? (enabled ? .lan : .relayOnly)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        mode = c.lenient(.mode, enabled ? .lan : .relayOnly)
        listen = c.lenientText(.listen)
        restarting = c.lenient(.restarting, false)
    }

    private enum CodingKeys: String, CodingKey { case enabled, mode, listen, restarting }
}

/// The device's own transactional update status (`/v1/update_status`).
public struct RelayAdminDeviceUpdateStatus: Decodable, Equatable, Sendable {
    public var jobID: String?
    /// Raw phase (`idle`, `downloading`, `verifying`, ...); the app humanizes it.
    public var phase: String
    public var message: String?
    public var fromVersion: String?
    public var toVersion: String?
    public var terminal = false
    public var updatedAt: Int64?

    public init(phase: String) {
        self.phase = phase
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobID = c.lenientText(.jobID)
        phase = c.lenient(.phase, "idle")
        message = c.lenientText(.message)
        fromVersion = c.lenientText(.fromVersion)
        toVersion = c.lenientText(.toVersion)
        terminal = c.lenient(.terminal, false)
        updatedAt = c.lenient(.updatedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case jobID = "job_id"
        case phase, message, terminal
        case fromVersion = "from_version"
        case toVersion = "to_version"
        case updatedAt = "updated_at"
    }

    public var isIdle: Bool { phase == "idle" }
}

// MARK: - Enrollment

public enum RelayAdminEnrollmentStatus: RelayAdminValue {
    case active, used, expired, revoked
    case unrecognized(String)

    public init(rawValue: String) {
        switch rawValue {
        case "active": self = .active
        case "used": self = .used
        case "expired": self = .expired
        case "revoked": self = .revoked
        default: self = .unrecognized(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .active: "active"
        case .used: "used"
        case .expired: "expired"
        case .revoked: "revoked"
        case let .unrecognized(value): value
        }
    }
}

public struct RelayAdminEnrollment: Decodable, Equatable, Identifiable, Sendable {
    /// Expiry the relay stores for tokens created with "Never" (2100-01-01).
    public static let neverExpiresThreshold: Int64 = 4_000_000_000

    public var id: String
    public var label: String = ""
    public var status: RelayAdminEnrollmentStatus
    public var createdAt: Int64 = 0
    public var expiresAt: Int64 = 0
    public var usedAt: Int64?
    public var revokedAt: Int64?

    public init(id: String, status: RelayAdminEnrollmentStatus) {
        self.id = id
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = c.lenient(.label, "")
        status = c.lenient(.status, .unrecognized(""))
        createdAt = c.lenient(.createdAt, 0)
        expiresAt = c.lenient(.expiresAt, 0)
        usedAt = c.lenient(.usedAt)
        revokedAt = c.lenient(.revokedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, status
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case usedAt = "used_at"
        case revokedAt = "revoked_at"
    }

    public var neverExpires: Bool { expiresAt >= Self.neverExpiresThreshold }
    public var isActive: Bool { status == .active }
}

/// A freshly created enrollment token. Returned once; never log or persist it.
public struct RelayAdminCreatedEnrollment: Decodable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var token: String
    /// Device WebSocket URL the package embeds.
    public var relayURL: String
    public var expiresAt: Date?

    public init(token: String, relayURL: String, expiresAt: Date?) {
        self.token = token
        self.relayURL = relayURL
        self.expiresAt = expiresAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decode(String.self, forKey: .token)
        relayURL = c.lenient(.relayURL, "")
        expiresAt = c.lenientText(.expiresAt).flatMap(RelayAdminTime.date(rfc3339:))
    }

    private enum CodingKeys: String, CodingKey {
        case token
        case relayURL = "relay_url"
        case expiresAt = "expires_at"
    }

    public var neverExpires: Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSince1970 >= Double(RelayAdminEnrollment.neverExpiresThreshold)
    }

    /// The two lines a manual install writes to `relay.env`.
    public var relayEnvironment: String { "RELAY_URL=\(relayURL)\nENROLL_TOKEN=\(token)" }

    public var description: String { "RelayAdminCreatedEnrollment(redacted)" }
    public var debugDescription: String { description }
}

public struct RelayAdminClearResult: Decodable, Equatable, Sendable {
    public var deleted: Int

    public init(deleted: Int) {
        self.deleted = deleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deleted = c.lenient(.deleted, 0)
    }

    private enum CodingKeys: String, CodingKey { case deleted }
}

/// A device package streamed to disk. The file belongs to the caller.
public struct RelayAdminDevicePackage: Equatable, Sendable {
    public var fileURL: URL
    /// Sanitized name from `Content-Disposition`, safe to show and share.
    public var filename: String
    public var byteCount: Int64

    public init(fileURL: URL, filename: String, byteCount: Int64) {
        self.fileURL = fileURL
        self.filename = filename
        self.byteCount = byteCount
    }
}

// MARK: - Controllers

public enum RelayAdminControllerStatus: RelayAdminValue {
    case active, revoked
    case unrecognized(String)

    public init(rawValue: String) {
        switch rawValue {
        case "active": self = .active
        case "revoked": self = .revoked
        default: self = .unrecognized(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .active: "active"
        case .revoked: "revoked"
        case let .unrecognized(value): value
        }
    }
}

public enum RelayAdminPresence: RelayAdminValue {
    case online, offline
    /// The controller predates heartbeats.
    case unknown
    case unrecognized(String)

    public init(rawValue: String) {
        switch rawValue {
        case "online": self = .online
        case "offline": self = .offline
        case "unknown": self = .unknown
        default: self = .unrecognized(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .online: "online"
        case .offline: "offline"
        case .unknown: "unknown"
        case let .unrecognized(value): value
        }
    }
}

/// Static facts a controller reported about itself (see `ControllerClientProfile`).
public struct RelayAdminControllerClient: Decodable, Equatable, Sendable {
    public var schemaVersion: Int64?
    public var protocolMajor: Int64?
    public var protocolMinor: Int64?
    public var buildRevision: String?
    public var installChannel: String?
    public var capabilities: [String] = []
    public var model: String?
    public var modelName: String?
    /// `phone` or `pad`.
    public var idiom: String?
    public var systemName: String?
    public var systemVersion: String?
    public var osBuild: String?
    public var appVersion: String?
    public var appBuild: String?
    public var bundleID: String?
    public var deviceName: String?
    public var locale: String?
    public var language: String?
    public var timezone: String?
    public var screen: String?
    public var cpuCount: Int64?
    public var memoryBytes: Int64?
    public var diskBytes: Int64?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.lenient(.schemaVersion)
        protocolMajor = c.lenient(.protocolMajor)
        protocolMinor = c.lenient(.protocolMinor)
        buildRevision = c.lenientText(.buildRevision)
        installChannel = c.lenientText(.installChannel)
        capabilities = c.lenient(.capabilities, [])
        model = c.lenientText(.model)
        modelName = c.lenientText(.modelName)
        idiom = c.lenientText(.idiom)
        systemName = c.lenientText(.systemName)
        systemVersion = c.lenientText(.systemVersion)
        osBuild = c.lenientText(.osBuild)
        appVersion = c.lenientText(.appVersion)
        appBuild = c.lenientText(.appBuild)
        bundleID = c.lenientText(.bundleID)
        deviceName = c.lenientText(.deviceName)
        locale = c.lenientText(.locale)
        language = c.lenientText(.language)
        timezone = c.lenientText(.timezone)
        screen = c.lenientText(.screen)
        cpuCount = c.lenient(.cpuCount)
        memoryBytes = c.lenient(.memoryBytes)
        diskBytes = c.lenient(.diskBytes)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case protocolMajor = "protocol_major"
        case protocolMinor = "protocol_minor"
        case buildRevision = "build_revision"
        case installChannel = "install_channel"
        case capabilities, model, idiom, locale, language, timezone, screen
        case modelName = "model_name"
        case systemName = "system_name"
        case systemVersion = "system_version"
        case osBuild = "os_build"
        case appVersion = "app_version"
        case appBuild = "app_build"
        case bundleID = "bundle_id"
        case deviceName = "device_name"
        case cpuCount = "cpu_count"
        case memoryBytes = "memory_bytes"
        case diskBytes = "disk_bytes"
    }
}

public struct RelayAdminController: Decodable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// `ios`, `android`, or a platform a newer relay adds.
    public var platform: String = ""
    public var status: RelayAdminControllerStatus
    public var scopes: [ControllerScope] = []
    public var unrecognizedScopes: [String] = []
    /// Compare-and-swap token for permission edits; absent on old relays.
    public var authorizationRevision: Int64?
    public var createdAt: Int64 = 0
    public var lastSeenAt: Int64?
    public var revokedAt: Int64?
    public var presence: RelayAdminPresence?
    public var heartbeatAt: Int64?
    public var openSessions = 0
    public var keyFingerprint: String?
    public var pairedIP: String?
    public var lastIP: String?
    public var userAgent: String?
    public var client: RelayAdminControllerClient?
    public var clientUpdatedAt: Int64?
    public var telemetry: ControllerTelemetry?
    public var telemetryUpdatedAt: Int64?

    public init(id: String, name: String, status: RelayAdminControllerStatus) {
        self.id = id
        self.name = name
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = c.lenientText(.name) ?? id
        platform = c.lenient(.platform, "")
        status = c.lenient(.status, .unrecognized(""))
        let scopes = ControllerScopeList(raw: c.lenient(.scopes, []))
        self.scopes = scopes.known
        unrecognizedScopes = scopes.unrecognized
        authorizationRevision = c.lenient(.authorizationRevision)
        createdAt = c.lenient(.createdAt, 0)
        lastSeenAt = c.lenient(.lastSeenAt)
        revokedAt = c.lenient(.revokedAt)
        presence = c.lenient(.presence)
        heartbeatAt = c.lenient(.heartbeatAt)
        openSessions = c.lenient(.openSessions, 0)
        keyFingerprint = c.lenientText(.keyFingerprint)
        pairedIP = c.lenientText(.pairedIP)
        lastIP = c.lenientText(.lastIP)
        userAgent = c.lenientText(.userAgent)
        client = c.lenient(.client)
        clientUpdatedAt = c.lenient(.clientUpdatedAt)
        telemetry = c.lenient(.telemetry)
        telemetryUpdatedAt = c.lenient(.telemetryUpdatedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, platform, status, scopes, presence, client, telemetry
        case authorizationRevision = "authorization_revision"
        case createdAt = "created_at"
        case lastSeenAt = "last_seen_at"
        case revokedAt = "revoked_at"
        case heartbeatAt = "heartbeat_at"
        case openSessions = "open_sessions"
        case keyFingerprint = "key_fingerprint"
        case pairedIP = "paired_ip"
        case lastIP = "last_ip"
        case userAgent = "user_agent"
        case clientUpdatedAt = "client_updated_at"
        case telemetryUpdatedAt = "telemetry_updated_at"
    }

    public var isActive: Bool { status == .active }
    public var hasRelayAdmin: Bool { scopes.contains(.relayAdmin) }
}

public struct RelayAdminControllerRename: Decodable, Equatable, Sendable {
    public var name: String

    public init(name: String) {
        self.name = name
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.lenient(.name, "")
    }

    private enum CodingKeys: String, CodingKey { case name }
}

public struct RelayAdminControllerPermissions: Decodable, Equatable, Sendable {
    public var scopes: [ControllerScope]
    public var unrecognizedScopes: [String] = []
    public var authorizationRevision: Int64
    public var changed: Bool
    /// Whether every device confirmed it closed the controller's previous
    /// sessions. Nil from relays that do not report it.
    public var disconnectConfirmed: Bool?

    public init(scopes: [ControllerScope], authorizationRevision: Int64, changed: Bool, disconnectConfirmed: Bool? = nil) {
        self.scopes = scopes
        self.authorizationRevision = authorizationRevision
        self.changed = changed
        self.disconnectConfirmed = disconnectConfirmed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let scopes = ControllerScopeList(raw: c.lenient(.scopes, []))
        self.scopes = scopes.known
        unrecognizedScopes = scopes.unrecognized
        authorizationRevision = c.lenient(.authorizationRevision, 0)
        changed = c.lenient(.changed, true)
        disconnectConfirmed = c.lenient(.disconnectConfirmed)
    }

    private enum CodingKeys: String, CodingKey {
        case scopes, changed
        case authorizationRevision = "authorization_revision"
        case disconnectConfirmed = "disconnect_confirmed"
    }
}

/// Revoking a controller closes its sessions. When a device has not confirmed
/// the disconnect, access is still blocked at the relay and the device lease
/// ends the session within 20 seconds.
public struct RelayAdminControllerRevocation: Decodable, Equatable, Sendable {
    /// Nil from relays that do not report it.
    public var disconnectConfirmed: Bool?

    public init(disconnectConfirmed: Bool?) {
        self.disconnectConfirmed = disconnectConfirmed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        disconnectConfirmed = c.lenient(.disconnectConfirmed)
    }

    private enum CodingKeys: String, CodingKey {
        case disconnectConfirmed = "disconnect_confirmed"
    }
}

// MARK: - Guest access

public enum RelayAdminGuestStatus: RelayAdminValue {
    case invited, active, expired, ended, revoked
    case unrecognized(String)

    public init(rawValue: String) {
        switch rawValue {
        case "invited": self = .invited
        case "active": self = .active
        case "expired": self = .expired
        case "ended": self = .ended
        case "revoked": self = .revoked
        default: self = .unrecognized(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .invited: "invited"
        case .active: "active"
        case .expired: "expired"
        case .ended: "ended"
        case .revoked: "revoked"
        case let .unrecognized(value): value
        }
    }

    /// Still usable: an unclaimed invitation or a claimed grant.
    public var isLive: Bool { self == .invited || self == .active }
}

public struct RelayAdminGuestGrant: Decodable, Equatable, Identifiable, Sendable {
    public var id: String
    public var deviceID: String = ""
    public var deviceName: String = ""
    public var label: String = ""
    /// Guest permission ids (protocol/guest-permissions.json), kept raw.
    public var permissions: [String] = []
    public var authorizationRevision: Int64 = 0
    public var expiresAt: Int64 = 0
    public var createdAt: Int64 = 0
    public var claimDeadline: Int64 = 0
    public var status: RelayAdminGuestStatus
    public var connections = 0
    public var allowDirect = false

    public init(id: String, status: RelayAdminGuestStatus) {
        self.id = id
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        deviceID = c.lenient(.deviceID, "")
        deviceName = c.lenient(.deviceName, "")
        label = c.lenient(.label, "")
        permissions = c.lenient(.permissions, [])
        authorizationRevision = c.lenient(.authorizationRevision, 0)
        expiresAt = c.lenient(.expiresAt, 0)
        createdAt = c.lenient(.createdAt, 0)
        claimDeadline = c.lenient(.claimDeadline, 0)
        status = c.lenient(.status, .unrecognized(""))
        connections = c.lenient(.connections, 0)
        allowDirect = c.lenient(.allowDirect, false)
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, permissions, status, connections
        case deviceID = "device_id"
        case deviceName = "device_name"
        case authorizationRevision = "authorization_revision"
        case expiresAt = "expires_at"
        case createdAt = "created_at"
        case claimDeadline = "claim_deadline"
        case allowDirect = "allow_direct"
    }
}

/// A one-time guest link. Returned once; never log or persist it.
public struct RelayAdminGuestInvitation: Decodable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var id: String
    public var invitationURL: String
    public var expiresAt: Int64 = 0
    public var claimDeadline: Int64 = 0

    public init(id: String, invitationURL: String, expiresAt: Int64, claimDeadline: Int64) {
        self.id = id
        self.invitationURL = invitationURL
        self.expiresAt = expiresAt
        self.claimDeadline = claimDeadline
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        invitationURL = try c.decode(String.self, forKey: .invitationURL)
        expiresAt = c.lenient(.expiresAt, 0)
        claimDeadline = c.lenient(.claimDeadline, 0)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case invitationURL = "invitation_url"
        case expiresAt = "expires_at"
        case claimDeadline = "claim_deadline"
    }

    public var description: String { "RelayAdminGuestInvitation(\(id), redacted)" }
    public var debugDescription: String { description }
}

/// Revoking or changing guest access closes its connections. When the device
/// cannot confirm the disconnect, access is still blocked and its lease
/// expires within 20 seconds.
public struct RelayAdminGuestDisconnect: Decodable, Equatable, Sendable {
    public var disconnectConfirmed: Bool
    /// Permission updates only: false when the set was unchanged.
    public var changed: Bool?
    public var authorizationRevision: Int64?

    public init(disconnectConfirmed: Bool, changed: Bool? = nil, authorizationRevision: Int64? = nil) {
        self.disconnectConfirmed = disconnectConfirmed
        self.changed = changed
        self.authorizationRevision = authorizationRevision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        disconnectConfirmed = c.lenient(.disconnectConfirmed, false)
        changed = c.lenient(.changed)
        authorizationRevision = c.lenient(.authorizationRevision)
    }

    private enum CodingKeys: String, CodingKey {
        case changed
        case disconnectConfirmed = "disconnect_confirmed"
        case authorizationRevision = "authorization_revision"
    }
}

// MARK: - Time

enum RelayAdminTime {
    /// Strict zero-allocation RFC 3339 parser for `YYYY-MM-DD[T|t]HH:MM:SS(.frac)?(Z|z|[+-]HH:MM)`.
    /// Uses Howard Hinnant's proleptic Gregorian civil-to-days formula.
    static func date(rfc3339 value: String) -> Date? {
        var copy = value
        return copy.withUTF8 { utf8 in
            let len = utf8.count
            // Minimum valid RFC 3339: "2026-12-18T10:30:00Z" (20 bytes)
            guard len >= 20 else { return nil }

            @inline(__always)
            func digit(_ index: Int) -> Int? {
                let b = utf8[index]
                guard b >= 0x30, b <= 0x39 else { return nil }
                return Int(b &- 0x30)
            }

            @inline(__always)
            func twoDigits(_ index: Int) -> Int? {
                guard let a = digit(index), let b = digit(index &+ 1) else { return nil }
                return a &* 10 &+ b
            }

            guard utf8[4] == 0x2D, utf8[7] == 0x2D, // '-'
                  utf8[10] == 0x54 || utf8[10] == 0x74, // 'T' or 't'
                  utf8[13] == 0x3A, utf8[16] == 0x3A, // ':'
                  let y0 = twoDigits(0), let y1 = twoDigits(2),
                  let month = twoDigits(5), let day = twoDigits(8),
                  let hour = twoDigits(11), let minute = twoDigits(14),
                  let second = twoDigits(17) else {
                return nil
            }
            let year = y0 &* 100 &+ y1
            guard (1...12).contains(month), (0...23).contains(hour),
                  (0...59).contains(minute), (0...59).contains(second) else {
                return nil
            }
            let maxDay: Int
            switch month {
            case 2:
                let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
                maxDay = isLeap ? 29 : 28
            case 4, 6, 9, 11:
                maxDay = 30
            default:
                maxDay = 31
            }
            guard day >= 1, day <= maxDay else { return nil }

            var idx = 19
            var fraction: Double = 0
            if idx < len, utf8[idx] == 0x2E { // '.'
                idx &+= 1
                guard idx < len, digit(idx) != nil else { return nil }
                var fracInt: UInt64 = 0
                var scale: Double = 1
                var fracDigits = 0
                while idx < len, let d = digit(idx) {
                    if fracDigits < 9 {
                        fracInt = fracInt &* 10 &+ UInt64(d)
                        scale *= 10
                        fracDigits &+= 1
                    }
                    idx &+= 1
                }
                fraction = Double(fracInt) / scale
            }

            guard idx < len else { return nil }
            let tzByte = utf8[idx]
            let offsetSeconds: Int64
            if tzByte == 0x5A || tzByte == 0x7A { // 'Z' or 'z'
                guard idx &+ 1 == len else { return nil }
                offsetSeconds = 0
            } else if tzByte == 0x2B || tzByte == 0x2D { // '+' or '-'
                guard idx &+ 6 == len, utf8[idx &+ 3] == 0x3A,
                      let tzHour = twoDigits(idx &+ 1), let tzMin = twoDigits(idx &+ 4),
                      (0...23).contains(tzHour), (0...59).contains(tzMin) else {
                    return nil
                }
                let mag = Int64(tzHour &* 3600 &+ tzMin &* 60)
                offsetSeconds = tzByte == 0x2B ? mag : -mag
            } else {
                return nil
            }

            let y = Int64(month <= 2 ? year &- 1 : year)
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let mAdj = Int64(month + (month > 2 ? -3 : 9))
            let doy = (153 * mAdj + 2) / 5 + Int64(day) - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = era * 146097 + doe - 719468
            let epochSeconds = days * 86400 + Int64(hour &* 3600 &+ minute &* 60 &+ second) - offsetSeconds
            return Date(timeIntervalSince1970: Double(epochSeconds) + fraction)
        }
    }
}
