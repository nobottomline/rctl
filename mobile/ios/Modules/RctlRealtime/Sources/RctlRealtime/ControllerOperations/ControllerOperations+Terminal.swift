import Foundation
import RctlProtocol

// Typed operations for the `terminal` scope. The shell's bytes travel on the
// `controller-terminal` channel (ControllerTerminalAttachment); these only
// open, size, close and inspect it (protocol/controller-operations-v1.md).

/// `terminal.status`: whether this session has a shell, and how the last one
/// ended (nil while running, never run, or ended by a signal).
public struct ControllerTerminalStatus: Equatable, Sendable, Decodable {
    public let open: Bool
    public let exit: Int?

    public init(open: Bool, exit: Int?) {
        self.open = open
        self.exit = exit
    }
}

extension ControllerOperationsClient {
    public static let terminalColumns = 20...500
    public static let terminalRows = 5...200

    /// Issues a confirmation token bound to exactly `{cols, rows}` and opens
    /// the session's shell with it. The app must have confirmed the phone's
    /// owner (LocalAuthentication) immediately before calling this.
    ///
    /// The token is spent by the attempt even when the device refuses it
    /// (`terminal_already_open`, `terminal_limit`), so every attempt issues
    /// a new one.
    public func openTerminal(columns: Int, rows: Int) async throws {
        let arguments = try Self.terminalSize(columns: columns, rows: rows)
        let confirmation = try await issueConfirmation(for: "terminal.open", arguments: arguments)
        var confirmed = arguments
        confirmed["token"] = .string(confirmation.token)
        try await expectOK("terminal.open", confirmed)
    }

    /// Equivalent to a resize frame on the terminal channel.
    public func resizeTerminal(columns: Int, rows: Int) async throws {
        try await expectOK("terminal.resize", Self.terminalSize(columns: columns, rows: rows))
    }

    /// Hangs up the session's shell and reaps it. Succeeds when none is open.
    public func closeTerminal() async throws {
        try await expectOK("terminal.close")
    }

    public func terminalStatus() async throws -> ControllerTerminalStatus {
        try await perform("terminal.status", as: ControllerTerminalStatus.self, retryingBusy: true)
    }

    static func terminalSize(columns: Int, rows: Int) throws -> ControllerOperationArguments {
        guard terminalColumns.contains(columns), terminalRows.contains(rows) else {
            throw ControllerOperationError.refused(.invalidArgument)
        }
        return ["cols": .integer(Int64(columns)), "rows": .integer(Int64(rows))]
    }
}
