import Foundation

/// `TerminalTransport` over `URLSessionWebSocketTask` (iOS 13). Each
/// transport has its own ephemeral session: no cookies, cache or
/// credentials, redirects and authentication challenges refused. The
/// session is invalidated when the transport is cancelled or released.
@MainActor
public final class URLSessionTerminalTransport: TerminalTransport {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var events: (@MainActor (TerminalTransportEvent) -> Void)?
    private var cancelled = false

    public static func make(_ request: URLRequest, maximumMessageSize: Int) -> TerminalTransport {
        URLSessionTerminalTransport(request: request, maximumMessageSize: maximumMessageSize)
    }

    init(request: URLRequest, maximumMessageSize: Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        let relay = Relay()
        let delegate = SocketDelegate { event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { relay.transport?.deliver(event) }
            }
        }
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = maximumMessageSize
        relay.transport = self
    }

    deinit {
        // Releasing an open transport still hangs up the device shell.
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    public func start(_ events: @escaping @MainActor (TerminalTransportEvent) -> Void) {
        guard !cancelled else { return }
        self.events = events
        task.resume()
    }

    public func send(_ data: Data, completion: @escaping @MainActor (Bool) -> Void) {
        guard !cancelled else { return }
        task.send(.data(data)) { [weak self] error in
            let ok = error == nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.cancelled else { return }
                    completion(ok)
                }
            }
        }
    }

    public func receive(_ completion: @escaping @MainActor (Data?) -> Void) {
        guard !cancelled else { return }
        task.receive { [weak self] result in
            let bytes: Data?
            switch result {
            case let .success(.data(data)): bytes = data
            // The bridge sends binary frames; text is accepted as its UTF-8 bytes.
            case let .success(.string(text)): bytes = Data(text.utf8)
            case .success: bytes = Data()
            case .failure: bytes = nil
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.cancelled else { return }
                    completion(bytes)
                }
            }
        }
    }

    public func cancel() {
        guard !cancelled else { return }
        cancelled = true
        events = nil
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    fileprivate func deliver(_ event: SocketDelegate.Event) {
        guard !cancelled, let events else { return }
        switch event {
        case .opened:
            events(.opened)
        case let .closed(code):
            events(code == .normalClosure || code == .goingAway ? .closed : .failed(.connectionLost))
        case let .completed(error, status):
            if let status, !(200..<300).contains(status), status != 101 {
                events(.failed(.refused(status: status)))
            } else if let error {
                events(.failed(Self.failure(for: error)))
            } else {
                events(.closed)
            }
        }
    }

    static func failure(for error: Error) -> TerminalSocketFailure {
        guard let error = error as? URLError else { return .unreachable }
        switch error.code {
        case .timedOut: return .timedOut
        case .networkConnectionLost: return .connectionLost
        case .badServerResponse, .cannotParseResponse: return .protocolViolation
        default: return .unreachable
        }
    }
}

/// Lets the session delegate reach its transport without retaining it.
@MainActor
private final class Relay {
    weak var transport: URLSessionTerminalTransport?
}

/// URLSession delegate for one transport. Its only state is the event sink.
private final class SocketDelegate: NSObject, URLSessionWebSocketDelegate, Sendable {
    enum Event: Sendable {
        case opened
        case closed(URLSessionWebSocketTask.CloseCode)
        case completed(Error?, status: Int?)
    }

    private let onEvent: @Sendable (Event) -> Void

    init(onEvent: @escaping @Sendable (Event) -> Void) {
        self.onEvent = onEvent
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        onEvent(.opened)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        onEvent(.closed(closeCode))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        onEvent(.completed(error, status: status))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
