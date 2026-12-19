import Darwin
@preconcurrency import Foundation

/// One request to the trusted-LAN device API (`rctld` on `:8080`).
///
/// The LAN API is intentionally unauthenticated on a trusted network (see
/// docs/MOBILE-LAN.md). Relay sessions never use this type: controllers have
/// no generic device tunnel, so relay features that need it fail closed
/// before a request is built.
public struct LocalDeviceRequest: Sendable {
    public enum Method: String, Sendable { case get = "GET", post = "POST" }

    public var method: Method
    /// An absolute device path such as `/v1/ls`. Only the allowlisted
    /// prefixes in `LocalDeviceHTTP.allowedPathPrefixes` are accepted.
    public var path: String
    public var query: [(String, String)]
    public var body: Data?
    public var contentType: String?
    /// Maximum response bytes kept in memory (or written to a file).
    public var responseLimit: Int
    /// In-memory responses: total deadline including the body. Downloads
    /// and uploads: the longest allowed time without transfer progress, so a
    /// large file on a slow link is not cut off while it is still moving.
    public var timeout: TimeInterval

    public init(_ method: Method = .get, _ path: String, query: [(String, String)] = [],
                body: Data? = nil, contentType: String? = nil,
                responseLimit: Int = LocalDeviceHTTP.defaultResponseLimit,
                timeout: TimeInterval = 20) {
        self.method = method
        self.path = path
        self.query = query
        self.body = body
        self.contentType = contentType
        self.responseLimit = responseLimit
        self.timeout = timeout
    }

    public static func json<T: Encodable>(_ path: String, body: T, query: [(String, String)] = [],
                                          responseLimit: Int = LocalDeviceHTTP.defaultResponseLimit) throws -> Self {
        Self(.post, path, query: query, body: try JSONEncoder().encode(body), contentType: "application/json",
             responseLimit: responseLimit)
    }
}

public enum LocalDeviceAPIError: LocalizedError, Equatable, Sendable {
    /// Non-2xx status with the device's `{"error": "..."}` text when present.
    case http(status: Int, message: String?)
    case responseTooLarge
    case invalidResponse
    case redirect
    case pathNotAllowed
    case confirmationRejected(String?)

    public var errorDescription: String? {
        switch self {
        case let .http(status, message):
            if let message, !message.isEmpty { return "The device refused the request: \(message)." }
            return "The device answered with HTTP \(status)."
        case .responseTooLarge: return "The device response is larger than this screen accepts."
        case .invalidResponse: return "The device sent a response this app cannot read."
        case .redirect: return "The device tried to redirect the request."
        case .pathNotAllowed: return "This request is not part of the device API."
        case let .confirmationRejected(message):
            if let message, !message.isEmpty { return "The device did not confirm the action: \(message)." }
            return "The device did not confirm the action."
        }
    }
}

/// Bounded HTTP access to one LAN device. Every response is size-limited
/// while it is received, redirects and authentication challenges are refused,
/// cookies and caches are disabled, and cancelling the calling task cancels
/// the URLSession task. Downloads stream to a file; nothing large is
/// assembled in memory.
///
/// One URLSession per instance; per-task state is routed by task identifier
/// because task delegates need iOS 15. Call `invalidate()` when the owning
/// session ends so in-flight transfers stop.
public final class LocalDeviceHTTP: @unchecked Sendable {
    public static let defaultResponseLimit = 1 << 20
    public static let allowedPathPrefixes = ["/v1/", "/config", "/orient"]

    public let address: LocalDeviceAddress
    private let session: URLSession
    private let router: TaskRouter
    /// Tests only: runs after a task is registered and before it is attached
    /// and resumed, to cancel inside that window.
    private let beforeAttach: (@Sendable () -> Void)?

    public convenience init(address: LocalDeviceAddress, configuration: URLSessionConfiguration = .ephemeral) {
        self.init(address: address, configuration: configuration, beforeAttach: nil)
    }

