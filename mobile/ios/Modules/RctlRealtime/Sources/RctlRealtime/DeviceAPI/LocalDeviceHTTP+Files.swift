import Foundation

extension LocalDeviceHTTP {
    /// Maximum response size for directory listings (`/v1/ls`).
    public static let directoryListingResponseLimit = 4 * 1_024 * 1_024
    /// Default streaming download bound (2 GiB).
    public static let defaultFileDownloadLimit = 2 * 1_024 * 1_024 * 1_024

    /// Lists `path` via `GET /v1/ls?path=...`.
    public func listDirectory(at path: String) async throws -> DeviceDirectoryListing {
        guard let normalized = DeviceFilePath.normalize(path) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        let request = LocalDeviceRequest(
            .get,
            "/v1/ls",
            query: [("path", normalized)],
            responseLimit: Self.directoryListingResponseLimit,
            timeout: 20
        )
        return try await json(DeviceDirectoryListing.self, request)
    }

    /// Streams a remote file from `GET /v1/pull_stream?path=...` straight to
    /// `destination` (created with 0600 permissions; removed on error or cancel).
    @discardableResult
    public func downloadFile(
        at path: String,
        to destination: URL,
        maxBytes: Int = LocalDeviceHTTP.defaultFileDownloadLimit,
        progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> Int64 {
        guard let normalized = DeviceFilePath.normalize(path), maxBytes > 0 else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        let request = LocalDeviceRequest(
            .get,
            "/v1/pull_stream",
            query: [("path", normalized)],
            responseLimit: maxBytes,
            timeout: 30
        )
        return try await download(request, to: destination, progress: progress)
    }

    /// Uploads a local file to `POST /v1/push?path=...` with progress reporting.
    @discardableResult
    public func uploadFile(
        from localFile: URL,
        to remotePath: String,
        progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> DeviceFileUploadResult {
        guard let normalized = DeviceFilePath.normalize(remotePath) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        let request = LocalDeviceRequest(
            .post,
            "/v1/push",
            query: [("path", normalized)],
            contentType: "application/octet-stream",
            responseLimit: 16 * 1_024,
            timeout: 30
        )
        let data = try await upload(request, fromFile: localFile, progress: progress)
        do { return try JSONDecoder().decode(DeviceFileUploadResult.self, from: data) }
        catch { throw LocalDeviceAPIError.invalidResponse }
    }

    /// Deletes a remote file or empty directory after acquiring a single-use
    /// confirmation token bound to `file_delete` and the normalized path.
    public func deleteFile(at path: String) async throws {
        guard let normalized = DeviceFilePath.normalize(path), normalized != "/" else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        let token = try await confirmationToken(action: "file_delete", target: normalized)
        try await deleteFile(at: normalized, confirmationToken: token)
    }

    /// Submits a previously obtained `file_delete` confirmation token to `POST /v1/rm`.
    public func deleteFile(at path: String, confirmationToken token: String) async throws {
        guard let normalized = DeviceFilePath.normalize(path), normalized != "/" else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        guard !token.isEmpty, token.utf8.count <= 512 else {
            throw LocalDeviceAPIError.confirmationRejected(nil)
        }
        struct DeleteBody: Encodable {
            let path: String
            let token: String
        }
        let request = try LocalDeviceRequest.json(
            "/v1/rm",
            body: DeleteBody(path: normalized, token: token),
            responseLimit: 16 * 1_024
        )
        try await perform(request)
    }
}
