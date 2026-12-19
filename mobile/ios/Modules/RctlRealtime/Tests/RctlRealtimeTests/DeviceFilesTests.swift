import Foundation
import Testing
@testable import RctlRealtime

@Suite("Device files API", .serialized)
struct DeviceFilesTests {
    @Test("Path normalization, joining, parent and breadcrumbs handle edge cases")
    func pathHelpers() {
        #expect(DeviceFilePath.normalize("/") == "/")
        #expect(DeviceFilePath.normalize("///var//mobile///") == "/var/mobile")
        #expect(DeviceFilePath.normalize("/var/mobile/./Media/../Documents") == "/var/mobile/Documents")
        #expect(DeviceFilePath.normalize("/../../../etc") == "/etc")
        #expect(DeviceFilePath.normalize("relative/path") == nil)
        #expect(DeviceFilePath.normalize("") == nil)
        #expect(DeviceFilePath.normalize("/var/\u{0000}bad") == nil)
        #expect(DeviceFilePath.normalize("/var/\nbad") == nil)
        #expect(DeviceFilePath.normalize("/" + String(repeating: "a", count: 5_000)) == nil)

        #expect(DeviceFilePath.join("/", "var") == "/var")
        #expect(DeviceFilePath.join("/var/mobile", "notes.txt") == "/var/mobile/notes.txt")
        #expect(DeviceFilePath.join("/var/mobile/", "a b&c=d+e.txt") == "/var/mobile/a b&c=d+e.txt")
        #expect(DeviceFilePath.join("/var/mobile", "sub/file") == nil)
        #expect(DeviceFilePath.join("/var/mobile", "..") == nil)
        #expect(DeviceFilePath.join("/var/mobile", ".") == nil)
        #expect(DeviceFilePath.join("/var/mobile", "") == nil)
        #expect(DeviceFilePath.join("/var/mobile", "bad\u{0000}name") == nil)

        #expect(DeviceFilePath.parent(of: "/") == nil)
        #expect(DeviceFilePath.parent(of: "/var") == "/")
        #expect(DeviceFilePath.parent(of: "/var/mobile/Media") == "/var/mobile")

        let crumbs = DeviceFilePath.breadcrumbs(for: "/var/mobile/Media")
        #expect(crumbs.map(\.name) == ["/", "var", "mobile", "Media"])
        #expect(crumbs.map(\.path) == ["/", "/var", "/var/mobile", "/var/mobile/Media"])

        #expect(DeviceFilePath.safeLocalFilename(for: "report.pdf") == "report.pdf")
        #expect(DeviceFilePath.safeLocalFilename(for: "../evil:name\\x.txt") == "evil_name_x.txt")
        #expect(DeviceFilePath.safeLocalFilename(for: "..") == "download")
        #expect(DeviceFilePath.safeLocalFilename(for: ".") == "download")
        let longName = String(repeating: "x", count: 300) + ".log"
        let safeLong = DeviceFilePath.safeLocalFilename(for: longName)
        #expect(safeLong.utf8.count <= 200)
        #expect(safeLong.hasSuffix(".log"))
    }

    @Test("Directory listing validation rejects malformed JSON payloads")
    func malformedListingsRejected() {
        let malformedPayloads = [
            #"{"path":"relative","entries":[]}"#,
            #"{"path":"/","entries":[{"name":"","dir":false,"size":0}]}"#,
            #"{"path":"/","entries":[{"name":"..","dir":true,"size":0}]}"#,
            #"{"path":"/","entries":[{"name":"a/b","dir":false,"size":10}]}"#,
            #"{"path":"/","entries":[{"name":"bad\u0000","dir":false,"size":10}]}"#,
            #"{"path":"/","entries":[{"name":"neg.bin","dir":false,"size":-1}]}"#,
            #"{"path":"/","entries":[{"name":"dup","dir":false,"size":1},{"name":"dup","dir":true,"size":0}]}"#,
            #"{"path":"/","entries":[{"name":"missing-size","dir":false}]}"#,
            #"{"entries":[]}"#,
        ]
        for json in malformedPayloads {
            #expect(throws: Error.self, "Expected rejection for: \(json)") {
                _ = try JSONDecoder().decode(DeviceDirectoryListing.self, from: Data(json.utf8))
            }
        }
    }

    @Test("Listing, escaping, upload, and confirmed delete enforce device contract")
    func listUploadAndDelete() async throws {
        FilesStub.reset()
        let http = try makeHTTP()
        defer { http.invalidate() }

        let listing = try await http.listDirectory(at: "/var/mobile/My Folder&1+2")
        #expect(listing.path == "/var/mobile/My Folder&1+2")
        #expect(listing.entries.count == 2)
        #expect(listing.entries[0].isDirectory)
        #expect(listing.entries[1].name == "notes.txt")
        #expect(FilesStub.recordedURLs.last?.contains("path=%2Fvar%2Fmobile%2FMy%20Folder%261%2B2") == true)

        // Upload from local file
        let uploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-upload-\(UUID().uuidString).bin")
        let payload = Data("hello-rctl-upload".utf8)
        try payload.write(to: uploadFile)
        defer { try? FileManager.default.removeItem(at: uploadFile) }

        let uploadResult = try await http.uploadFile(from: uploadFile, to: "/var/mobile/notes.txt")
        #expect(uploadResult.ok)
        #expect(uploadResult.bytes == Int64(payload.count))

        // Delete requires single-use confirmation token first
        try await http.deleteFile(at: "/var/mobile/notes.txt")
        #expect(FilesStub.deleteSteps == [
            "confirmation:file_delete:/var/mobile/notes.txt",
            "rm:/var/mobile/notes.txt:tok-file-123",
        ])

        // Reject root deletion locally without contacting device
        let beforeCount = FilesStub.recordedURLs.count
        await #expect(throws: LocalDeviceAPIError.pathNotAllowed) {
            try await http.deleteFile(at: "/")
        }
        #expect(FilesStub.recordedURLs.count == beforeCount)

        // Failed confirmation token blocks /v1/rm
        FilesStub.rejectNextConfirmation = true
        let stepsBefore = FilesStub.deleteSteps.count
        await #expect(throws: LocalDeviceAPIError.confirmationRejected("protected_path")) {
            try await http.deleteFile(at: "/var/mobile/protected.db")
        }
        #expect(FilesStub.deleteSteps.count == stepsBefore)
    }

    @Test("Download streams to 0600 file and cancellation removes the temp file")
    func downloadAndCancellation() async throws {
        FilesStub.reset()
        let http = try makeHTTP()
        defer { http.invalidate() }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-dl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let dest = directory.appendingPathComponent("file.bin")
        let progressCounter = ProgressRecorder()
        let bytes = try await http.downloadFile(at: "/var/mobile/file.bin", to: dest) { received, expected in
            progressCounter.record(received: received, expected: expected)
        }
        #expect(bytes == 1_024)
        #expect(FileManager.default.fileExists(atPath: dest.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        let perms = attrs[.posixPermissions] as? Int
        #expect(perms == 0o600)
        #expect(progressCounter.lastReceived == 1_024)

        // Cancelled download removes partially written file
        let cancelledDest = directory.appendingPathComponent("stalled.bin")
        let task = Task {
            try await http.downloadFile(at: "/var/mobile/stalled.bin", to: cancelledDest)
        }
        try await FilesStub.waitForStalledStart()
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(!FileManager.default.fileExists(atPath: cancelledDest.path))
    }

    private func makeHTTP() throws -> LocalDeviceHTTP {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FilesStub.self]
        return LocalDeviceHTTP(address: try LocalDeviceAddress("192.168.2.30:8080"), configuration: config)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _lastReceived: Int64 = 0
    var lastReceived: Int64 {
        lock.lock(); defer { lock.unlock() }
        return _lastReceived
    }
    func record(received: Int64, expected: Int64?) {
        lock.lock(); _lastReceived = received; lock.unlock()
    }
}

