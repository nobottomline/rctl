import Foundation

/// Physical keyboard passthrough in text mode (docs/KEYBOARD.md): ordinary
/// keys are atomic taps, modifiers are pressed and released explicitly and
/// tracked so every modifier this controller pressed is released on focus
/// loss, mode change or teardown. Auto-repeat and duplicate presses are
/// ignored. This is text input, not a game keyboard: a held letter is one tap.
struct RemoteHardwareKeyboard: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case down(Int)
        case up(Int)
        case tap(Int)

        var usage: Int {
            switch self {
            case let .down(usage), let .up(usage), let .tap(usage): usage
            }
        }

        /// The control channel's `d` value: 1 down, 0 up, 2 tap.
        var wireDown: Int {
            switch self {
            case .down: 1
            case .up: 0
            case .tap: 2
            }
        }
    }

    static let modifiers: ClosedRange<Int> = 0xe0...0xe7

    /// Keyboard-page usages the device accepts: letters through the keypad
    /// block (4…164) and the eight modifiers. Error codes 1…3 and vendor
    /// ranges are never forwarded.
    static func isForwardable(_ usage: Int) -> Bool {
        (4...164).contains(usage) || modifiers.contains(usage)
    }

    private(set) var heldModifiers: Set<Int> = []
    /// Non-modifier keys currently down on the controller, to ignore repeats.
    private var pressed: Set<Int> = []

    mutating func press(_ usage: Int) -> Event? {
        guard Self.isForwardable(usage) else { return nil }
        if Self.modifiers.contains(usage) {
            guard heldModifiers.insert(usage).inserted else { return nil }
            return .down(usage)
        }
        guard pressed.insert(usage).inserted else { return nil }
        return .tap(usage)
    }

    /// Returns a release only for a modifier this controller pressed.
    mutating func release(_ usage: Int) -> Event? {
        pressed.remove(usage)
        guard heldModifiers.remove(usage) != nil else { return nil }
        return .up(usage)
    }

    /// Releases every held modifier, in a stable order.
    mutating func releaseAll() -> [Event] {
        pressed.removeAll()
        let released = heldModifiers.sorted().map(Event.up)
        heldModifiers.removeAll()
        return released
    }
}
