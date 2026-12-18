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

    public init(address: LocalDeviceAddress, configuration: URLSessionConfiguration = .ephemeral) {
        self.address = address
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

    /// RFC 3986 unreserved characters only, matching `encodeURIComponent`
    /// (`+`, `&`, `=` and `/` in a value are always escaped).
    static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func encodeQuery(_ items: [(String, String)]) -> String {
        items.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? ""
            let v = value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? ""
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    private func url(scheme: String, path: String, query: [(String, String)]) throws -> URL {
        guard path.hasPrefix("/"), !path.contains("?"), !path.contains("#"), !path.contains(".."),
              path.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7f }) else {
            throw LocalDeviceAPIError.pathNotAllowed
        }
        if scheme == "http" {
            guard Self.allowedPathPrefixes.contains(where: { path.hasPrefix($0) }) else {
                throw LocalDeviceAPIError.pathNotAllowed
            }
        }
        var text = "\(scheme)://\(address.displayAddress)\(path)"
        if !query.isEmpty { text += "?" + Self.encodeQuery(query) }
        guard let url = URL(string: text) else { throw LocalDeviceAPIError.pathNotAllowed }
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
                operation.attach(task, deadline: timeout)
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
    private let lock = NSLock()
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
    private var handle: FileHandle?
    private var errorBody = Data()

    init(sink: TaskSink, expectedURL: URL?, isUpload: Bool, uploadProgress: (@Sendable (Int64, Int64?) -> Void)?) {
        self.sink = sink
        self.expectedURL = expectedURL
        self.isUpload = isUpload
        self.uploadProgress = uploadProgress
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

    func attach(_ task: URLSessionTask, deadline seconds: TimeInterval) {
        lock.lock()
        self.task = task
        idleLimit = max(1, seconds)
        lastActivity = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        scheduleDeadline(after: max(1, seconds))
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
        lock.lock()
        let remaining = resetsOnProgress
            ? idleLimit - (ProcessInfo.processInfo.systemUptime - lastActivity) : 0
        lock.unlock()
        if remaining > 0.05 { scheduleDeadline(after: remaining) }
        else { fail(URLError(.timedOut)) }
    }

    private func touchLocked() {
        lastActivity = ProcessInfo.processInfo.systemUptime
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
        lock.lock()
        guard !finished else { lock.unlock(); return .cancel }
        status = http.statusCode
        expected = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
        let ok = (200..<300).contains(status)
        var failure: Error?
        var initialProgress: ((Int64, Int64?) -> Void)?
        let expectedBytes = expected
        if ok {
            switch sink {
            case let .memory(limit):
                if let expected, expected > Int64(limit) { failure = LocalDeviceAPIError.responseTooLarge }
                else if let expected, expected > 0 { data.reserveCapacity(Int(expected)) }
            case let .file(url, limit, progress):
                if let expected, expected > limit { failure = LocalDeviceAPIError.responseTooLarge; break }
                let manager = FileManager.default
                try? manager.removeItem(at: url)
                if manager.createFile(atPath: url.path, contents: nil,
                                      attributes: [.posixPermissions: 0o600]),
                   let handle = try? FileHandle(forWritingTo: url) {
                    self.handle = handle
                    initialProgress = progress
                } else {
                    failure = CocoaError(.fileWriteUnknown)
                }
            }
        }
        lock.unlock()
        if let failure {
            fail(failure)
            return .cancel
        }
        initialProgress?(0, expectedBytes)
        return .allow
    }

    func receive(_ chunk: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        touchLocked()
        var failure: Error?
        var report: (@Sendable (Int64, Int64?) -> Void)?
        if !(200..<300).contains(status) {
            if errorBody.count + chunk.count <= 8 * 1_024 { errorBody.append(chunk) }
        } else {
            switch sink {
            case let .memory(limit):
                if chunk.count > limit - data.count { failure = LocalDeviceAPIError.responseTooLarge }
                else { data.append(chunk) }
            case let .file(_, limit, progress):
                if Int64(chunk.count) > limit - bytes { failure = LocalDeviceAPIError.responseTooLarge }
                else {
                    do {
                        if #available(iOS 13.4, macOS 10.15.4, *) { try handle?.write(contentsOf: chunk) }
                        else { handle?.write(chunk) }
                        bytes += Int64(chunk.count)
                        report = progress
                    } catch { failure = error }
                }
            }
        }
        let total = bytes
        let expected = expected
        lock.unlock()
        if let failure { fail(failure) }
        report?(total, expected)
    }

    func sent(_ total: Int64, of expected: Int64) {
        lock.lock()
        touchLocked()
        lock.unlock()
        uploadProgress?(total, expected > 0 ? expected : nil)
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
        lock.unlock()
        guard status != 0 else { fail(LocalDeviceAPIError.invalidResponse); return }
        guard (200..<300).contains(status) else {
            fail(LocalDeviceAPIError.http(status: status, message: Self.errorMessage(errorBody)))
            return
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
        let handle = handle
        self.handle = nil
        let payload = data
        data = Data()
        let total = bytes
        let sink = sink
        lock.unlock()
        try? handle?.close()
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
