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

    public func revokeController(id: String) async throws {
        try await acknowledge(try path("controllers", id, "revoke"))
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

    /// Request for a suffix under `/api/controller/admin`. POST bodies are JSON;
    /// an empty body is sent as `{}`.
    func makeRequest(_ method: String, _ suffix: String, query: [URLQueryItem] = [], body: Data? = nil) throws -> URLRequest {
        let payload = method == "POST" ? (body ?? Data("{}".utf8)) : Data()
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
        let (data, response) = try await api.perform(try makeRequest("POST", suffix), limit: Self.responseLimit)
        guard (200..<300).contains(response.statusCode) else {
            throw ControllerAPIClient.httpError(status: response.statusCode, body: data)
        }
        guard data.contains(where: { !Self.isJSONWhitespace($0) }) else { return }
        guard (try? JSONDecoder().decode(RelayAdminAcknowledgement.self, from: data)) != nil else {
            throw ControllerClientError.invalidResponse
        }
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
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Package filename

    /// A name that is safe to show, write and share: the last path component
    /// of the `Content-Disposition` filename, letters, digits, `.`, `_`, `-`,
    /// `+` and `~` only (the relay names packages `rctl_<version>+relay_<arch>.deb`
    /// and Debian versions may carry `~`), ending in `.deb`. Anything else
    /// becomes `rctl-device.deb`.
    static func packageFilename(contentDisposition: String?) -> String {
        guard let header = contentDisposition, let raw = filenameParameter(in: header) else { return fallbackPackageName }
        let lastComponent = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-+~".utf8)
        guard !lastComponent.isEmpty, lastComponent.utf8.count <= 128,
              lastComponent.utf8.allSatisfy({ allowed.contains($0) }),
              !lastComponent.hasPrefix("."), lastComponent.lowercased().hasSuffix(".deb"),
              lastComponent.count > 4 else {
            return fallbackPackageName
        }
        return lastComponent
    }

    private static func filenameParameter(in header: String) -> String? {
        var plain: String?
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            switch pair[0].lowercased() {
            case "filename*":
                // RFC 5987: charset'language'percent-encoded. Preferred when present.
                let pieces = pair[1].split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                if pieces.count == 3, let decoded = String(pieces[2]).removingPercentEncoding { return decoded }
            case "filename":
                var value = pair[1]
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
                plain = value
            default:
                continue
            }
        }
        return plain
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
