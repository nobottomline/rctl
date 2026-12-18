import CryptoKit
import Foundation
import Security

public struct ControllerAPIClient: Sendable {
    static let responseLimit = 1 << 20
    private let session: URLSession
    private let delegation: RequestDelegation

    public init(session: URLSession = .shared) {
        self.init(session: session, delegation: .preferred)
    }

    init(session: URLSession, delegation: RequestDelegation) {
        self.session = session
        self.delegation = delegation
    }

    public func decodePairing(
        from data: Data,
        now: Date = Date(),
        allowInsecureLoopback: Bool = false
    ) throws -> ControllerPairingPayload {
        guard data.count <= 4_096 else { throw ControllerClientError.invalidPairing }
        return try JSONDecoder().decode(ControllerPairingPayload.self, from: data)
            .validated(now: now, allowInsecureLoopback: allowInsecureLoopback)
    }

    public func claim(
        pairing: ControllerPairingPayload,
        controllerName: String,
        signingKey: ControllerSigningKey,
        now: Date = Date(),
        allowInsecureLoopback: Bool = false
    ) async throws -> ControllerClaimResult {
        let request = try makeClaimRequest(
            pairing: pairing,
            controllerName: controllerName,
            signingKey: signingKey,
            now: now,
            allowInsecureLoopback: allowInsecureLoopback
        )
        let result = try await send(request, as: ControllerClaimResult.self)
        guard result.relayID == pairing.relayID else {
            throw ControllerClientError.relayIdentityMismatch
        }
        _ = try result.controller.validated()
        _ = try result.tokens.validated()
        return result
    }

    public func controllerInfo(
        origin: String,
        accessToken: String,
        signingKey: ControllerSigningKey,
        allowInsecureLoopback: Bool = false
    ) async throws -> PairedController {
        let request = try makeSignedRequest(
            origin: origin,
            path: "/api/controller/me",
            method: "GET",
            token: accessToken,
            body: Data(),
            signingKey: signingKey,
            expectedTokenPrefix: "cat_",
            allowInsecureLoopback: allowInsecureLoopback
        )
        struct Envelope: Decodable { let controller: PairedController }
        return try await send(request, as: Envelope.self).controller.validated()
    }

    public func devices(
        origin: String,
        accessToken: String,
        signingKey: ControllerSigningKey,
        allowInsecureLoopback: Bool = false
    ) async throws -> [ControllerDevice] {
        let request = try makeSignedRequest(
            origin: origin,
            path: "/api/controller/devices",
            method: "GET",
            token: accessToken,
            body: Data(),
            signingKey: signingKey,
            expectedTokenPrefix: "cat_",
            allowInsecureLoopback: allowInsecureLoopback
        )
        struct Envelope: Decodable { let devices: [ControllerDevice] }
        return try await send(request, as: Envelope.self).devices.map { try $0.validated() }
    }

    public func makeSignalingRequest(
        origin: String,
        deviceID: String,
        media: ControllerMediaRole,
        accessToken: String,
        signingKey: ControllerSigningKey,
        allowInsecureLoopback: Bool = false
    ) throws -> URLRequest {
        guard !deviceID.isEmpty, deviceID.utf8.count <= 80,
              deviceID.utf8.allSatisfy({ $0.isDeviceIDByte }) else {
            throw ControllerClientError.invalidResponse
        }
        let queryItems = media == .camera ? [URLQueryItem(name: "media", value: "camera")] : []
        var request = try makeSignedRequest(
            origin: origin,
            path: "/api/controller/devices/\(deviceID)/signal",
            queryItems: queryItems,
            method: "GET",
            token: accessToken,
            body: Data(),
            signingKey: signingKey,
            expectedTokenPrefix: "cat_",
            allowInsecureLoopback: allowInsecureLoopback
        )
        guard let url = request.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ControllerClientError.invalidRelayOrigin
        }
        if components.scheme == "https" {
            components.scheme = "wss"
        } else if components.scheme == "http", allowInsecureLoopback {
            components.scheme = "ws"
        } else {
            throw ControllerClientError.insecureRelayOrigin
        }
        guard let webSocketURL = components.url else {
            throw ControllerClientError.invalidRelayOrigin
        }
        request.url = webSocketURL
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    public func revokeCurrentController(
        origin: String, accessToken: String, signingKey: ControllerSigningKey,
        allowInsecureLoopback: Bool = false
    ) async throws {
        try await sendControllerAction(path: "/api/controller/me/revoke", origin: origin,
            accessToken: accessToken, signingKey: signingKey, allowInsecureLoopback: allowInsecureLoopback)
    }

    /// Foreground heartbeat. `telemetry` rides along when available; an empty
    /// body remains a valid heartbeat for relays that predate telemetry.
    public func heartbeat(
        origin: String, telemetry: ControllerTelemetry? = nil,
        accessToken: String, signingKey: ControllerSigningKey,
        allowInsecureLoopback: Bool = false
    ) async throws {
        try await sendControllerAction(path: "/api/controller/presence", origin: origin,
            body: try telemetry.map { try Self.actionEncoder.encode(TelemetryEnvelope(telemetry: $0)) } ?? Data(),
            accessToken: accessToken, signingKey: signingKey, allowInsecureLoopback: allowInsecureLoopback)
    }