private final class FilesStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var _recordedURLs: [String] = []
    private nonisolated(unsafe) static var _deleteSteps: [String] = []
    private nonisolated(unsafe) static var _rejectNextConfirmation = false
    private nonisolated(unsafe) static var _stalledStarted = false

    static var recordedURLs: [String] {
        lock.lock(); defer { lock.unlock() }
        return _recordedURLs
    }
    static var deleteSteps: [String] {
        lock.lock(); defer { lock.unlock() }
        return _deleteSteps
    }
    static var rejectNextConfirmation: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _rejectNextConfirmation }
        set { lock.lock(); _rejectNextConfirmation = newValue; lock.unlock() }
    }

    static func reset() {
        lock.lock()
        _recordedURLs = []
        _deleteSteps = []
        _rejectNextConfirmation = false
        _stalledStarted = false
        lock.unlock()
    }

    private static var stalledStarted: Bool {
        lock.withLock { _stalledStarted }
    }

    static func waitForStalledStart() async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if stalledStarted { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for stalled download to begin")
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        Self._recordedURLs.append(url.absoluteString)
        Self.lock.unlock()

        switch url.path {
        case "/v1/ls":
            let path = queryValue("path", from: url) ?? "/"
            let obj: [String: Any] = [
                "path": path,
                "entries": [
                    ["name": "Subdir", "dir": true, "size": 0],
                    ["name": "notes.txt", "dir": false, "size": 42],
                ],
            ]
            respondJSON(url: url, status: 200, object: obj)

        case "/v1/push":
            let body = readBody(from: request)
            respondJSON(url: url, status: 200, object: ["ok": true, "bytes": body.count])

        case "/v1/confirmation":
            let body = readBody(from: request)
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let action = json["action"] as? String ?? ""
            let target = json["target"] as? String ?? ""
            Self.lock.lock()
            let reject = Self._rejectNextConfirmation
            Self._rejectNextConfirmation = false
            Self.lock.unlock()
            if reject {
                respondJSON(url: url, status: 403, object: ["error": "protected_path"])
                return
            }
            Self.lock.lock()
            Self._deleteSteps.append("confirmation:\(action):\(target)")
            Self.lock.unlock()
            respondJSON(url: url, status: 200, object: ["token": "tok-file-123"])

        case "/v1/rm":
            let body = readBody(from: request)
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let target = json["path"] as? String ?? ""
            let token = json["token"] as? String ?? ""
            Self.lock.lock()
            Self._deleteSteps.append("rm:\(target):\(token)")
            Self.lock.unlock()
            respondJSON(url: url, status: 200, object: ["ok": true])

        case "/v1/pull_stream":
            let path = queryValue("path", from: url) ?? ""
            if path.hasSuffix("stalled.bin") {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Length": "4096"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(repeating: 0x41, count: 256))
                Self.lock.lock()
                Self._stalledStarted = true
                Self.lock.unlock()
                // Hold open until cancelled so LocalDeviceHTTP cancels and deletes partial file.
                return
            }
            let payload = Data(repeating: 0x5A, count: 1_024)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Length": "\(payload.count)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)

        default:
            respondJSON(url: url, status: 404, object: ["error": "not_found"])
        }
    }

    private func respondJSON(url: URL, status: Int, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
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
