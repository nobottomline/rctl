import Foundation

extension LocalDeviceHTTP {
    /// Lists one page of visible Photos library assets via `GET /v1/media`.
    public func listMedia(
        filter: DeviceMediaFilter = .all,
        query searchQuery: String = "",
        cursor: Int = 0,
        limit: Int = DeviceMediaLimits.defaultPageSize,
        refresh: Bool = false
    ) async throws -> DeviceMediaPage {
        let clampedCursor = max(0, cursor)
        let clampedLimit = min(max(1, limit), DeviceMediaLimits.maxPageSize)
        var query: [(String, String)] = [
            ("type", filter.rawValue),
            ("cursor", String(clampedCursor)),
            ("limit", String(clampedLimit)),
        ]
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            query.append(("q", String(trimmed.prefix(256))))
        }
        if refresh {
            query.append(("refresh", "1"))
        }
        let request = LocalDeviceRequest(.get, "/v1/media", query: query, responseLimit: 1_024 * 1_024, timeout: 25)
        return try await json(DeviceMediaPage.self, request)
    }

    /// Fetches a single asset's metadata via `GET /v1/media_asset?id=...`.
    public func mediaAsset(id: String) async throws -> DeviceMediaAsset {
        guard DeviceMediaLimits.isValidMediaID(id) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        let request = LocalDeviceRequest(.get, "/v1/media_asset", query: [("id", id)], responseLimit: 64 * 1_024, timeout: 15)
        return try await json(DeviceMediaAsset.self, request)
    }

    /// Fetches the bounded 640-pixel JPEG thumbnail via `GET /v1/media_thumb?id=...`.
    public func mediaThumbnailData(id: String) async throws -> Data {
        guard DeviceMediaLimits.isValidMediaID(id) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        let request = LocalDeviceRequest(
            .get,
            "/v1/media_thumb",
            query: [("id", id)],
            responseLimit: DeviceMediaLimits.maxThumbnailBytes,
            timeout: 20
        )
        return try await data(request)
    }

    /// Fetches the bounded 2048-pixel JPEG preview via `GET /v1/media_preview?id=...`.
    public func mediaPreviewData(id: String) async throws -> Data {
        guard DeviceMediaLimits.isValidMediaID(id) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        let request = LocalDeviceRequest(
            .get,
            "/v1/media_preview",
            query: [("id", id)],
            responseLimit: DeviceMediaLimits.maxPreviewBytes,
            timeout: 25
        )
        return try await data(request)
    }

    /// Requests a single-use 30-second deletion token for an opaque media asset ID
    /// (`POST /v1/media_delete_token?id=...` with `Content-Type: application/json`).
    public func mediaDeleteToken(id: String) async throws -> String {
        guard DeviceMediaLimits.isValidMediaID(id) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        struct EmptyBody: Encodable {}
        struct TokenReply: Decodable {
            let token: String?
            let error: String?
        }
        let request = try LocalDeviceRequest.json(
            "/v1/media_delete_token",
            body: EmptyBody(),
            query: [("id", id)],
            responseLimit: 16 * 1_024
        )
        do {
            let reply = try await json(TokenReply.self, request)
            guard let token = reply.token, !token.isEmpty, token.utf8.count <= 512 else {
                throw LocalDeviceAPIError.confirmationRejected(reply.error)
            }
            return token
        } catch let LocalDeviceAPIError.http(_, message) {
            throw LocalDeviceAPIError.confirmationRejected(message)
        }
    }

    /// Moves a Photos asset to Recently Deleted via the daemon's two-step PhotoKit
    /// transaction (`POST /v1/media_delete_token` then `POST /v1/media_delete`).
    public func deleteMediaAsset(id: String) async throws {
        let token = try await mediaDeleteToken(id: id)
        try await deleteMediaAsset(id: id, deleteToken: token)
    }

    /// Submits a previously obtained media delete token to `POST /v1/media_delete?id=...`.
    public func deleteMediaAsset(id: String, deleteToken token: String) async throws {
        guard DeviceMediaLimits.isValidMediaID(id) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        guard !token.isEmpty, token.utf8.count <= 512 else {
            throw LocalDeviceAPIError.confirmationRejected(nil)
        }
        struct DeleteBody: Encodable { let token: String }
        struct DeleteReply: Decodable { let ok: Bool?; let error: String? }
        let request = try LocalDeviceRequest.json(
            "/v1/media_delete",
            body: DeleteBody(token: token),
            query: [("id", id)],
            responseLimit: 16 * 1_024
        )
        let reply = try await json(DeleteReply.self, request)
        guard reply.ok == true else {
            throw LocalDeviceAPIError.confirmationRejected(reply.error)
        }
    }
}