    /// Reports the static device profile. Callers send it once per change; the
    /// relay stores the last report and shows it in the admin console.
    @discardableResult
    public func updateClientProfile(
        origin: String, profile: ControllerClientProfile,
        accessToken: String, signingKey: ControllerSigningKey,
        allowInsecureLoopback: Bool = false
    ) async throws -> Int64? {
        let request = try makeControllerActionRequest(path: "/api/controller/me/client", origin: origin,
            body: try Self.actionEncoder.encode(ClientProfileEnvelope(client: profile.bounded())),
            accessToken: accessToken, signingKey: signingKey, allowInsecureLoopback: allowInsecureLoopback)
        struct Acknowledgement: Decodable {
            let ok: Bool
            let accepted_schema_version: Int64?
        }
        let result = try await send(request, as: Acknowledgement.self)
        guard result.ok else { throw ControllerClientError.invalidResponse }
        return result.accepted_schema_version
    }

    func makeControllerActionRequest(
        path: String, origin: String, body: Data, accessToken: String,
        signingKey: ControllerSigningKey, allowInsecureLoopback: Bool = false
    ) throws -> URLRequest {
        var request = try makeSignedRequest(origin: origin, path: path, method: "POST",
            token: accessToken, body: body, signingKey: signingKey,
            expectedTokenPrefix: "cat_", allowInsecureLoopback: allowInsecureLoopback)
        if !body.isEmpty {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func sendControllerAction(
        path: String, origin: String, body: Data = Data(), accessToken: String,
        signingKey: ControllerSigningKey, allowInsecureLoopback: Bool
    ) async throws {
        let request = try makeControllerActionRequest(path: path, origin: origin, body: body,
            accessToken: accessToken, signingKey: signingKey, allowInsecureLoopback: allowInsecureLoopback)
        struct Acknowledgement: Decodable { let ok: Bool }
        guard try await send(request, as: Acknowledgement.self).ok else {
            throw ControllerClientError.invalidResponse
        }
    }

    private static let actionEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private struct TelemetryEnvelope: Encodable { let telemetry: ControllerTelemetry }
    private struct ClientProfileEnvelope: Encodable { let client: ControllerClientProfile }

    public func refresh(
        origin: String,
        refreshToken: String,
        signingKey: ControllerSigningKey,
        allowInsecureLoopback: Bool = false
    ) async throws -> ControllerTokenPair {
        let request = try makeSignedRequest(
            origin: origin,
            path: "/api/controller/token/refresh",
            method: "POST",
            token: refreshToken,
            body: Data(),
            signingKey: signingKey,
            expectedTokenPrefix: "crt_",
            allowInsecureLoopback: allowInsecureLoopback
        )
        struct Envelope: Decodable { let tokens: ControllerTokenPair }
        return try await send(request, as: Envelope.self).tokens.validated()
    }

    func makeClaimRequest(
        pairing: ControllerPairingPayload,
        controllerName: String,
        signingKey: ControllerSigningKey,
        now: Date,
        allowInsecureLoopback: Bool
    ) throws -> URLRequest {
        let validated = try pairing.validated(now: now, allowInsecureLoopback: allowInsecureLoopback)
        let name = normalizedControllerName(controllerName)
        guard !name.isEmpty else { throw ControllerClientError.invalidControllerName }
        let proofMessage = [
            "rctl-pair-v2",
            validated.relayID,
            validated.origin.hasSuffix("/") ? String(validated.origin.dropLast()) : validated.origin,
            validated.pairingID,
            validated.secret,
            name,
            "ios",
            signingKey.publicKeyFingerprint,
        ].joined(separator: "\n")
        let body = try JSONEncoder().encode(ControllerClaimRequest(
            relayID: validated.relayID,
            secret: validated.secret,
            name: name,
            platform: "ios",
            publicKey: signingKey.publicKeySPKIDER.base64URLEncodedString,
            proof: try signingKey.signature(for: Data(proofMessage.utf8)).base64URLEncodedString
        ))
        let origin = try validated.validatedOrigin(allowInsecureLoopback: allowInsecureLoopback)
        guard let url = URL(string: "/api/controller/pairings/\(validated.pairingID)/claim", relativeTo: origin)?.absoluteURL else {
            throw ControllerClientError.invalidRelayOrigin
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    func makeSignedRequest(
        origin: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        token: String,
        body: Data,
        signingKey: ControllerSigningKey,
        expectedTokenPrefix: String? = nil,
        allowInsecureLoopback: Bool = false,
        timestamp: Int64 = Int64(Date().timeIntervalSince1970),
        nonce: Data? = nil
    ) throws -> URLRequest {
        guard body.count <= Self.responseLimit,
              path.hasPrefix("/"), !path.contains("?"), !path.contains("#") else {
            throw ControllerClientError.invalidResponse
        }
        let tokenID = try controllerTokenID(token, expectedPrefix: expectedTokenPrefix)
        let canonicalQuery = try Self.canonicalQuery(queryItems)
        let url = try Self.relayURL(origin: origin, path: path, percentEncodedQuery: canonicalQuery,
                                    allowInsecureLoopback: allowInsecureLoopback)

        let nonceData = try nonce ?? randomNonce()
        guard (16...32).contains(nonceData.count) else { throw ControllerClientError.invalidResponse }
        let encodedNonce = nonceData.base64URLEncodedString
        let bodyHash = Data(SHA256.hash(data: body)).base64URLEncodedString
        let proofMessage = [
            "rctl-request-v1",
            tokenID,
            String(timestamp),
            encodedNonce,
            method.uppercased(),
            path,
            canonicalQuery,
            bodyHash,
        ].joined(separator: "\n")

        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        request.httpBody = body.isEmpty ? nil : body
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(String(timestamp), forHTTPHeaderField: "X-RCTL-Timestamp")
        request.setValue(encodedNonce, forHTTPHeaderField: "X-RCTL-Nonce")
        request.setValue(
            try signingKey.signature(for: Data(proofMessage.utf8)).base64URLEncodedString,
            forHTTPHeaderField: "X-RCTL-Signature"
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !body.isEmpty { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    /// A URL on the relay origin. HTTPS only, except an explicit loopback
    /// origin when the caller opted in (Debug test relays).
    static func relayURL(origin: String, path: String, percentEncodedQuery: String = "",
                         allowInsecureLoopback: Bool) throws -> URL {
        guard var components = URLComponents(string: origin), components.host != nil,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            throw ControllerClientError.invalidRelayOrigin
        }
        if components.scheme != "https" {
            let loopback = components.host == "127.0.0.1" || components.host == "localhost" || components.host == "::1"
            guard allowInsecureLoopback, components.scheme == "http", loopback else {
                throw ControllerClientError.insecureRelayOrigin
            }
        }
        components.percentEncodedPath = path
        components.percentEncodedQuery = percentEncodedQuery.isEmpty ? nil : percentEncodedQuery
        guard let url = components.url else { throw ControllerClientError.invalidRelayOrigin }
        return url
    }

    static func canonicalQuery(_ items: [URLQueryItem]) throws -> String {
        var pairs: [(String, String)] = []
        pairs.reserveCapacity(items.count)
        for item in items {
            let value = item.value ?? ""
            guard !item.name.contains("\r"), !item.name.contains("\n"),
                  !value.contains("\r"), !value.contains("\n") else {
                throw ControllerClientError.invalidResponse
            }
            pairs.append((rfc3986Encode(item.name), rfc3986Encode(value)))
        }
        pairs.sort { lhs, rhs in lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0 }
        return pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    func send<Response: Decodable>(_ request: URLRequest, as type: Response.Type,
                                   limit: Int = Self.responseLimit) async throws -> Response {
        let (data, http) = try await perform(request, limit: limit)
        guard (200..<300).contains(http.statusCode) else {
            throw Self.httpError(status: http.statusCode, body: data)
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ControllerClientError.invalidResponse
        }
    }

    /// Runs one bounded request. Non-2xx responses are returned, not thrown,
    /// so callers decide how to read them.
    func perform(_ request: URLRequest, limit: Int, deadline: TimeInterval = 20,
                 destination: ResponseDestination = .memory) async throws -> (Data, HTTPURLResponse) {
        let operation = BoundedControllerRequest(session: session, request: request, limit: limit,
                                                 delegation: delegation, deadline: deadline, destination: destination)
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { operation.start($0) }
        } onCancel: { operation.cancel() }
        try Task.checkCancellation()
        return result
    }

    static func httpError(status: Int, body: Data) -> ControllerClientError {
        let code = (try? JSONDecoder().decode(ErrorEnvelope.self, from: body).error) ?? "http_error"
        return .http(status: status, code: code)
    }

    private func normalizedControllerName(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? "My controller" : trimmed
        return String(value.unicodeScalars.prefix(80))
    }

    private func controllerTokenID(_ token: String, expectedPrefix: String?) throws -> String {
        guard let id = validControllerToken(token, prefix: expectedPrefix) else {
            throw ControllerClientError.invalidToken
        }
        return id
    }

    private func randomNonce() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ControllerClientError.keyUnavailable
        }
        return Data(bytes)
    }
}

private struct ControllerClaimRequest: Encodable {
    let relayID: String
    let secret: String
    let name: String
    let platform: String
    let publicKey: String
    let proof: String

    private enum CodingKeys: String, CodingKey {
        case relayID = "relay_id"
        case secret
        case name
        case platform
        case publicKey = "public_key"
        case proof
    }
}

private struct ErrorEnvelope: Decodable {
    let error: String
}

private func rfc3986Encode(_ value: String) -> String {
    let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
    return value.utf8.map { byte in
        allowed.contains(byte) ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
    }.joined()
}
