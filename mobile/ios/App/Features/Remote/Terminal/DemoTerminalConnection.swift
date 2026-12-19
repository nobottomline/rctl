import Foundation
import RctlTerminal

/// In-memory stand-in for the device shell (`--rctl-remote-demo`) on a LAN
/// route. Its bytes go through the same engine and screen as the real PTY,
/// so UI tests and screenshots exercise the real rendering path without a
/// device. The relay demo runs the same shell behind an in-memory
/// `controller-terminal` channel instead (`RemoteRelayDemoTerminal`).
@MainActor
final class DemoTerminalConnection: TerminalConnection {
    private(set) var state: TerminalSocket.State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((TerminalSocket.State) -> Void)?
    var onOutput: (() -> Void)?

    /// Seconds before the demo shell "connects". Zero in tests.
    var openDelay: TimeInterval = 0.25
    private(set) var size = TerminalGridSize(columns: 80, rows: 24)
    private var output: [Data] = []
    var hasPendingOutput: Bool { !output.isEmpty }
    private var shell = DemoTerminalShell()
    private var generation = 0

    func connect(size: TerminalGridSize) {
        generation += 1
        let generation = generation
        self.size = size
        shell = DemoTerminalShell()
        state = .connecting
        let open = { [weak self] in
            guard let self, self.generation == generation, self.state == .connecting else { return }
            self.state = .open
            self.write(self.shell.start())
        }
        if openDelay <= 0 {
            open()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + openDelay) {
                MainActor.assumeIsolated { open() }
            }
        }
    }

    func close() {
        generation += 1
        guard state.isActive else { return }
        state = .closed
    }

    func send(_ bytes: [UInt8]) -> Bool {
        guard state == .open else { return false }
        let result = shell.consume(bytes)
        if !result.output.isEmpty { write(result.output) }
        if result.exited { state = .closed }
        return true
    }

    func resize(_ size: TerminalGridSize) {
        self.size = size
    }

    func drainOutput(maxBytes: Int) -> [Data] {
        var taken: [Data] = []
        var count = 0
        while let first = output.first, taken.isEmpty || count + first.count <= maxBytes {
            taken.append(first)
            count += first.count
            output.removeFirst()
        }
        return taken
    }

    private func write(_ data: Data) {
        let wasEmpty = output.isEmpty
        output.append(data)
        if wasEmpty { onOutput?() }
    }
}

/// The demo shell itself: a prompt, echo and line editing, and a few commands
/// with colored output. Invented data only; no device is involved.
struct DemoTerminalShell: Sendable {
    private var line: [UInt8] = []
    private var escape: EscapeState = .none

    private enum EscapeState: Sendable { case none, escape, csi, ss3 }

    private static let prompt = "\u{1b}[0m/var/root # "

    /// The greeting and first prompt.
    mutating func start() -> Data {
        line = []
        escape = .none
        return Data(("Demo shell, not a device.\r\nTry ls, colors or help.\r\n" + Self.prompt).utf8)
    }

    /// Feeds typed bytes. Returns what the shell prints, and whether it exited.
    mutating func consume(_ bytes: [UInt8]) -> (output: Data, exited: Bool) {
        var output = Data()
        for byte in bytes {
            if consume(byte, into: &output) { return (output, true) }
        }
        return (output, false)
    }

    private mutating func consume(_ byte: UInt8, into output: inout Data) -> Bool {
        switch escape {
        case .escape:
            escape = byte == UInt8(ascii: "[") ? .csi : byte == UInt8(ascii: "O") ? .ss3 : .none
            return false
        case .csi:
            if (0x40...0x7E).contains(byte) { escape = .none }
            return false
        case .ss3:
            escape = .none
            return false
        case .none:
            break
        }
        switch byte {
        case 0x1B:
            escape = .escape
        case 0x0D:
            output.append(contentsOf: "\r\n".utf8)
            let command = String(decoding: line, as: UTF8.self)
            line = []
            return run(command, into: &output)
        case 0x7F, 0x08:
            guard !line.isEmpty else { return false }
            // Remove one whole UTF-8 character.
            while let last = line.last, last & 0xC0 == 0x80 { line.removeLast() }
            if !line.isEmpty { line.removeLast() }
            output.append(contentsOf: "\u{8} \u{8}".utf8)
        case 0x03:
            line = []
            output.append(contentsOf: ("^C\r\n" + Self.prompt).utf8)
        case 0x04:
            if line.isEmpty {
                output.append(contentsOf: "exit\r\n".utf8)
                return true
            }
        case 0x0C:
            output.append(contentsOf: ("\u{1b}[H\u{1b}[2J" + Self.prompt).utf8)
            output.append(contentsOf: line)
        case 0x09:
            break
        case 0x20...0x7E, 0x80...0xFF:
            guard line.count < 1024 else { return false }
            line.append(byte)
            output.append(byte)
        default:
            break
        }
        return false
    }

    private func run(_ command: String, into output: inout Data) -> Bool {
        let words = command.split(separator: " ").map(String.init)
        func write(_ text: String) { output.append(contentsOf: text.utf8) }
        switch words.first {
        case nil:
            break
        case "ls":
            write("\u{1b}[1;34mApplications\u{1b}[0m  \u{1b}[1;34mDocuments\u{1b}[0m  \u{1b}[1;34mLibrary\u{1b}[0m  "
                + "\u{1b}[1;32minstall.sh\u{1b}[0m  notes.txt  \u{1b}[1;36mshared\u{1b}[0m\r\n")
        case "colors":
            var text = ""
            for row in 0..<2 {
                for column in 0..<8 {
                    let code = (row == 0 ? 40 : 100) + column
                    text += "\u{1b}[\(code)m  \u{1b}[0m"
                }
                text += "\r\n"
            }
            text += "\u{1b}[1mbold\u{1b}[0m \u{1b}[3mitalic\u{1b}[0m \u{1b}[4munderline\u{1b}[0m "
                + "\u{1b}[2mfaint\u{1b}[0m \u{1b}[7minverse\u{1b}[0m \u{1b}[38;2;246;169;59mtruecolor\u{1b}[0m\r\n"
            write(text)
        case "clear":
            write("\u{1b}[H\u{1b}[2J")
        case "echo":
            write(words.dropFirst().joined(separator: " ") + "\r\n")
        case "pwd":
            write("/var/root\r\n")
        case "whoami":
            write("root\r\n")
        case "uname":
            write("Darwin demo-device 20.6.0 Darwin Kernel Version 20.6.0 arm64\r\n")
        case "help":
            write("Commands: ls, colors, clear, echo, pwd, whoami, uname, exit\r\n")
        case "exit":
            return true
        default:
            write("sh: \(words[0]): not found\r\n")
        }
        write(Self.prompt)
        return false
    }
}
