import Foundation
import RctlProtocol

public enum ControllerScope: String, Codable, CaseIterable, Hashable, Sendable {
    case screenView = "screen.view"
    case deviceControl = "device.control"
    case audioListen = "audio.listen"
    case microphoneTalk = "microphone.talk"
    case camera
    case filesRead = "files.read"
    case filesWrite = "files.write"
    case terminal
    case systemDestructive = "system.destructive"
    case deviceUpdate = "device.update"
    /// Relay authority, never part of a preset and never forwarded to devices.
    /// Only a password-authenticated browser admin can grant or remove it.
    case relayAdmin = "relay.admin"

    /// Scopes a device session can use, in the relay admin's display order.
    public static let deviceScopes: [ControllerScope] = [
        .screenView, .deviceControl, .audioListen, .microphoneTalk, .camera,
        .filesRead, .filesWrite, .terminal, .deviceUpdate, .systemDestructive,
    ]

    public var isDeviceScope: Bool { self != .relayAdmin }
}

/// A scope list as the relay sends it, split into scopes this build knows and
/// the raw strings it does not. A newer relay may add scopes; ignoring them
/// instead of failing keeps `/me`, claims and saved profiles working.
struct ControllerScopeList: Equatable, Sendable {
    var known: [ControllerScope]
    var unrecognized: [String]
    /// Every reported string, in relay order, including duplicates.
    var raw: [String]

    init(raw: [String]) {
        self.raw = raw
        var known: [ControllerScope] = []
        known.reserveCapacity(min(raw.count, ControllerScope.allCases.count))
        var seenKnown: UInt16 = 0
        var unrecognized: [String] = []
        var seenUnrecognized: Set<String>?
        for value in raw {
            if let scope = ControllerScope(rawValue: value) {
                let bit = Self.scopeBit(scope)
                if seenKnown & bit == 0 {
                    seenKnown |= bit
                    known.append(scope)
                }
            } else {
                if seenUnrecognized == nil {
                    seenUnrecognized = [value]
                    unrecognized.append(value)
                } else if seenUnrecognized!.insert(value).inserted {
                    unrecognized.append(value)
                }
            }
        }
        self.known = known
        self.unrecognized = unrecognized
    }

    private static func scopeBit(_ scope: ControllerScope) -> UInt16 {
        switch scope {
        case .screenView: 1 << 0
        case .deviceControl: 1 << 1
        case .audioListen: 1 << 2
        case .microphoneTalk: 1 << 3
        case .camera: 1 << 4
        case .filesRead: 1 << 5
        case .filesWrite: 1 << 6
        case .terminal: 1 << 7
        case .systemDestructive: 1 << 8
        case .deviceUpdate: 1 << 9
        case .relayAdmin: 1 << 10
        }
    }

    /// Relay invariants: at least one scope, no duplicates, bounded strings.
    /// Unknown scopes are acceptable; malformed ones are not.
    var isValid: Bool {
        Self.isValidRaw(raw)
    }

    static func isValidRaw(_ raw: [String]) -> Bool {
        guard !raw.isEmpty, raw.count <= Self.maximumCount else { return false }
        var seen = Set<String>(minimumCapacity: raw.count)
        for value in raw {
            guard !value.isEmpty, value.utf8.count <= 64,
                  value.utf8.allSatisfy(\.isScopeByte),
                  seen.insert(value).inserted else {
                return false
            }
        }
        return true
    }

    static let maximumCount = 64
}