    init(address: LocalDeviceAddress, configuration: URLSessionConfiguration, beforeAttach: (@Sendable () -> Void)?) {
        self.address = address
        self.beforeAttach = beforeAttach
        let config = configuration.copy() as! URLSessionConfiguration
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpAdditionalHeaders = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 24 * 60 * 60
        config.waitsForConnectivity = false
        let router = TaskRouter()
        self.router = router
        session = URLSession(configuration: config, delegate: router, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Cancels every in-flight request and refuses new ones.
    public func invalidate() {
        let active = router.invalidateAll()
        session.invalidateAndCancel()
        for operation in active {
            operation.fail(CancellationError())
        }
    }

    // MARK: Requests

    /// Returns the response body (2xx only), bounded by `request.responseLimit`.
    public func data(_ request: LocalDeviceRequest) async throws -> Data {
        let urlRequest = try makeURLRequest(request)
        return try await run(.memory(limit: request.responseLimit), urlRequest: urlRequest, timeout: request.timeout)
            .data
    }

    public func json<T: Decodable>(_ type: T.Type, _ request: LocalDeviceRequest) async throws -> T {
        let data = try await data(request)
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw LocalDeviceAPIError.invalidResponse }
    }

    /// Sends the request and ignores a successful body.
    public func perform(_ request: LocalDeviceRequest) async throws {
        var bounded = request
        bounded.responseLimit = min(request.responseLimit, 64 * 1_024)
        _ = try await data(bounded)
    }

    /// Streams a 2xx body into `destination` (created or replaced). The file
    /// is removed on failure or cancellation. Returns the byte count.
    public func download(_ request: LocalDeviceRequest, to destination: URL,
                         progress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws -> Int64 {
        let urlRequest = try makeURLRequest(request)
        let result = try await run(.file(destination, limit: Int64(request.responseLimit), progress: progress),
                                   urlRequest: urlRequest, timeout: request.timeout)
        return result.bytes
    }

    /// Uploads `file` as the request body. Returns the bounded response body.
    public func upload(_ request: LocalDeviceRequest, fromFile file: URL,
                       progress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws -> Data {
        var urlRequest = try makeURLRequest(request)
        urlRequest.httpBody = nil
        return try await run(.memory(limit: request.responseLimit), urlRequest: urlRequest,
                             timeout: request.timeout, uploadFile: file, uploadProgress: progress).data
    }

    /// Requests a single-use destructive-action token (`/v1/confirmation`).
    /// Actions: `file_delete`, `package_remove`, `tweak_toggle`, `respring`.
    public func confirmationToken(action: String, target: String) async throws -> String {
        struct Body: Encodable { let action: String; let target: String }
        struct Reply: Decodable { let token: String?; let error: String? }
        let request = try LocalDeviceRequest.json("/v1/confirmation", body: Body(action: action, target: target),
                                                  responseLimit: 16 * 1_024)
        do {
            let reply = try await json(Reply.self, request)
            guard let token = reply.token, !token.isEmpty, token.utf8.count <= 512 else {
                throw LocalDeviceAPIError.confirmationRejected(reply.error)
            }
            return token
        } catch let LocalDeviceAPIError.http(_, message) {
            throw LocalDeviceAPIError.confirmationRejected(message)
        }
    }

    /// A WebSocket request to a device socket path (`/ws/term`).
    public func webSocketRequest(path: String, query: [(String, String)] = []) throws -> URLRequest {
        guard path == "/ws/term" else { throw LocalDeviceAPIError.pathNotAllowed }
        var request = URLRequest(url: try url(scheme: "ws", path: path, query: query))
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 15
        return request
    }

    public func url(for request: LocalDeviceRequest) throws -> URL {
        try url(scheme: "http", path: request.path, query: request.query)
    }

    // MARK: Internals

    @inline(__always)
    private static func isQueryUnreserved(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) // A-Z
            || (byte >= 0x61 && byte <= 0x7A) // a-z
            || (byte >= 0x30 && byte <= 0x39) // 0-9
            || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E // -._~
    }

    @inline(__always)
    private static func hexDigit(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? (0x30 &+ nibble) : (0x41 &+ (nibble &- 10))
    }

    private static func appendPercentEncoded(_ text: String, into out: inout [UInt8]) {
        for byte in text.utf8 {
            if isQueryUnreserved(byte) {
                out.append(byte)
            } else {
                out.append(0x25) // '%'
                out.append(hexDigit(byte >> 4))
                out.append(hexDigit(byte & 0x0F))
            }
        }
    }

    static func encodeQuery(_ items: [(String, String)]) -> String {
        guard !items.isEmpty else { return "" }
        var out: [UInt8] = []
        var estimated = items.count * 2
        for (k, v) in items { estimated += k.utf8.count + v.utf8.count }
        out.reserveCapacity(estimated + 16)
        for (index, pair) in items.enumerated() {
            if index > 0 { out.append(0x26) } // '&'
            appendPercentEncoded(pair.0, into: &out)
            out.append(0x3D) // '='
            appendPercentEncoded(pair.1, into: &out)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func url(scheme: String, path: String, query: [(String, String)]) throws -> URL {
        // Single-pass UTF-8 validation: starts with '/', printable ASCII > 0x20,
        // no '?', '#', or '..'.
        var prevDot = false
        var first = true
        for byte in path.utf8 {
            if first {
                guard byte == 0x2F else { throw LocalDeviceAPIError.pathNotAllowed } // '/'
                first = false
                continue
            }
            guard byte > 0x20, byte < 0x7F, byte != 0x3F, byte != 0x23 else { // '?', '#'
                throw LocalDeviceAPIError.pathNotAllowed
            }
            if byte == 0x2E { // '.'
                if prevDot { throw LocalDeviceAPIError.pathNotAllowed }
                prevDot = true
            } else {
                prevDot = false
            }
        }
        if first { throw LocalDeviceAPIError.pathNotAllowed }
        if scheme == "http" {
            guard Self.allowedPathPrefixes.contains(where: { path.hasPrefix($0) }) else {
                throw LocalDeviceAPIError.pathNotAllowed
            }
        }
        let host = address.displayAddress
        var bytes: [UInt8] = []
        bytes.reserveCapacity(scheme.utf8.count + 3 + host.utf8.count + path.utf8.count + (query.isEmpty ? 0 : 64))
        bytes.append(contentsOf: scheme.utf8)
        bytes.append(contentsOf: [0x3A, 0x2F, 0x2F]) // "://"
        bytes.append(contentsOf: host.utf8)
        bytes.append(contentsOf: path.utf8)
        if !query.isEmpty {
            bytes.append(0x3F) // '?'
            for (index, pair) in query.enumerated() {
                if index > 0 { bytes.append(0x26) } // '&'
                Self.appendPercentEncoded(pair.0, into: &bytes)
                bytes.append(0x3D) // '='
                Self.appendPercentEncoded(pair.1, into: &bytes)
            }
        }
        guard let url = URL(string: String(decoding: bytes, as: UTF8.self)) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        return url
    }

    private func makeURLRequest(_ request: LocalDeviceRequest) throws -> URLRequest {
        var urlRequest = URLRequest(url: try url(for: request))
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.httpShouldHandleCookies = false
        urlRequest.timeoutInterval = min(max(request.timeout, 1), 30)
        urlRequest.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        if let body = request.body {
            urlRequest.httpBody = body
            urlRequest.setValue(request.contentType ?? "application/octet-stream", forHTTPHeaderField: "Content-Type")
        } else if let contentType = request.contentType {
            urlRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return urlRequest
    }

    private func run(_ sink: TaskSink, urlRequest: URLRequest, timeout: TimeInterval,
                     uploadFile: URL? = nil,
                     uploadProgress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws -> TaskResult {
        if router.isInvalidated { throw CancellationError() }
        let operation = TaskOperation(sink: sink, expectedURL: urlRequest.url, isUpload: uploadFile != nil,
                                      uploadProgress: uploadProgress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TaskResult, Error>) in
                guard operation.install(continuation) else { return }
                let task: URLSessionTask
                if let uploadFile {
                    task = session.uploadTask(with: urlRequest, fromFile: uploadFile)
                } else {
                    task = session.dataTask(with: urlRequest)
                }
                guard router.register(operation, for: task) else {
                    task.cancel()
                    operation.fail(CancellationError())
                    return
                }
                beforeAttach?()
                // Cancellation or `invalidate()` may already have finished the
                // operation. Its task must then never start: a mutating
                // request would otherwise reach the device after the caller
                // was told it was cancelled.
                guard operation.attach(task, deadline: timeout) else {
                    router.unregister(task)
                    task.cancel()
                    return
                }
                task.resume()
            }
        } onCancel: {
            operation.fail(CancellationError())
        }
    }
}

// MARK: - Task plumbing

struct TaskResult: Sendable {
    var data: Data
    var bytes: Int64
}

enum TaskSink: Sendable {
    case memory(limit: Int)
    case file(URL, limit: Int64, progress: (@Sendable (Int64, Int64?) -> Void)?)
}

final class TaskOperation: @unchecked Sendable {
    private static let writeBufferCapacity = 256 * 1_024
    private static let progressInterval: TimeInterval = 0.05

    private let lock = NSLock()
    /// Guards `fd` and `writeBuffer` separately from `lock` so disk I/O never
    /// blocks state checks, cancellation, or deadline inspection.
    /// Lock ordering invariant: never acquire `lock` while holding `ioLock`.
    private let ioLock = NSLock()
    private let sink: TaskSink
    private let expectedURL: URL?
    private let isUpload: Bool
    private let uploadProgress: (@Sendable (Int64, Int64?) -> Void)?
    private var continuation: CheckedContinuation<TaskResult, Error>?
    private var task: URLSessionTask?
    private var deadline: DispatchWorkItem?
    private var finished = false
    private var status = 0
    private var expected: Int64?
    private var data = Data()
    private var bytes: Int64 = 0
    private var errorBody = Data()
    private var lastProgressAt: TimeInterval = 0
    private var lastReportedBytes: Int64 = -1

    // Guarded by `ioLock`.
    private var fd: Int32 = -1
    private var writeBuffer: [UInt8] = []

    init(sink: TaskSink, expectedURL: URL?, isUpload: Bool, uploadProgress: (@Sendable (Int64, Int64?) -> Void)?) {
        self.sink = sink
        self.expectedURL = expectedURL
        self.isUpload = isUpload
        self.uploadProgress = uploadProgress
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    @inline(__always)
    private static func monotonicSeconds() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) * 1e-9
    }

    /// False when the operation was cancelled before it started.
    func install(_ continuation: CheckedContinuation<TaskResult, Error>) -> Bool {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    private var idleLimit: TimeInterval = 20
    private var lastActivity: TimeInterval = 0
    private var resetsOnProgress: Bool {
        if case .file = sink { return true }
        return uploadProgress != nil || isUpload
    }

    /// False when the operation already finished (cancelled or invalidated);
    /// the caller must then cancel `task` and never resume it.
    func attach(_ task: URLSessionTask, deadline seconds: TimeInterval) -> Bool {
        let now = Self.monotonicSeconds()
        lock.lock()
        guard !finished else {
            lock.unlock()
            return false
        }
        self.task = task
        idleLimit = max(1, seconds)
        lastActivity = now
        lock.unlock()
        scheduleDeadline(after: max(1, seconds))
        return true
    }

    private func scheduleDeadline(after seconds: TimeInterval) {
        let item = DispatchWorkItem { [weak self] in self?.deadlineFired() }
        lock.lock()
        guard !finished else { lock.unlock(); return }
        deadline = item
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func deadlineFired() {
        let now = Self.monotonicSeconds()
        lock.lock()
        let remaining = resetsOnProgress ? idleLimit - (now - lastActivity) : 0
        lock.unlock()
        if remaining > 0.05 { scheduleDeadline(after: remaining) }
        else { fail(URLError(.timedOut)) }
    }

    func response(_ response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse,
              http.url?.host == expectedURL?.host, http.url?.port == expectedURL?.port else {
            fail(LocalDeviceAPIError.invalidResponse)
            return .cancel
        }
        if (300..<400).contains(http.statusCode) {
            fail(LocalDeviceAPIError.redirect)
            return .cancel
        }
        let now = Self.monotonicSeconds()
        lock.lock()
        guard !finished else { lock.unlock(); return .cancel }
        status = http.statusCode
        expected = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
        let ok = (200..<300).contains(status)
        var failure: Error?
        var fileURLToOpen: URL?
        var initialProgress: ((Int64, Int64?) -> Void)?
        let expectedBytes = expected
        if ok {
            switch sink {
            case let .memory(limit):
                if let expected, expected > Int64(limit) { failure = LocalDeviceAPIError.responseTooLarge }
                else if let expected, expected > 0 { data.reserveCapacity(Int(expected)) }
            case let .file(url, limit, progress):
                if let expected, expected > limit { failure = LocalDeviceAPIError.responseTooLarge; break }
                fileURLToOpen = url
                initialProgress = progress
                lastProgressAt = now
                lastReportedBytes = 0
            }
        }
        lock.unlock()

        if let url = fileURLToOpen {
            let openedFD = openDownloadFile(at: url)
            if openedFD >= 0 {
                let reserveSize: Int
                if let expectedBytes, expectedBytes > 0 {
                    reserveSize = Int(min(expectedBytes, Int64(Self.writeBufferCapacity)))
                } else {
                    reserveSize = Self.writeBufferCapacity
                }
                var stillAlive = false
                lock.lock()
                stillAlive = !finished
                lock.unlock()
                if stillAlive {
                    ioLock.lock()
                    // Re-check finished isn't needed if we check whether finish already ran after unlocking,
                    // so double-check under lock after installing or close if finished raced.
                    fd = openedFD
                    writeBuffer.reserveCapacity(reserveSize)
                    ioLock.unlock()
                    let racedFinish: Bool = {
                        lock.lock(); defer { lock.unlock() }
                        return finished
                    }()
                    if racedFinish {
                        closeFileLocked(flush: false)
                        try? FileManager.default.removeItem(at: url)
                        return .cancel
                    }
                } else {
                    Darwin.close(openedFD)
                    try? FileManager.default.removeItem(at: url)
                    return .cancel
                }
            } else {
                failure = CocoaError(.fileWriteUnknown)
            }
        }

        if let failure {
            fail(failure)
            return .cancel
        }
        initialProgress?(0, expectedBytes)
        return .allow
    }

    func receive(_ chunk: Data) {
        let now = Self.monotonicSeconds()
        lock.lock()
        guard !finished else { lock.unlock(); return }
        lastActivity = now
        var failure: Error?
        var shouldWriteFile = false
        var report: (@Sendable (Int64, Int64?) -> Void)?
        if !(200..<300).contains(status) {
            if errorBody.count + chunk.count <= 8 * 1_024 { errorBody.append(chunk) }
        } else {
            switch sink {
            case let .memory(limit):
                if chunk.count > limit - data.count { failure = LocalDeviceAPIError.responseTooLarge }
                else { data.append(chunk) }
            case let .file(_, limit, progress):
                if Int64(chunk.count) > limit - bytes {
                    failure = LocalDeviceAPIError.responseTooLarge
                } else {
                    bytes += Int64(chunk.count)
                    shouldWriteFile = true
                    if let progress, now - lastProgressAt >= Self.progressInterval {
                        lastProgressAt = now
                        lastReportedBytes = bytes
                        report = progress
                    }
                }
            }
        }
        let total = bytes
        let expected = expected
        lock.unlock()

        if let failure {
            fail(failure)
            return
        }

        if shouldWriteFile, !chunk.isEmpty {
            if let ioError = writeChunkBuffered(chunk) {
                fail(ioError)
                return
            }
        }
        report?(total, expected)
    }

    func sent(_ total: Int64, of expected: Int64) {
        let now = Self.monotonicSeconds()
        let report: (@Sendable (Int64, Int64?) -> Void)?
        lock.lock()
        lastActivity = now
        if let progress = uploadProgress,
           (expected > 0 && total >= expected) || now - lastProgressAt >= Self.progressInterval {
            lastProgressAt = now
            report = progress
        } else {
            report = nil
        }
        lock.unlock()
        report?(total, expected > 0 ? expected : nil)
    }

    func complete(_ error: Error?) {
        if let error {
            let nsError = error as NSError
            fail(nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
                 ? CancellationError() : error)
            return
        }
        lock.lock()
        let status = status
        let errorBody = errorBody
        let total = bytes
        let expectedBytes = expected
        let shouldReportFinal: (@Sendable (Int64, Int64?) -> Void)?
        if (200..<300).contains(status),
           case let .file(_, _, progress) = sink,
           let progress, lastReportedBytes < total {
            lastReportedBytes = total
            shouldReportFinal = progress
        } else {
            shouldReportFinal = nil
        }
        lock.unlock()
        guard status != 0 else { fail(LocalDeviceAPIError.invalidResponse); return }
        guard (200..<300).contains(status) else {
            fail(LocalDeviceAPIError.http(status: status, message: Self.errorMessage(errorBody)))
            return
        }
        if case .file = sink {
            if let flushError = closeFileLocked(flush: true) {
                fail(flushError)
                return
            }
            shouldReportFinal?(total, expectedBytes)
        }
        finish(.success(()))
    }

    func fail(_ error: Error) {
        finish(.failure(error))
    }

    private func finish(_ outcome: Result<Void, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        let task = task
        self.task = nil
        deadline?.cancel()
        deadline = nil
        let payload = data
        data = Data()
        let total = bytes
        let sink = sink
        lock.unlock()
        _ = closeFileLocked(flush: false)
        var result: Result<TaskResult, Error>
        switch outcome {
        case .success:
            result = .success(TaskResult(data: payload, bytes: total))
        case let .failure(error):
            task?.cancel()
            if case let .file(url, _, _) = sink { try? FileManager.default.removeItem(at: url) }
            result = .failure(error)
        }
        if case .success = result, case .memory = sink {
            result = .success(TaskResult(data: payload, bytes: Int64(payload.count)))
        }
        continuation?.resume(with: result)
    }

    private func openDownloadFile(at url: URL) -> Int32 {
        _ = Darwin.unlink(url.path)
        let opened = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard opened >= 0 else { return -1 }
        if Darwin.fchmod(opened, 0o600) != 0 {
            Darwin.close(opened)
            _ = Darwin.unlink(url.path)
            return -1
        }
        return opened
    }

    private func writeChunkBuffered(_ chunk: Data) -> Error? {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard fd >= 0 else { return nil }
        if chunk.count >= Self.writeBufferCapacity {
            if !writeBuffer.isEmpty {
                if let err = flushBufferAlreadyLocked() { return err }
            }
            return chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return nil }
                return Self.writeAll(fd: fd, base: base, count: raw.count)
            }
        }
        if writeBuffer.count + chunk.count > Self.writeBufferCapacity {
            if let err = flushBufferAlreadyLocked() { return err }
        }
        chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            writeBuffer.append(contentsOf: UnsafeBufferPointer(start: base, count: raw.count))
        }
        return nil
    }

    @discardableResult
    private func closeFileLocked(flush: Bool) -> Error? {
        ioLock.lock()
        defer { ioLock.unlock() }
        var flushError: Error?
        if fd >= 0 {
            if flush, !writeBuffer.isEmpty {
                flushError = flushBufferAlreadyLocked()
            }
            Darwin.close(fd)
            fd = -1
        }
        writeBuffer.removeAll(keepingCapacity: false)
        return flushError
    }

    private func flushBufferAlreadyLocked() -> Error? {
        guard !writeBuffer.isEmpty, fd >= 0 else { return nil }
        let error: Error? = writeBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return Self.writeAll(fd: fd, base: base, count: raw.count)
        }
        writeBuffer.removeAll(keepingCapacity: true)
        return error
    }

    private static func writeAll(fd: Int32, base: UnsafeRawPointer, count: Int) -> Error? {
        var written = 0
        while written < count {
            let n = Darwin.write(fd, base.advanced(by: written), count - written)
            if n > 0 {
                written += n
            } else if n < 0 {
                if errno == EINTR { continue }
                return POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            } else {
                return CocoaError(.fileWriteUnknown)
            }
        }
        return nil
    }

    static func errorMessage(_ body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let message = object["error"] as? String {
            return String(message.prefix(160))
        }
        return nil
    }
}

final class TaskRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var operations: [Int: TaskOperation] = [:]
    private var invalidated = false

    var isInvalidated: Bool {
        lock.lock(); defer { lock.unlock() }
        return invalidated
    }

    func register(_ operation: TaskOperation, for task: URLSessionTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !invalidated else { return false }
        operations[task.taskIdentifier] = operation
        return true
    }

    func unregister(_ task: URLSessionTask) {
        _ = operation(for: task, remove: true)
    }

    func invalidateAll() -> [TaskOperation] {
        lock.lock(); defer { lock.unlock() }
        invalidated = true
        let active = Array(operations.values)
        operations.removeAll()
        return active
    }

    private func operation(for task: URLSessionTask, remove: Bool = false) -> TaskOperation? {
        lock.lock(); defer { lock.unlock() }
        return remove ? operations.removeValue(forKey: task.taskIdentifier) : operations[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let operation = operation(for: dataTask) else { completionHandler(.cancel); return }
        completionHandler(operation.response(response))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        operation(for: dataTask)?.receive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        operation(for: task)?.sent(totalBytesSent, of: totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        operation(for: task, remove: true)?.complete(error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
        operation(for: task)?.fail(LocalDeviceAPIError.redirect)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
