import RctlTerminal

/// Turns keyboard events into PTY bytes through the engine, applying the key
/// bar's one-shot Control and Alt latches to the next key from any keyboard.
@MainActor
struct TerminalInput {
    var control = false
    var alt = false

    var hasLatch: Bool { control || alt }

    /// The latched modifiers, released by this call.
    private mutating func takeLatches() -> TerminalModifiers {
        var modifiers: TerminalModifiers = []
        if control { modifiers.insert(.control) }
        if alt { modifiers.insert(.alt) }
        control = false
        alt = false
        return modifiers
    }

    /// Text typed on the software keyboard (or dictated).
    mutating func bytes(inserting text: String, engine: TerminalEngine) -> [UInt8] {
        guard !text.isEmpty else { return [] }
        if text == "\n" || text == "\r" {
            return engine.encode(.enter, modifiers: takeLatches())
        }
        if hasLatch, text.count == 1, let character = text.first {
            return engine.encode(.character(character), modifiers: takeLatches())
        }
        let latched = takeLatches()
        // Newlines inside inserted text are Return presses for the shell.
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        let bytes = Array(normalized.utf8)
        return latched.contains(.alt) ? [0x1B] + bytes : bytes
    }

    mutating func bytesForBackspace(engine: TerminalEngine) -> [UInt8] {
        engine.encode(.backspace, modifiers: takeLatches())
    }

    mutating func bytes(for key: TerminalKey, modifiers: TerminalModifiers = [], engine: TerminalEngine) -> [UInt8] {
        engine.encode(key, modifiers: modifiers.union(takeLatches()))
    }

    /// A fixed control code from the key bar (^C). Latches are released.
    mutating func bytes(controlCode character: Character, engine: TerminalEngine) -> [UInt8] {
        _ = takeLatches()
        return engine.encode(.character(character), modifiers: .control)
    }
}
