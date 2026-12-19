import Foundation
import RctlRealtime
import RctlTerminal

/// The device's root shell over the relay (protocol/datachannel/controller-terminal-v1.md).
///
/// Opening, in order:
/// 1. LocalAuthentication (Face ID, Touch ID or passcode) for this open only;
///    cancelling or failing it ends the attempt before anything reaches the device.
/// 2. Wait for an earlier `terminal.close` of this connection to finish, then
///    attach to the screen peer's `controller-terminal` channel, so output
///    the new shell prints at once is kept.
/// 3. `confirmation.issue` for `terminal.open {cols, rows}`, then
///    `terminal.open` with that single-use token.
/// 4. `TerminalSocket` runs the LAN `/ws/term` framing over the channel.
///
/// Closing (the screen, the app moving to the background, the session
/// ending) detaches from the channel at once and sends `terminal.close`, so
/// the device hangs up the shell. Reconnecting is a new open, with a new
/// LocalAuthentication prompt and a new token. Nothing here falls back to any
/// other route; the relay and the device enforce the scope again.
@MainActor
final class RelayTerminalConnection: TerminalConnection {
    private enum Phase: Equatable {
        case idle
        /// Authenticating, attaching and opening the shell.
        case preparing
        /// The socket runs over the channel; its state is the connection's.
        case socket
        case closed
        case failed(TerminalSocketFailure)
    }

    private let operations: ControllerOperationsClient
    private let channel: RemoteTerminalChannel
    private let authentication: DeviceOwnerAuthenticating
    private let deviceName: String
    private let isAvailable: @MainActor () -> Bool
    private let socket: TerminalSocket
    private let attachmentLimits: ControllerTerminalAttachment.Limits

    private var phase: Phase = .idle
    private var published: TerminalSocket.State = .idle
    private var generation = 0
    private var opening: Task<Void, Never>?
    private var closing: Task<Void, Never>?
    private var transport: RelayTerminalTransport?
    /// The device may have a shell for this connection: `terminal.open` was
    /// sent and no exit or close has been seen since.
    private var shellRequested = false
    private var size = TerminalGridSize(columns: 80, rows: 24)

    private(set) var failureDetail: String?
    var onStateChange: ((TerminalSocket.State) -> Void)?
    var onOutput: (() -> Void)? {
        get { socket.onInbound }
        set { socket.onInbound = newValue }
    }

    var state: TerminalSocket.State {
        switch phase {
        case .idle: .idle
        case .preparing: .connecting
        case .socket: socket.state
        case .closed: .closed
        case let .failed(failure): .failed(failure)
        }
    }

    init(operations: ControllerOperationsClient, channel: RemoteTerminalChannel,
         authentication: DeviceOwnerAuthenticating, deviceName: String,
         isAvailable: @escaping @MainActor () -> Bool,
         socket: TerminalSocket = TerminalSocket(),
         attachmentLimits: ControllerTerminalAttachment.Limits = RelayTerminalTransport.defaultLimits) {
        self.operations = operations
        self.channel = channel
        self.authentication = authentication
        self.deviceName = deviceName
        self.isAvailable = isAvailable
        self.socket = socket
        self.attachmentLimits = attachmentLimits
        socket.onStateChange = { [weak self] state in self?.socketChanged(state) }
    }

    deinit {
        opening?.cancel()
    }

    // MARK: TerminalConnection

    func connect(size: TerminalGridSize) {
        guard !state.isActive else { return }
        generation += 1
        let attempt = generation
        self.size = size
        failureDetail = nil
        phase = .preparing
        publish()
        opening = Task { [weak self] in await self?.open(attempt) }
    }

    func close() {
        generation += 1
        opening?.cancel()
        opening = nil
        let wasActive = state.isActive
        if phase == .socket { socket.close() }
        transport?.cancel()
        transport = nil
        closeShell()
        if wasActive { phase = .closed }
        publish()
    }

    @discardableResult
    func send(_ bytes: [UInt8]) -> Bool {
        phase == .socket ? socket.send(input: bytes) : false
    }

    func resize(_ next: TerminalGridSize) {
        size = next
        if phase == .socket { socket.resize(next) }
    }