/// A one-time pairing code. `secret` claims a controller identity, so the
/// value describes itself without it: logs, `print`, `dump` and debugger
/// summaries show only that it is redacted.
public struct ControllerPairingPayload: Codable, Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable {
    public let version: Int
    public let origin: String
    public let pairingID: String
    public let secret: String
    public let expiresAt: Int64
    public let protocolMajor: Int
    public let relayID: String

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case origin
        case pairingID = "pairing_id"
        case secret
        case expiresAt = "expires_at"
        case protocolMajor = "protocol_major"
        case relayID = "relay_id"
    }

    public var description: String { "ControllerPairingPayload(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public func validated(now: Date = Date(), allowInsecureLoopback: Bool = false) throws -> Self {
        guard version == 1 else { throw ControllerClientError.unsupportedPairingVersion(version) }
        guard protocolMajor == WireProtocolVersion.current.major else {
            throw ControllerClientError.incompatibleProtocol(
                local: WireProtocolVersion.current.major,
                remote: protocolMajor
            )
        }
        guard expiresAt > Int64(now.timeIntervalSince1970) else {
            throw ControllerClientError.expiredPairing
        }
        guard pairingID.hasPrefix("pair_"), pairingID.utf8.count <= 64,
              pairingID.utf8.allSatisfy({ $0.isBase64URLByte }),
              secret.utf8.count >= 32, secret.utf8.count <= 256,
              secret.utf8.allSatisfy({ $0.isBase64URLByte }),
              relayID.utf8.count >= 32, relayID.utf8.count <= 128,
              relayID.utf8.allSatisfy({ $0.isBase64URLByte }),
              expiresAt <= Int64(now.addingTimeInterval(15 * 60).timeIntervalSince1970) else {
            throw ControllerClientError.invalidPairing
        }
        _ = try validatedOrigin(allowInsecureLoopback: allowInsecureLoopback)
        return self
    }

    public func validatedOrigin(allowInsecureLoopback: Bool = false) throws -> URL {
        guard let components = URLComponents(string: origin),
              components.host != nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let url = components.url else {
            throw ControllerClientError.invalidRelayOrigin
        }
        if components.scheme == "https" { return url }
        let loopback = components.host == "127.0.0.1" || components.host == "localhost" || components.host == "::1"
        guard allowInsecureLoopback, components.scheme == "http", loopback else {
            throw ControllerClientError.insecureRelayOrigin
        }
        return url
    }
}

extension UInt8 {
    var isBase64URLByte: Bool {
        (48...57).contains(self) || (65...90).contains(self) ||
            (97...122).contains(self) || self == 45 || self == 95
    }

    /// Lowercase scope tokens such as `screen.view` or `relay.admin`.
    var isScopeByte: Bool {
        (48...57).contains(self) || (97...122).contains(self) || self == 46 || self == 95 || self == 45
    }
}

public struct PairedController: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let platform: String
    /// Scopes this build understands, in relay order.
    public let scopes: [ControllerScope]
    /// Scope strings from a newer relay that this build does not know. Kept so
    /// a saved profile round-trips, never interpreted.
    public let unrecognizedScopes: [String]
    public let authorizationRevision: Int64?
    /// What the relay reported, for validation only (not persisted separately).
    private let reportedScopes: [String]

    private enum CodingKeys: String, CodingKey {
        case id, name, platform, scopes
        case authorizationRevision = "authorization_revision"
    }

    public init(id: String, name: String, platform: String, scopes: [ControllerScope],
                unrecognizedScopes: [String] = [], authorizationRevision: Int64? = nil) {
        self.id = id
        self.name = name
        self.platform = platform
        self.scopes = scopes
        self.unrecognizedScopes = unrecognizedScopes
        self.authorizationRevision = authorizationRevision
        reportedScopes = scopes.map(\.rawValue) + unrecognizedScopes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        platform = try container.decode(String.self, forKey: .platform)
        let list = ControllerScopeList(raw: try container.decode([String].self, forKey: .scopes))
        scopes = list.known
        unrecognizedScopes = list.unrecognized
        reportedScopes = list.raw
        authorizationRevision = try container.decodeIfPresent(Int64.self, forKey: .authorizationRevision)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(platform, forKey: .platform)
        try container.encode(scopes.map(\.rawValue) + unrecognizedScopes, forKey: .scopes)
        try container.encodeIfPresent(authorizationRevision, forKey: .authorizationRevision)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.platform == rhs.platform &&
            lhs.scopes == rhs.scopes && lhs.unrecognizedScopes == rhs.unrecognizedScopes &&
            lhs.authorizationRevision == rhs.authorizationRevision
    }

    func validated() throws -> Self {
        if let authorizationRevision, !(1...9_007_199_254_740_991).contains(authorizationRevision) {
            throw ControllerClientError.invalidResponse
        }
        guard id.hasPrefix("ctl_"), id.utf8.count <= 64,
              id.utf8.allSatisfy({ $0.isBase64URLByte }),
              !name.isEmpty, name.unicodeScalars.count <= 80,
              platform == "ios",
              ControllerScopeList.isValidRaw(reportedScopes) else {
            throw ControllerClientError.invalidResponse
        }
        return self
    }
}

