import Foundation
import RctlRealtime
import RctlTerminal

/// The PTY the terminal screen talks to: the device shell over the LAN
/// bridge or the relay's terminal channel, or the in-memory demo shell.
@MainActor
protocol TerminalConnection: AnyObject {
    var state: TerminalSocket.State { get }
    var onStateChange: ((TerminalSocket.State) -> Void)? { get set }
    /// Output became available after none was waiting.
    var onOutput: (() -> Void)? { get set }

    func connect(size: TerminalGridSize)
    func close()
    /// False when the input was not accepted (not open, or the send queue is full).
    @discardableResult func send(_ bytes: [UInt8]) -> Bool
    func resize(_ size: TerminalGridSize)
    func drainOutput(maxBytes: Int) -> [Data]
    /// True when more buffered bytes remain after a drain.
    var hasPendingOutput: Bool { get }
    /// Explains the latest `.failed` state better than its generic failure
    /// (a refused open, a cancelled confirmation), or nil.
    var failureDetail: String? { get }
}

extension TerminalConnection {
    var hasPendingOutput: Bool { false }
    var failureDetail: String? { nil }
}

/// The device's root PTY over `/ws/term` on the trusted LAN. Relay sessions
/// never construct one: they use `RelayTerminalConnection` over the
/// `controller-terminal` channel, never an HTTP tunnel.
@MainActor
final class LiveTerminalConnection: TerminalConnection {
    private let http: LocalDeviceHTTP
    private let socket: TerminalSocket
    /// Set when the request could not even be formed; cleared by the next connect.
    private var requestFailure: TerminalSocketFailure?

    var state: TerminalSocket.State { requestFailure.map { .failed($0) } ?? socket.state }
    var onStateChange: ((TerminalSocket.State) -> Void)? {
        get { socket.onStateChange }
        set { socket.onStateChange = newValue }
    }
    var onOutput: (() -> Void)? {
        get { socket.onInbound }
        set { socket.onInbound = newValue }
    }

    init(http: LocalDeviceHTTP, socket: TerminalSocket = TerminalSocket()) {
        self.http = http
        self.socket = socket
    }

    func connect(size: TerminalGridSize) {
        let request: URLRequest
        do {
            request = try http.webSocketRequest(path: "/ws/term", query: [
                ("cols", String(size.columns)), ("rows", String(size.rows)),
            ])
        } catch {
            requestFailure = .unreachable
            onStateChange?(state)
            return
        }
        requestFailure = nil
        socket.connect(request, size: size)
    }

    func close() { socket.close() }
    func send(_ bytes: [UInt8]) -> Bool { socket.send(input: bytes) }
    func resize(_ size: TerminalGridSize) { socket.resize(size) }
    func drainOutput(maxBytes: Int) -> [Data] { socket.drainInbound(maxBytes: maxBytes) }
    var hasPendingOutput: Bool { socket.inboundBytes > 0 }
}

extension TerminalSocket.State {
    var isLive: Bool { self == .open }
    var isActive: Bool { self == .open || self == .connecting }
}

extension TerminalSocketFailure {
    var message: String {
        switch self {
        case .unreachable: "The device did not answer. Check that it is on this network and rctl is running."
        case .timedOut: "The device took too long to answer."
        case let .refused(status) where status == 404: "This device's rctl version has no terminal."
        case .refused: "The device refused the terminal connection."
        case .connectionLost: "The connection to the device was lost."
        case .protocolViolation: "The device sent data the terminal does not accept."
        }
    }
}
