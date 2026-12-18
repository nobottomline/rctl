import Foundation

/// Where a bounded request receives its URLSession delegate callbacks.
enum RequestDelegation: Sendable {
    /// Task-local delegate on the injected session (iOS 15 / macOS 12 and later).
    case taskDelegate
    /// Dedicated per-request session built from the injected session's
    /// configuration. Used before iOS 15, and by tests to exercise that path.
    case dedicatedSession

    static var preferred: RequestDelegation {
        if #available(iOS 15, macOS 12, *) { return .taskDelegate }
        return .dedicatedSession
    }
}

/// Where a successful (2xx) response body goes.
enum ResponseDestination: Sendable {
    /// Collected in memory, up to the request limit.
    case memory
    /// Streamed to a file the caller owns, up to the request limit, so large
    /// downloads never sit in memory. Error bodies stay in memory with their
    /// own small bound. A failed transfer removes the partial file.
    case file(URL)
}

/// Task-local delegate preserves the injected session while bounding decoded
/// response bytes and preventing signed requests from following redirects.
/// Before iOS 15 the same delegate drives a dedicated session that reuses the
/// injected configuration and is invalidated on every terminal path, because
/// a session retains its delegate until invalidation.
final class BoundedControllerRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Response = (Data, HTTPURLResponse)
    /// Error bodies are short JSON envelopes; anything longer is not one.
    static let errorBodyLimit = 64 * 1024

    private let lock = NSLock()
    private let session: URLSession
    private let request: URLRequest
    private let limit: Int
    private let delegation: RequestDelegation
    private let deadline: TimeInterval
    private let destination: ResponseDestination
    private var task: URLSessionDataTask?
    private var dedicatedSession: URLSession?
    private var continuation: CheckedContinuation<Response, Error>?
    private var cancelled = false
    private var data = Data()
    private var response: HTTPURLResponse?
    private var timeout: DispatchSourceTimer?
    /// Open while a successful body streams to `destination`.
    private var output: OutputStream?
    /// This request opened `destination` for writing, so a failure must delete
    /// it. Tracked apart from `output`, which `finish` clears before cleanup.
    private var wroteFile = false
    private var written = 0

    init(session: URLSession, request: URLRequest, limit: Int,
         delegation: RequestDelegation = .preferred, deadline: TimeInterval = 20,
         destination: ResponseDestination = .memory) {
        self.session = session
        self.request = request
        self.limit = limit
        self.delegation = delegation
        self.deadline = deadline
        self.destination = destination
    }

    func start(_ continuation: CheckedContinuation<Response, Error>) {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        var request = request
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let task: URLSessionDataTask
        if #available(iOS 15, macOS 12, *), delegation == .taskDelegate {
            task = session.dataTask(with: request)
            task.delegate = self
        } else {
            let dedicated = URLSession(configuration: session.configuration, delegate: self, delegateQueue: nil)
            dedicatedSession = dedicated
            task = dedicated.dataTask(with: request)
        }
        self.task = task
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + deadline)
        timer.setEventHandler { [weak self] in
            self?.finish(.failure(URLError(.timedOut)))
        }
        self.timeout = timer
        // Resume before releasing `lock` so a concurrent `cancel()`/`finish()`
        // can never cancel and release a still-suspended DispatchSourceTimer.
        timer.resume()
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Response, Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        let task = task
        self.task = nil
        let dedicatedSession = dedicatedSession
        self.dedicatedSession = nil
        timeout?.cancel()
        timeout = nil
        data.removeAll()
        let output = output
        self.output = nil
        // Only the first terminal path decides: a delivered success hands the
        // file to the caller, and a later cancel must not delete it.
        var removesFile = false
        if case .failure = result { removesFile = wroteFile }
        wroteFile = false
        lock.unlock()
        output?.close()
        if removesFile, case let .file(url) = destination {
            // A partial package must never look like a finished one.
            try? FileManager.default.removeItem(at: url)
        }
        task?.cancel()
        dedicatedSession?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              !(300..<400).contains(http.statusCode) else {
            finish(.failure(ControllerClientError.invalidResponse))
            completionHandler(.cancel)
            return
        }
        let streams = (200..<300).contains(http.statusCode) && destination.isFile
        guard response.expectedContentLength <= (streams || !destination.isFile ? limit : Self.errorBodyLimit) else {
            finish(.failure(ControllerClientError.responseTooLarge))
            completionHandler(.cancel)
            return
        }
        lock.lock()
        // A cancel or deadline that already finished must not leave a file
        // behind: the file is opened only while the request is still live.
        guard !cancelled, continuation != nil else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        if streams, case let .file(url) = destination {
            wroteFile = true
            guard let stream = Self.openOutput(url) else {
                lock.unlock()
                finish(.failure(CocoaError(.fileWriteUnknown)))
                completionHandler(.cancel)
                return
            }
            output = stream
        } else if response.expectedContentLength > 0 {
            let bound = destination.isFile ? Self.errorBodyLimit : limit
            data.reserveCapacity(min(Int(response.expectedContentLength), bound))
        }
        self.response = http
        lock.unlock()
        completionHandler(.allow)
    }

    /// Opens `url` for writing from the start. A missing file (the caller's
    /// was removed after a failed attempt) is created owner-only first; it
    /// inherits the data protection class of its directory.
    private static func openOutput(_ url: URL) -> OutputStream? {
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let stream = OutputStream(url: url, append: false) else { return nil }
        stream.open()
        guard stream.streamStatus != .error else {
            stream.close()
            return nil
        }
        return stream
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        if let output {
            var failure: Error?
            if chunk.count > limit - written {
                failure = ControllerClientError.responseTooLarge
            } else if Self.write(chunk, to: output) {
                written += chunk.count
            } else {
                // Read while the lock still keeps `finish` from closing the stream.
                failure = output.streamError ?? CocoaError(.fileWriteUnknown)
            }
            lock.unlock()
            if let failure { finish(.failure(failure)) }
            return
        }
        let bound = destination.isFile ? Self.errorBodyLimit : limit
        let oversized = chunk.count > bound - data.count
        if !oversized { data.append(chunk) }
        lock.unlock()
        if oversized { finish(.failure(ControllerClientError.responseTooLarge)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        let activeTask = self.task
        self.task = nil
        let dedicatedSession = self.dedicatedSession
        self.dedicatedSession = nil
        timeout?.cancel()
        timeout = nil
        let payload = data
        data = Data()
        let output = self.output
        self.output = nil
        let result: Result<Response, Error>
        if let error { result = .failure(error) }
        else if let response { result = .success((payload, response)) }
        else { result = .failure(ControllerClientError.invalidResponse) }
        var removesFile = false
        if case .failure = result { removesFile = wroteFile }
        wroteFile = false
        lock.unlock()

        output?.close()
        if removesFile, case let .file(url) = destination {
            try? FileManager.default.removeItem(at: url)
        }
        activeTask?.cancel()
        dedicatedSession?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    /// Signed admin reads already send `Cache-Control: no-store` and ignore
    /// the local cache; refusing to store the answer covers a relay or proxy
    /// that omits the header.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    willCacheResponse proposedResponse: CachedURLResponse,
                    completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(.failure(ControllerClientError.invalidResponse))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    /// Writes the whole chunk; `OutputStream` may accept fewer bytes per call.
    private static func write(_ chunk: Data, to stream: OutputStream) -> Bool {
        chunk.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
            guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let count = stream.write(base + offset, maxLength: buffer.count - offset)
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}

private extension ResponseDestination {
    var isFile: Bool {
        if case .file = self { return true }
        return false
    }
}
