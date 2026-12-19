import Foundation

/// What a signed controller request needs. Built by the app for each attempt,
/// so a refreshed access token produces a new value.
public struct ControllerRequestCredentials: Sendable {
    public let origin: String
    public let accessToken: String
    public let signingKey: ControllerSigningKey
    public let allowInsecureLoopback: Bool

    public init(origin: String, accessToken: String, signingKey: ControllerSigningKey, allowInsecureLoopback: Bool = false) {
        self.origin = origin
        self.accessToken = accessToken
        self.signingKey = signingKey
        self.allowInsecureLoopback = allowInsecureLoopback
    }
}

/// Native relay administration (protocol/controller-admin-v1.md). Every call
/// is a signed controller request under `/api/controller/admin`; the relay
/// checks `relay.admin` on each one. Errors surface as
/// `ControllerClientError.http(status:code:)` with the relay's error code.
///
/// Secrets returned once (pairing payloads, enrollment tokens, invitation
/// URLs, packages) are handed to the caller and never logged here.
public struct RelayAdminClient: Sendable {
    static let pathPrefix = "/api/controller/admin"
    /// Admin JSON responses (audit pages, long device lists).
    static let responseLimit = 4 << 20
    static let packageLimit = 256 << 20
    static let packageDeadline: TimeInterval = 180
    static let fallbackPackageName = "rctl-device.deb"
    public static let auditPageLimit = 1...500

    private let api: ControllerAPIClient
    private let credentials: ControllerRequestCredentials

    public init(api: ControllerAPIClient, credentials: ControllerRequestCredentials) {
        self.api = api
        self.credentials = credentials
    }

    // MARK: Relay

    public func status() async throws -> RelayAdminStatus {
        try await get("status")
    }

    public func hostUpdates() async throws -> RelayAdminHostUpdates {
        try await get("updates")
    }

    public func checkHostUpdates() async throws -> RelayAdminHostUpdates {
        try await post("updates/check")
    }

    public func installHostUpdate(version: String) async throws -> RelayAdminHostUpdates {
        try await post("updates/install", body: ["version": version])
    }

    public func setHostUpdatePolicy(_ policy: RelayAdminHostUpdates.Policy) async throws -> RelayAdminHostUpdates {
        try await post("updates/policy", body: policy)
    }

    // MARK: Browser sessions

    public func browserSessions() async throws -> [RelayAdminBrowserSession] {
        try await get("sessions", as: SessionsEnvelope.self).sessions
    }

    public func revokeBrowserSession(id: String) async throws {
        try await acknowledge(try path("sessions", id, "revoke"))
    }

    /// Signs out every browser admin session. The admin secret is unchanged.
    public func revokeAllBrowserSessions() async throws -> RelayAdminRevokeResult {
        try await post("sessions/revoke-all")
    }

    // MARK: Activity

    /// Newest first. `beforeID` pages to older rows (ids lower than it).
    public func audit(limit: Int = 100, beforeID: Int64? = nil) async throws -> [RelayAdminAuditEntry] {
        guard Self.auditPageLimit.contains(limit), beforeID.map({ $0 > 0 }) ?? true else {
            throw ControllerClientError.invalidResponse
        }
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let beforeID { query.append(URLQueryItem(name: "before_id", value: String(beforeID))) }
        return try await get("audit", query: query, as: AuditEnvelope.self).audit
    }

    // MARK: Devices

    public func devices() async throws -> [RelayAdminDevice] {
        try await get("devices", as: DevicesEnvelope.self).devices
    }

    public func approveDevice(id: String) async throws {
        try await acknowledge(try path("devices", id, "approve"))
    }

    public func revokeDevice(id: String) async throws {
        try await acknowledge(try path("devices", id, "revoke"))
    }

    public func deleteDevice(id: String) async throws {
        try await acknowledge(try path("devices", id, "delete"))
    }

    public func updateDevice(id: String) async throws -> RelayAdminDeviceUpdateJob {
        try await post(try path("devices", id, "update"))
    }

    public func deviceInfo(id: String) async throws -> RelayAdminDeviceInfo {
        try await get(try path("devices", id, "info"))
    }