public struct ControllerTokenPair: Codable, Equatable, Sendable {
    public let accessToken: String
    public let accessExpiresAt: Int64
    public let refreshToken: String
    public let refreshExpiresAt: Int64

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case accessExpiresAt = "access_expires_at"
        case refreshToken = "refresh_token"
        case refreshExpiresAt = "refresh_expires_at"
    }

    func validated(now: Date = Date()) throws -> Self {
        let oldestAcceptedExpiry = Int64(now.timeIntervalSince1970) - 90
        guard validControllerToken(accessToken, prefix: "cat_") != nil,
              validControllerToken(refreshToken, prefix: "crt_") != nil,
              accessExpiresAt > oldestAcceptedExpiry,
              refreshExpiresAt > accessExpiresAt else {
            throw ControllerClientError.invalidResponse
        }
        return self
    }
}

public struct ControllerClaimResult: Codable, Equatable, Sendable {
    public let relayID: String
    public let controller: PairedController
    public let tokens: ControllerTokenPair

    private enum CodingKeys: String, CodingKey {
        case relayID = "relay_id"
        case controller, tokens
    }
}

public struct ControllerRefreshCredential: Codable, Equatable, Sendable {
    public let origin: String
    public let relayID: String
    public let controller: PairedController
    public let refreshToken: String
    public let refreshExpiresAt: Int64

    public init(
        pairing: ControllerPairingPayload,
        claim: ControllerClaimResult
    ) {
        origin = pairing.origin
        relayID = pairing.relayID
        controller = claim.controller
        refreshToken = claim.tokens.refreshToken
        refreshExpiresAt = claim.tokens.refreshExpiresAt
    }

    public init(
        origin: String,
        relayID: String,
        controller: PairedController,
        refreshToken: String,
        refreshExpiresAt: Int64
    ) {
        self.origin = origin
        self.relayID = relayID
        self.controller = controller
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
    }
}

public enum ControllerClientError: Error, Equatable, Sendable {
    case relayIdentityMismatch
    case invalidPairing
    case unsupportedPairingVersion(Int)
    case incompatibleProtocol(local: Int, remote: Int)
    case expiredPairing
    case invalidRelayOrigin
    case insecureRelayOrigin
    case invalidControllerName
    case invalidToken
    case invalidResponse
    case responseTooLarge
    case http(status: Int, code: String)
    case keyUnavailable
    case corruptCredential
    case keychain(operation: String, status: Int32)
}

func validControllerToken(_ token: String, prefix: String? = nil) -> String? {
    guard token.utf8.count <= 256,
          let separator = token.firstIndex(of: "."),
          separator != token.startIndex,
          token.index(after: separator) != token.endIndex else {
        return nil
    }
    let id = token[..<separator]
    let secret = token[token.index(after: separator)...]
    guard id.utf8.allSatisfy({ $0.isBase64URLByte }),
          secret.utf8.allSatisfy({ $0.isBase64URLByte }),
          prefix.map({ id.hasPrefix($0) }) ?? true else {
        return nil
    }
    return String(id)
}
