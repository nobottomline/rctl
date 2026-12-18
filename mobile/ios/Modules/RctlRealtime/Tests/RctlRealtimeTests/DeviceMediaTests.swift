import Foundation
import Testing
@testable import RctlRealtime

@Suite("Device media API", .serialized)
struct DeviceMediaTests {
    @Test("Media model validation rejects malformed assets and pages")
    func malformedMediaRejected() {
        let malformedAssets = [
            // Empty ID
            #"{"id":"","name":"IMG_1.JPG","path":"/var/mobile/Media/DCIM/IMG_1.JPG","type":"photo","size":100,"created":1700000000}"#,
            // Slash in ID
            #"{"id":"a/b","name":"IMG_1.JPG","path":"/var/mobile/Media/DCIM/IMG_1.JPG","type":"photo","size":100,"created":1700000000}"#,
            // Slash in name
            #"{"id":"abc123","name":"sub/IMG_1.JPG","path":"/var/mobile/Media/DCIM/IMG_1.JPG","type":"photo","size":100,"created":1700000000}"#,
            // Relative path
            #"{"id":"abc123","name":"IMG_1.JPG","path":"DCIM/IMG_1.JPG","type":"photo","size":100,"created":1700000000}"#,
            // Negative size
            #"{"id":"abc123","name":"IMG_1.JPG","path":"/var/mobile/Media/DCIM/IMG_1.JPG","type":"photo","size":-5,"created":1700000000}"#,
            // Unknown type
            #"{"id":"abc123","name":"IMG_1.JPG","path":"/var/mobile/Media/DCIM/IMG_1.JPG","type":"audio","size":100,"created":1700000000}"#,
            // Negative duration
            #"{"id":"abc123","name":"VID_1.MOV","path":"/var/mobile/Media/DCIM/VID_1.MOV","type":"video","size":100,"created":1700000000,"duration":-1}"#,
            // Oversize dimension
            #"{"id":"abc123","name":"IMG_1.JPG","path":"/var/mobile/Media/DCIM/IMG_1.JPG","type":"photo","size":100,"created":1700000000,"width":999999}"#,
            // Invalid motion path
            #"{"id":"abc123","name":"IMG_1.HEIC","path":"/var/mobile/Media/DCIM/IMG_1.HEIC","type":"photo","size":100,"created":1700000000,"live":true,"motion_path":"bad/rel.mov"}"#,
        ]
        for json in malformedAssets {
            #expect(throws: Error.self, "Expected asset rejection for: \(json)") {
                _ = try JSONDecoder().decode(DeviceMediaAsset.self, from: Data(json.utf8))
            }
        }

        let malformedPages = [
            #"{"items":[],"total":-1,"next":null}"#,
            #"{"items":[],"total":10,"next":-2}"#,
        ]
        for json in malformedPages {
            #expect(throws: Error.self, "Expected page rejection for: \(json)") {
                _ = try JSONDecoder().decode(DeviceMediaPage.self, from: Data(json.utf8))
            }
        }
    }

    @Test("Preview size limits match web contract")
    func previewLimits() throws {
        let normalVideo = try DeviceMediaAsset(
            id: "v1", name: "clip.mov", path: "/var/mobile/Media/DCIM/clip.mov",
            kind: .video, size: 10 * 1_024 * 1_024, created: 1_700_000_000, duration: 12
        )
        #expect(!normalVideo.exceedsPreviewLimit)

        let hugeVideo = try DeviceMediaAsset(
            id: "v2", name: "huge.mov", path: "/var/mobile/Media/DCIM/huge.mov",
            kind: .video, size: DeviceMediaLimits.maxVideoPreviewBytes + 1, created: 1_700_000_000, duration: 900
        )
        #expect(hugeVideo.exceedsPreviewLimit)

        let hugeGif = try DeviceMediaAsset(
            id: "g1", name: "big.gif", path: "/var/mobile/Media/DCIM/big.gif",
            kind: .photo, size: DeviceMediaLimits.maxAnimatedPreviewBytes + 1, created: 1_700_000_000, isAnimated: true
        )
        #expect(hugeGif.exceedsPreviewLimit)
    }

    @Test("List media, thumbnails, previews and two-step delete token flow")
    func mediaEndpointsAndDeleteFlow() async throws {
        MediaStub.reset()
        let http = try makeHTTP()
        defer { http.invalidate() }

        let page = try await http.listMedia(filter: .photo, query: "IMG", cursor: 0, limit: 200, refresh: true)
        #expect(page.total == 2)
        #expect(page.next == 1)
        #expect(page.items.count == 1)
        #expect(page.items[0].isLivePhoto)
        #expect(page.items[0].isDeletable)
        // Limit must be clamped to 100
        #expect(MediaStub.lastQuery.contains("limit=100"))
        #expect(MediaStub.lastQuery.contains("type=photo"))
        #expect(MediaStub.lastQuery.contains("q=IMG"))
        #expect(MediaStub.lastQuery.contains("refresh=1"))

        let thumb = try await http.mediaThumbnailData(id: "asset01")
        #expect(thumb == Data([0xFF, 0xD8, 0xFF, 0xD9]))

        let preview = try await http.mediaPreviewData(id: "asset01")
        #expect(preview.count == 6)

        // Delete flow acquires one-time token then posts it to /v1/media_delete with application/json
        try await http.deleteMediaAsset(id: "asset01")
        #expect(MediaStub.deleteSteps == [
            "token:asset01:application/json",
            "delete:asset01:tok-media-99:application/json",
        ])

        // Rejects invalid ID without issuing network request
        await #expect(throws: LocalDeviceAPIError.pathNotAllowed) {
            _ = try await http.mediaThumbnailData(id: "../bad")
        }

        // Token rejection blocks /v1/media_delete
        MediaStub.rejectNextToken = true
        let stepsBefore = MediaStub.deleteSteps.count
        await #expect(throws: LocalDeviceAPIError.confirmationRejected("asset_not_deletable")) {
            try await http.deleteMediaAsset(id: "asset02")
        }
        #expect(MediaStub.deleteSteps.count == stepsBefore)
    }

    private func makeHTTP() throws -> LocalDeviceHTTP {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaStub.self]
        return LocalDeviceHTTP(address: try LocalDeviceAddress("192.168.2.31:8080"), configuration: config)
    }
}