    func drainOutput(maxBytes: Int) -> [Data] { socket.drainInbound(maxBytes: maxBytes) }
    var hasPendingOutput: Bool { socket.inboundBytes > 0 }

    // MARK: Opening

    private func open(_ attempt: Int) async {
        let result = await authentication.authenticate(reason: "open a root shell on “\(deviceName)”", requiringPasscode: true)
        guard attempt == generation else { return }
        switch result {
        case .authorized: break
        case .cancelled: return fail("Confirm it is you to open the shell.")
        case let .failed(message): return fail(message)
        }
        // The previous shell's exit must not reach the new attachment.
        await closing?.value
        guard attempt == generation else { return }
        guard isAvailable(), let transport = RelayTerminalTransport.attach(to: channel, limits: attachmentLimits) else {
            return fail("The terminal channel is not open. Reconnect the session and try again.")
        }
        self.transport = transport
        shellRequested = true
        do {
            try await operations.openTerminal(columns: size.columns, rows: size.rows)
        } catch {
            // A close during the request already cleaned up and hung up.
            guard attempt == generation else { return }
            transport.cancel()
            self.transport = nil
            if Self.mayHaveOpened(error) {
                closeShell()
            } else {
                shellRequested = false
            }
            return fail(Self.message(for: error))
        }
        guard attempt == generation else { return }
        opening = nil
        phase = .socket
        socket.connect(using: transport, size: size)
        publish()
    }

    private func fail(_ message: String) {
        opening = nil
        failureDetail = message
        phase = .failed(.unreachable)
        publish()
    }

    /// Sends `terminal.close` once for a shell this connection may own. It
    /// outlives the screen, so the device hangs up even when the screen closed.
    private func closeShell() {
        guard shellRequested else { return }
        shellRequested = false
        let operations = operations
        let previous = closing
        closing = Task {
            await previous?.value
            try? await operations.closeTerminal()
        }
    }

    private func socketChanged(_ next: TerminalSocket.State) {
        guard phase == .socket else { return }
        switch next {
        case .closed:
            // The shell exited (the device reaped it) or this side closed it.
            if transport?.ending != nil { shellRequested = false }
            transport = nil
        case .failed:
            switch transport?.ending {
            case .overflow?: failureDetail = "The terminal fell behind the device output. Reconnect to continue."
            case .closed?: failureDetail = "The terminal channel closed. Reconnect the session and try again."
            default: break
            }
            transport = nil
            closeShell()
        case .idle, .connecting, .open:
            break
        }
        publish()
    }

    private func publish() {
        let current = state
        guard current != published else { return }
        published = current
        onStateChange?(current)
    }

    // MARK: Errors

    /// Whether the device may hold a shell for this session after `error`,
    /// so `terminal.close` must follow. `terminal_already_open` means one is
    /// still alive from an earlier open: hanging it up lets the next attempt
    /// succeed. Other refusals and unsent requests started nothing.
    private static func mayHaveOpened(_ error: Error) -> Bool {
        switch error as? ControllerOperationError {
        case .refused(.terminalAlreadyOpen)?: true
        case .refused?, .unrecognized?, .invalidReply?, .congested?: false
        case .channelClosed?, .timedOut?, nil: true
        }
    }

    static func message(for error: Error) -> String {
        guard let error = error as? ControllerOperationError else {
            return "The device could not open a shell. Try again."
        }
        switch error.code {
        case .terminalLimit?: return "The device already runs as many root shells as it allows. Close one and try again."
        case .terminalAlreadyOpen?: return "The previous shell was still closing. Try again."
        case .permissionDenied?: return "This controller is not allowed to use the terminal."
        case .operationUnavailable?, .unknownOperation?: return "The device does not offer a terminal over the relay."
        case .invalidConfirmation?, .confirmationRequired?, .invalidOrExpiredConfirmation?:
            return "The confirmation expired before the shell opened. Try again."
        case .accessEnded?: return "Access to the device ended. Reconnect to continue."
        case .busy?, .rateLimited?: return "The device is busy. Try again in a moment."
        case .operationFailed?: return "The device could not start a shell."
        default: return error.localizedDescription
        }
    }
}