    public func deviceDiagnostics(id: String) async throws -> RelayAdminDiagnostics {
        try await get(try path("devices", id, "diagnostics"))
    }

    public func deviceUpdateStatus(id: String) async throws -> RelayAdminDeviceUpdateStatus {
        try await get(try path("devices", id, "update-status"))
    }

    public func deviceLocalAccess(id: String) async throws -> RelayAdminLocalAccess {
        try await get(try path("devices", id, "local-access"))
    }

    /// The relay obtains and spends the device's one-time confirmation itself.
    public func setDeviceLocalAccess(id: String, enabled: Bool) async throws -> RelayAdminLocalAccess {
        try await post(try path("devices", id, "local-access"), body: ["enabled": enabled])
    }

    public func respringDevice(id: String) async throws {
        try await acknowledge(try path("devices", id, "respring"))
    }

    // MARK: Enrollment

    public func enrollments() async throws -> [RelayAdminEnrollment] {
        try await get("enrollments", as: EnrollmentsEnvelope.self).enrollments
    }

    /// `ttlSeconds` of -1 creates a token that never expires.
    public func createEnrollment(label: String?, ttlSeconds: Int) async throws -> RelayAdminCreatedEnrollment {
        try await post("enrollments", body: EnrollmentRequest(label: label.flatMap(Self.nonEmpty), ttlSeconds: ttlSeconds))
    }

    public func revokeEnrollment(id: String) async throws {
        try await acknowledge(try path("enrollments", id, "revoke"))
    }

    public func deleteEnrollment(id: String) async throws {
        try await acknowledge(try path("enrollments", id, "delete"))
    }

    public func clearEnrollmentHistory() async throws -> RelayAdminClearResult {
        try await post("enrollments/clear-history")
    }

