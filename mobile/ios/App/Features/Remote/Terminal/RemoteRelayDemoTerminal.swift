#if DEBUG
import Foundation
import RctlRealtime

/// The relay demo device's `controller-terminal` channel and its shell
/// (`--rctl-remote-demo-path=relay`, UI tests). It follows the device
/// contract: no shell until `terminal.open` arrives with the token
/// `confirmation.issue` gave for exactly `{cols, rows}`; frames before that
/// are dropped; `terminal.close` hangs up and reports the exit on the
/// channel. Output arrives after a short delay, like a device across the relay.
final class RemoteRelayDemoTerminal: RemoteTerminalChannel, ControllerTerminalLane, @unchecked Sendable {
    struct Refusal: Error {
        let code: String
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.greatlove.rctl.demo-terminal")
    private var attachment: ControllerTerminalAttachment?
    private var epoch: UInt64 = 0
    private var shell: DemoTerminalShell?
    private var lastExit: Int?
    private var token: (value: String, cols: Int, rows: Int)?
    private var issued = 0
    private var openCount = 0

    /// Shells opened so far, for tests.
    var opens: Int {
        lock.lock(); defer { lock.unlock() }
        return openCount
    }

    var isShellOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return shell != nil
    }

    // MARK: Channel

    func attachControllerTerminal(limits: ControllerTerminalAttachment.Limits,
                                  events: @escaping ControllerTerminalAttachment.EventHandler) -> ControllerTerminalAttachment? {
        lock.lock()
        epoch &+= 1
        let previous = attachment
        let next = ControllerTerminalAttachment(lane: self, epoch: epoch, limits: limits, events: events)
        attachment = next
        lock.unlock()
        previous?.laneDidClose()
        return next
    }

    func sendTerminalFrame(_ frame: Data, epoch expected: UInt64) -> ControllerTerminalSendResult {
        lock.lock()
        guard expected == epoch, attachment != nil else {
            lock.unlock()
            return .closed
        }
        guard frame.first == 1, frame.count > 1, shell != nil else {
            // Resizes change nothing here; input before the shell is dropped.
            lock.unlock()
            return .sent
        }
        let result = shell!.consume(Array(frame.dropFirst()))
        if result.exited {
            shell = nil
            lastExit = 0
        }
        let target = attachment
        lock.unlock()
        deliver(result.output, to: target)
        if result.exited { deliverExit(0, to: target) }
        return .sent
    }

    func terminalAttachmentDidEnd(epoch ended: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard attachment?.epoch == ended else { return }
        attachment = nil
        epoch &+= 1
    }

    // MARK: Operations

    /// Answers `terminal.*` and the confirmation for `terminal.open`; nil for
    /// every other operation. Called with the operations peer's lock held.
    func answer(_ op: String, _ args: [String: Any]) -> Result<[String: Any], Refusal>? {
        switch op {
        case "confirmation.issue":
            guard args["operation"] as? String == "terminal.open" else { return nil }
            guard let target = args["args"] as? [String: Any], let size = Self.size(target) else {
                return .failure(Refusal(code: "invalid_argument"))
            }
            lock.lock()
            issued += 1
            let value = "demo-terminal-\(issued)"
            token = (value, size.cols, size.rows)
            lock.unlock()
            return .success(["token": value, "expires_in": 30])
        case "terminal.open":
            guard let size = Self.size(args) else { return .failure(Refusal(code: "invalid_argument")) }
            lock.lock()
            let expected = token
            token = nil
            guard let expected, expected.value == args["token"] as? String,
                  expected.cols == size.cols, expected.rows == size.rows else {
                lock.unlock()
                return .failure(Refusal(code: args["token"] == nil ? "confirmation_required" : "invalid_or_expired_confirmation"))
            }
            guard shell == nil else {
                lock.unlock()
                return .failure(Refusal(code: "terminal_already_open"))
            }
            var started = DemoTerminalShell()
            let greeting = started.start()
            shell = started
            lastExit = nil
            openCount += 1
            let target = attachment
            lock.unlock()
            deliver(greeting, to: target)
            return .success(["ok": true])
        case "terminal.resize":
            guard Self.size(args) != nil else { return .failure(Refusal(code: "invalid_argument")) }
            return isShellOpen ? .success(["ok": true]) : .failure(Refusal(code: "terminal_not_open"))
        case "terminal.close":
            lock.lock()
            let wasOpen = shell != nil
            shell = nil
            let target = attachment
            lock.unlock()
            if wasOpen { deliverExit(nil, to: target) }
            return .success(["ok": true])
        case "terminal.status":
            lock.lock(); defer { lock.unlock() }
            return .success(["open": shell != nil, "exit": lastExit.map { $0 as Any } ?? NSNull()])
        default:
            return nil
        }
    }

    private static func size(_ args: [String: Any]) -> (cols: Int, rows: Int)? {
        guard let cols = (args["cols"] as? NSNumber)?.intValue, let rows = (args["rows"] as? NSNumber)?.intValue,
              (20...500).contains(cols), (5...200).contains(rows) else { return nil }
        return (cols, rows)
    }

    // MARK: Delivery

    private func deliver(_ output: Data, to target: ControllerTerminalAttachment?) {
        guard let target, !output.isEmpty else { return }
        queue.asyncAfter(deadline: .now() + 0.03) {
            var offset = 0
            while offset < output.count {
                let end = min(offset + target.limits.frameBytes, output.count)
                target.receive(output.subdata(in: offset..<end), binary: true)
                offset = end
            }
        }
    }

    private func deliverExit(_ status: Int?, to target: ControllerTerminalAttachment?) {
        guard let target else { return }
        let text = "{\"v\":1,\"exit\":\(status.map(String.init) ?? "null")}"
        queue.asyncAfter(deadline: .now() + 0.03) {
            target.receive(Data(text.utf8), binary: false)
        }
    }
}
#endif