private final class MediaStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var _lastQuery = ""
    private nonisolated(unsafe) static var _deleteSteps: [String] = []
    private nonisolated(unsafe) static var _rejectNextToken = false

    static var lastQuery: String {
        lock.lock(); defer { lock.unlock() }
        return _lastQuery
    }
    static var deleteSteps: [String] {
        lock.lock(); defer { lock.unlock() }
        return _deleteSteps
    }
    static var rejectNextToken: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _rejectNextToken }
        set { lock.lock(); _rejectNextToken = newValue; lock.unlock() }
    }

    static func reset() {
        lock.lock()
        _lastQuery = ""
        _deleteSteps = []
        _rejectNextToken = false
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        switch url.path {
        case "/v1/media":
            Self.lock.lock()
            Self._lastQuery = url.query ?? ""
            Self.lock.unlock()
            let json = #"""
            {
              "items": [
                {
                  "id": "asset01",
                  "name": "IMG_0001.HEIC",
                  "path": "/var/mobile/Media/DCIM/100APPLE/IMG_0001.HEIC",
                  "type": "photo",
                  "size": 2400000,
                  "created": 1730000000,
                  "width": 4032,
                  "height": 3024,
                  "live": true,
                  "motion_path": "/var/mobile/Media/DCIM/100APPLE/IMG_0001.MOV",
                  "motion_name": "IMG_0001.MOV",
                  "motion_size": 3200000,
                  "deletable": true
                }
              ],
              "total": 2,
              "next": 1
            }
            """#
            respond(url: url, status: 200, contentType: "application/json", data: Data(json.utf8))

        case "/v1/media_thumb":
            respond(url: url, status: 200, contentType: "image/jpeg", data: Data([0xFF, 0xD8, 0xFF, 0xD9]))

        case "/v1/media_preview":
            respond(url: url, status: 200, contentType: "image/jpeg", data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0xFF, 0xD9]))

        case "/v1/media_delete_token":
            let id = queryValue("id", from: url) ?? ""
            let ctype = request.value(forHTTPHeaderField: "Content-Type") ?? ""
            Self.lock.lock()
            let reject = Self._rejectNextToken
            Self._rejectNextToken = false
            Self.lock.unlock()
            if reject {
                respond(url: url, status: 404, contentType: "application/json", data: Data(#"{"error":"asset_not_deletable"}"#.utf8))
                return
            }
            Self.lock.lock()
            Self._deleteSteps.append("token:\(id):\(ctype)")
            Self.lock.unlock()
            respond(url: url, status: 200, contentType: "application/json", data: Data(#"{"token":"tok-media-99","expires_in":30}"#.utf8))

        case "/v1/media_delete":
            let id = queryValue("id", from: url) ?? ""
            let ctype = request.value(forHTTPHeaderField: "Content-Type") ?? ""
            let body = readBody(from: request)
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let token = json["token"] as? String ?? ""
            Self.lock.lock()
            Self._deleteSteps.append("delete:\(id):\(token):\(ctype)")
            Self.lock.unlock()
            respond(url: url, status: 200, contentType: "application/json", data: Data(#"{"ok":true}"#.utf8))

        default:
            respond(url: url, status: 404, contentType: "application/json", data: Data(#"{"error":"not_found"}"#.utf8))
        }
    }

    private func respond(url: URL, status: Int, contentType: String, data: Data) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": contentType])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func queryValue(_ key: String, from url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == key })?.value
    }

    private func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            output.append(buffer, count: count)
        }
        return output
    }
}