    /// Builds a personalized package and streams it to `destination`, which the
    /// caller owns (an app-private temporary file). Bounded to 256 MiB with a
    /// 180 s deadline. The package carries a one-time enrollment credential,
    /// so every failure — cancellation, an error status, an oversized or empty
    /// body — removes `destination`, whether or not bytes were written.
    public func downloadDevicePackage(
        deviceName: String, architecture: RelayAdminPackageArchitecture?, label: String?, ttlSeconds: Int,
        to destination: URL
    ) async throws -> RelayAdminDevicePackage {
        do {
            let body = try Self.encoder.encode(DevicePackageRequest(
                deviceName: Self.nonEmpty(deviceName) ?? "Device",
                architecture: architecture?.rawValue,
                label: label.flatMap(Self.nonEmpty),
                ttlSeconds: ttlSeconds
            ))
            var request = try makeRequest("POST", "device-package", body: body)
            request.setValue("application/vnd.debian.binary-package, application/octet-stream, application/json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = Self.packageDeadline
            let (errorBody, response) = try await api.perform(request, limit: Self.packageLimit, deadline: Self.packageDeadline,
                                                              destination: .file(destination))
            guard (200..<300).contains(response.statusCode) else {
                throw ControllerAPIClient.httpError(status: response.statusCode, body: errorBody)
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { throw ControllerClientError.invalidResponse }
            return RelayAdminDevicePackage(
                fileURL: destination,
                filename: Self.packageFilename(contentDisposition: response.value(forHTTPHeaderField: "Content-Disposition")),
                byteCount: size
            )
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    // MARK: Controllers

    public func controllers() async throws -> [RelayAdminController] {
        try await get("controllers", as: ControllersEnvelope.self).controllers
    }

    /// One-time pairing code. A controller caller can never include
    /// `relay.admin` (403 `relay_admin_requires_browser`); it is rejected here
    /// before a request is made.
    public func createControllerPairing(name: String, scopes: [ControllerScope], ttlSeconds: Int) async throws -> ControllerPairingPayload {
        guard !scopes.isEmpty, !scopes.contains(.relayAdmin) else { throw ControllerClientError.invalidResponse }
        return try await post("controller-pairings",
            body: PairingRequest(name: name, scopes: scopes.map(\.rawValue), ttlSeconds: ttlSeconds),
            as: PairingEnvelope.self).pairing
    }

    /// Closes an unclaimed pairing code.
    public func revokeControllerPairing(id: String) async throws {
        try await acknowledge(try path("controller-pairings", id, "revoke"))
    }

    public func renameController(id: String, name: String) async throws -> RelayAdminControllerRename {
        try await post(try path("controllers", id, "rename"), body: ["name": name])
    }

    /// Replaces the controller's scopes. The relay expects the complete set as
    /// raw strings: `relay.admin` membership kept exactly as it is (only the
    /// browser can change it) and scopes this app does not recognize passed
    /// back unchanged, so an edit never strips what a newer relay granted.
    public func updateControllerPermissions(id: String, scopes: [String], expectedRevision: Int64) async throws -> RelayAdminControllerPermissions {
        try await post(try path("controllers", id, "permissions"),
            body: PermissionsRequest(scopes: scopes, expectedRevision: expectedRevision))
    }

    public func updateControllerPermissions(id: String, scopes: [ControllerScope], expectedRevision: Int64) async throws -> RelayAdminControllerPermissions {
        try await updateControllerPermissions(id: id, scopes: scopes.map(\.rawValue), expectedRevision: expectedRevision)
    }

    /// Revokes the controller and reports whether its devices confirmed the
    /// disconnect. An empty acknowledgement, like a relay that predates the
    /// confirmation, says nothing about the devices.
    @discardableResult
    public func revokeController(id: String) async throws -> RelayAdminControllerRevocation {
        guard let data = try await acknowledged(try path("controllers", id, "revoke")) else {
            return RelayAdminControllerRevocation(disconnectConfirmed: nil)
        }
        return (try? ControllerAPIClient.decoder.decode(RelayAdminControllerRevocation.self, from: data))
            ?? RelayAdminControllerRevocation(disconnectConfirmed: nil)
    }

    public func deleteController(id: String) async throws {
        try await acknowledge(try path("controllers", id, "delete"))
    }

    public func clearControllerHistory() async throws -> RelayAdminClearResult {
        try await post("controllers/clear-history")
    }

    // MARK: Guest access

    public func guestGrants() async throws -> [RelayAdminGuestGrant] {
        try await get("guest-grants", as: GuestGrantsEnvelope.self).grants
    }

    public func createGuestGrant(deviceID: String, label: String, permissions: [String], ttlSeconds: Int,
                                 allowDirect: Bool) async throws -> RelayAdminGuestInvitation {
        try await post("guest-grants", body: GuestGrantRequest(deviceID: deviceID, label: label, permissions: permissions,
                                                               ttlSeconds: ttlSeconds, allowDirect: allowDirect))
    }

    public func updateGuestPermissions(id: String, permissions: [String], expectedRevision: Int64) async throws -> RelayAdminGuestDisconnect {
        try await post(try path("guest-grants", id, "permissions"),
                       body: GuestPermissionsRequest(permissions: permissions, expectedRevision: expectedRevision))
    }

    public func revokeGuestGrant(id: String) async throws -> RelayAdminGuestDisconnect {
        try await post(try path("guest-grants", id, "revoke"))
    }

    public func revokeAllGuestGrants() async throws -> RelayAdminGuestDisconnect {
        try await post("guest-grants/revoke-all")
    }

    public func deleteGuestGrant(id: String) async throws {
        try await acknowledge(try path("guest-grants", id, "delete"))
    }

    // MARK: - Requests

    private static let emptyJSONObject = Data("{}".utf8)

    /// Request for a suffix under `/api/controller/admin`. POST bodies are JSON;
    /// an empty body is sent as `{}`.
    func makeRequest(_ method: String, _ suffix: String, query: [URLQueryItem] = [], body: Data? = nil) throws -> URLRequest {
        let payload = method == "POST" ? (body ?? Self.emptyJSONObject) : Data()
        var request = try api.makeSignedRequest(
            origin: credentials.origin,
            path: "\(Self.pathPrefix)/\(suffix)",
            queryItems: query,
            method: method,
            token: credentials.accessToken,
            body: payload,
            signingKey: credentials.signingKey,
            expectedTokenPrefix: "cat_",
            allowInsecureLoopback: credentials.allowInsecureLoopback
        )
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    /// `devices/{id}/approve`. Identifiers become one literal path segment:
    /// letters, digits, `.`, `_`, `-` only, so the signed path is the sent path.
    func path(_ collection: String, _ id: String, _ action: String) throws -> String {
        guard Self.isSafeSegment(id) else { throw ControllerClientError.invalidResponse }
        return "\(collection)/\(id)/\(action)"
    }

    static func isSafeSegment(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value != "." && value != ".." &&
            value.utf8.allSatisfy { $0.isDeviceIDByte }
    }

    private func get<Response: Decodable>(_ suffix: String, query: [URLQueryItem] = [],
                                          as type: Response.Type = Response.self) async throws -> Response {
        try await api.send(try makeRequest("GET", suffix, query: query), as: type, limit: Self.responseLimit)
    }

    private func post<Response: Decodable>(_ suffix: String, as type: Response.Type = Response.self) async throws -> Response {
        try await api.send(try makeRequest("POST", suffix), as: type, limit: Self.responseLimit)
    }

    private func post<Body: Encodable, Response: Decodable>(_ suffix: String, body: Body,
                                                            as type: Response.Type = Response.self) async throws -> Response {
        try await api.send(try makeRequest("POST", suffix, body: try Self.encoder.encode(body)), as: type, limit: Self.responseLimit)
    }

    /// Endpoints that answer `{"ok": true}`. An empty 2xx body also counts as
    /// accepted; any other body must be a JSON object (see
    /// `RelayAdminAcknowledgement`), so an HTML page from a proxy is never
    /// taken for success.
    private func acknowledge(_ suffix: String) async throws {
        _ = try await acknowledged(suffix)
    }

    /// `acknowledge`, returning the accepted body, or nil for an empty one.
    private func acknowledged(_ suffix: String) async throws -> Data? {
        let (data, response) = try await api.perform(try makeRequest("POST", suffix), limit: Self.responseLimit)
        guard (200..<300).contains(response.statusCode) else {
            throw ControllerAPIClient.httpError(status: response.statusCode, body: data)
        }
        guard data.contains(where: { !Self.isJSONWhitespace($0) }) else { return nil }
        guard (try? ControllerAPIClient.decoder.decode(RelayAdminAcknowledgement.self, from: data)) != nil else {
            throw ControllerClientError.invalidResponse
        }
        return data
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static func nonEmpty(_ value: String) -> String? {
        fastTrimmedNonEmpty(value)
    }

    // MARK: - Package filename

    @inline(__always)
    private static func isAllowedPackageFilenameByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || // A-Z
            (b >= 0x61 && b <= 0x7A) || // a-z
            (b >= 0x30 && b <= 0x39) || // 0-9
            b == 0x2E || b == 0x5F || b == 0x2D || b == 0x2B || b == 0x7E // . _ - + ~
    }

    /// A name that is safe to show, write and share: the last path component
    /// of the `Content-Disposition` filename, letters, digits, `.`, `_`, `-`,
    /// `+` and `~` only (the relay names packages `rctl_<version>+relay_<arch>.deb`
    /// and Debian versions may carry `~`), ending in `.deb`. Anything else
    /// becomes `rctl-device.deb`.
    static func packageFilename(contentDisposition: String?) -> String {
        guard let header = contentDisposition, let raw = filenameParameter(in: header) else { return fallbackPackageName }
        let lastComponent: Substring
        if let sep = raw.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            let after = raw.index(after: sep)
            if after < raw.endIndex {
                lastComponent = raw[after...]
            } else {
                lastComponent = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? ""
            }
        } else {
            lastComponent = raw[...]
        }
        let len = lastComponent.utf8.count
        guard len > 4, len <= 128 else { return fallbackPackageName }
        let utf8 = lastComponent.utf8
        let firstByte = utf8[utf8.startIndex]
        guard firstByte != 0x2E else { return fallbackPackageName }
        for b in utf8 where !isAllowedPackageFilenameByte(b) {
            return fallbackPackageName
        }
        // Check case-insensitive ".deb" suffix without allocating lowercased String.
        let i3 = utf8.index(utf8.endIndex, offsetBy: -1)
        let i2 = utf8.index(before: i3)
        let i1 = utf8.index(before: i2)
        let i0 = utf8.index(before: i1)
        guard utf8[i0] == 0x2E,
              (utf8[i1] | 0x20) == 0x64,
              (utf8[i2] | 0x20) == 0x65,
              (utf8[i3] | 0x20) == 0x62 else {
            return fallbackPackageName
        }
        return String(lastComponent)
    }

    private static func filenameParameter(in header: String) -> String? {
        var copy = header
        return copy.withUTF8 { utf8 in
            let len = utf8.count
            var plainStart = -1
            var plainEnd = -1
            var pos = 0

            @inline(__always)
            func trimSpaces(_ start: inout Int, _ end: inout Int) {
                while start < end {
                    let b = utf8[start]
                    if b == 0x20 || b == 0x09 {
                        start &+= 1
                    } else if b == 0xC2, start &+ 1 < end, utf8[start &+ 1] == 0xA0 {
                        // UTF-8 NBSP (U+00A0), included in Foundation's CharacterSet.whitespaces.
                        start &+= 2
                    } else {
                        break
                    }
                }
                while end > start {
                    let b = utf8[end &- 1]
                    if b == 0x20 || b == 0x09 {
                        end &-= 1
                    } else if b == 0xA0, end &- 2 >= start, utf8[end &- 2] == 0xC2 {
                        end &-= 2
                    } else {
                        break
                    }
                }
            }

            @inline(__always)
            func hexNibble(_ b: UInt8) -> UInt8? {
                if b >= 0x30 && b <= 0x39 { return b &- 0x30 }
                if b >= 0x41 && b <= 0x46 { return b &- 0x37 }
                if b >= 0x61 && b <= 0x66 { return b &- 0x57 }
                return nil
            }

            @inline(__always)
            func matchesASCIIFold(_ start: Int, _ end: Int, _ literal: StaticString) -> Bool {
                guard end &- start == literal.utf8CodeUnitCount else { return false }
                let lit = literal.utf8Start
                for k in 0..<(end &- start) {
                    var b = utf8[start &+ k]
                    if b >= 0x41 && b <= 0x5A { b &+= 0x20 }
                    if b != lit[k] { return false }
                }
                return true
            }

            while pos < len {
                var segEnd = pos
                while segEnd < len && utf8[segEnd] != 0x3B { segEnd &+= 1 } // ';'
                var eq = pos
                while eq < segEnd && utf8[eq] != 0x3D { eq &+= 1 } // '='
                if eq > pos && eq &+ 1 < segEnd {
                    var kStart = pos
                    var kEnd = eq
                    trimSpaces(&kStart, &kEnd)

                    var vStart = eq &+ 1
                    var vEnd = segEnd
                    trimSpaces(&vStart, &vEnd)

                    if matchesASCIIFold(kStart, kEnd, "filename*") {
                        // RFC 5987: charset'language'percent-encoded. Preferred when present.
                        var q1 = vStart
                        while q1 < vEnd && utf8[q1] != 0x27 { q1 &+= 1 }
                        if q1 < vEnd {
                            var q2 = q1 &+ 1
                            while q2 < vEnd && utf8[q2] != 0x27 { q2 &+= 1 }
                            if q2 < vEnd {
                                let encStart = q2 &+ 1
                                let encLen = vEnd &- encStart
                                var decoded: [UInt8] = []
                                decoded.reserveCapacity(encLen)
                                var ok = true
                                var i = encStart
                                while i < vEnd {
                                    let b = utf8[i]
                                    if b == 0x25 { // '%'
                                        guard i &+ 2 < vEnd,
                                              let hi = hexNibble(utf8[i &+ 1]),
                                              let lo = hexNibble(utf8[i &+ 2]) else {
                                            ok = false
                                            break
                                        }
                                        decoded.append((hi << 4) | lo)
                                        i &+= 3
                                    } else {
                                        decoded.append(b)
                                        i &+= 1
                                    }
                                }
                                if ok, let str = String(bytes: decoded, encoding: .utf8) {
                                    return str
                                }
                            }
                        }
                    } else if matchesASCIIFold(kStart, kEnd, "filename") {
                        if vEnd &- vStart >= 2, utf8[vStart] == 0x22, utf8[vEnd &- 1] == 0x22 {
                            vStart &+= 1
                            vEnd &-= 1
                        }
                        if vStart < vEnd {
                            plainStart = vStart
                            plainEnd = vEnd
                        }
                    }
                }
                pos = segEnd &+ 1
            }

            guard plainStart >= 0, let base = utf8.baseAddress else { return nil }
            return String(decoding: UnsafeBufferPointer(start: base.advanced(by: plainStart), count: plainEnd &- plainStart), as: UTF8.self)
        }
    }
}

// MARK: - Wire bodies

private struct SessionsEnvelope: Decodable {
    var sessions: [RelayAdminBrowserSession]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessions = c.lenientList(.sessions)
    }
    private enum CodingKeys: String, CodingKey { case sessions }
}

private struct AuditEnvelope: Decodable {
    var audit: [RelayAdminAuditEntry]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        audit = c.lenientList(.audit)
    }
    private enum CodingKeys: String, CodingKey { case audit }
}

private struct DevicesEnvelope: Decodable {
    var devices: [RelayAdminDevice]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        devices = c.lenientList(.devices)
    }
    private enum CodingKeys: String, CodingKey { case devices }
}

private struct EnrollmentsEnvelope: Decodable {
    var enrollments: [RelayAdminEnrollment]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enrollments = c.lenientList(.enrollments)
    }
    private enum CodingKeys: String, CodingKey { case enrollments }
}

private struct ControllersEnvelope: Decodable {
    var controllers: [RelayAdminController]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        controllers = c.lenientList(.controllers)
    }
    private enum CodingKeys: String, CodingKey { case controllers }
}

private struct GuestGrantsEnvelope: Decodable {
    var grants: [RelayAdminGuestGrant]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grants = c.lenientList(.grants)
    }
    private enum CodingKeys: String, CodingKey { case grants }
}

private struct PairingEnvelope: Decodable {
    var pairing: ControllerPairingPayload
}

private struct EnrollmentRequest: Encodable {
    var label: String?
    var ttlSeconds: Int
    private enum CodingKeys: String, CodingKey {
        case label
        case ttlSeconds = "ttl_seconds"
    }
}

private struct DevicePackageRequest: Encodable {
    var deviceName: String
    var architecture: String?
    var label: String?
    var ttlSeconds: Int
    private enum CodingKeys: String, CodingKey {
        case deviceName = "device_name"
        case architecture, label
        case ttlSeconds = "ttl_seconds"
    }
}

private struct PairingRequest: Encodable {
    var name: String
    var scopes: [String]
    var ttlSeconds: Int
    private enum CodingKeys: String, CodingKey {
        case name, scopes
        case ttlSeconds = "ttl_seconds"
    }
}

private struct PermissionsRequest: Encodable {
    var scopes: [String]
    var expectedRevision: Int64
    private enum CodingKeys: String, CodingKey {
        case scopes
        case expectedRevision = "expected_revision"
    }
}

private struct GuestGrantRequest: Encodable {
    var deviceID: String
    var label: String
    var permissions: [String]
    var ttlSeconds: Int
    var allowDirect: Bool
    private enum CodingKeys: String, CodingKey {
        case label, permissions
        case deviceID = "device_id"
        case ttlSeconds = "ttl_seconds"
        case allowDirect = "allow_direct"
    }
}

private struct GuestPermissionsRequest: Encodable {
    var permissions: [String]
    var expectedRevision: Int64
    private enum CodingKeys: String, CodingKey {
        case permissions
        case expectedRevision = "expected_revision"
    }
}
