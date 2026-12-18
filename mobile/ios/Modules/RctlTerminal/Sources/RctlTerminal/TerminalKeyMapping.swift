import GhosttyVt

/// Maps a `TerminalKey` to the physical key libghostty encodes, on a US
/// layout. Shifted symbols ("|", "~", "A") map to their base key with Shift
/// so Control and Alt combinations encode the way a hardware keyboard would.
struct TerminalKeyMapping: Equatable {
    var key: GhosttyKey
    var unshiftedCodepoint: UInt32
    var text: String?
    var impliedModifiers: TerminalModifiers

    static func map(_ key: TerminalKey) -> TerminalKeyMapping {
        switch key {
        case .escape: special(GHOSTTY_KEY_ESCAPE)
        case .tab: special(GHOSTTY_KEY_TAB)
        case .enter: special(GHOSTTY_KEY_ENTER)
        case .backspace: special(GHOSTTY_KEY_BACKSPACE)
        case .delete: special(GHOSTTY_KEY_DELETE)
        case .insert: special(GHOSTTY_KEY_INSERT)
        case .up: special(GHOSTTY_KEY_ARROW_UP)
        case .down: special(GHOSTTY_KEY_ARROW_DOWN)
        case .left: special(GHOSTTY_KEY_ARROW_LEFT)
        case .right: special(GHOSTTY_KEY_ARROW_RIGHT)
        case .home: special(GHOSTTY_KEY_HOME)
        case .end: special(GHOSTTY_KEY_END)
        case .pageUp: special(GHOSTTY_KEY_PAGE_UP)
        case .pageDown: special(GHOSTTY_KEY_PAGE_DOWN)
        case let .function(number):
            (1...24).contains(number)
                ? special(GhosttyKey(rawValue: GHOSTTY_KEY_F1.rawValue + UInt32(number - 1)))
                : special(GHOSTTY_KEY_UNIDENTIFIED)
        case let .character(value): character(value)
        }
    }

    private static func special(_ key: GhosttyKey) -> TerminalKeyMapping {
        TerminalKeyMapping(key: key, unshiftedCodepoint: 0, text: nil, impliedModifiers: [])
    }

    private static func character(_ character: Character) -> TerminalKeyMapping {
        let text = String(character)
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first, scalar.isASCII else {
            return TerminalKeyMapping(key: GHOSTTY_KEY_UNIDENTIFIED, unshiftedCodepoint: 0, text: text, impliedModifiers: [])
        }
        let value = UInt8(scalar.value)
        switch value {
        case UInt8(ascii: "a")...UInt8(ascii: "z"):
            return letter(value - UInt8(ascii: "a"), text: text, shifted: false)
        case UInt8(ascii: "A")...UInt8(ascii: "Z"):
            return letter(value - UInt8(ascii: "A"), text: text, shifted: true)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            let key = GhosttyKey(rawValue: GHOSTTY_KEY_DIGIT_0.rawValue + UInt32(value - UInt8(ascii: "0")))
            return TerminalKeyMapping(key: key, unshiftedCodepoint: UInt32(value), text: text, impliedModifiers: [])
        default:
            break
        }
        if let (key, base) = punctuation[value] {
            return TerminalKeyMapping(key: key, unshiftedCodepoint: UInt32(base), text: text, impliedModifiers: [])
        }
        if let (key, base) = shiftedPunctuation[value] {
            return TerminalKeyMapping(key: key, unshiftedCodepoint: UInt32(base), text: text, impliedModifiers: .shift)
        }
        return TerminalKeyMapping(key: GHOSTTY_KEY_UNIDENTIFIED, unshiftedCodepoint: 0, text: text, impliedModifiers: [])
    }

    private static func letter(_ offset: UInt8, text: String, shifted: Bool) -> TerminalKeyMapping {
        TerminalKeyMapping(
            key: GhosttyKey(rawValue: GHOSTTY_KEY_A.rawValue + UInt32(offset)),
            unshiftedCodepoint: UInt32(UInt8(ascii: "a") + offset),
            text: text, impliedModifiers: shifted ? .shift : []
        )
    }

    private static let punctuation: [UInt8: (GhosttyKey, UInt8)] = [
        UInt8(ascii: " "): (GHOSTTY_KEY_SPACE, UInt8(ascii: " ")),
        UInt8(ascii: "-"): (GHOSTTY_KEY_MINUS, UInt8(ascii: "-")),
        UInt8(ascii: "="): (GHOSTTY_KEY_EQUAL, UInt8(ascii: "=")),
        UInt8(ascii: "["): (GHOSTTY_KEY_BRACKET_LEFT, UInt8(ascii: "[")),
        UInt8(ascii: "]"): (GHOSTTY_KEY_BRACKET_RIGHT, UInt8(ascii: "]")),
        UInt8(ascii: "\\"): (GHOSTTY_KEY_BACKSLASH, UInt8(ascii: "\\")),
        UInt8(ascii: ";"): (GHOSTTY_KEY_SEMICOLON, UInt8(ascii: ";")),
        UInt8(ascii: "'"): (GHOSTTY_KEY_QUOTE, UInt8(ascii: "'")),
        UInt8(ascii: "`"): (GHOSTTY_KEY_BACKQUOTE, UInt8(ascii: "`")),
        UInt8(ascii: ","): (GHOSTTY_KEY_COMMA, UInt8(ascii: ",")),
        UInt8(ascii: "."): (GHOSTTY_KEY_PERIOD, UInt8(ascii: ".")),
        UInt8(ascii: "/"): (GHOSTTY_KEY_SLASH, UInt8(ascii: "/")),
    ]

    private static let shiftedPunctuation: [UInt8: (GhosttyKey, UInt8)] = [
        UInt8(ascii: "!"): (GHOSTTY_KEY_DIGIT_1, UInt8(ascii: "1")),
        UInt8(ascii: "@"): (GHOSTTY_KEY_DIGIT_2, UInt8(ascii: "2")),
        UInt8(ascii: "#"): (GHOSTTY_KEY_DIGIT_3, UInt8(ascii: "3")),
        UInt8(ascii: "$"): (GHOSTTY_KEY_DIGIT_4, UInt8(ascii: "4")),
        UInt8(ascii: "%"): (GHOSTTY_KEY_DIGIT_5, UInt8(ascii: "5")),
        UInt8(ascii: "^"): (GHOSTTY_KEY_DIGIT_6, UInt8(ascii: "6")),
        UInt8(ascii: "&"): (GHOSTTY_KEY_DIGIT_7, UInt8(ascii: "7")),
        UInt8(ascii: "*"): (GHOSTTY_KEY_DIGIT_8, UInt8(ascii: "8")),
        UInt8(ascii: "("): (GHOSTTY_KEY_DIGIT_9, UInt8(ascii: "9")),
        UInt8(ascii: ")"): (GHOSTTY_KEY_DIGIT_0, UInt8(ascii: "0")),
        UInt8(ascii: "_"): (GHOSTTY_KEY_MINUS, UInt8(ascii: "-")),
        UInt8(ascii: "+"): (GHOSTTY_KEY_EQUAL, UInt8(ascii: "=")),
        UInt8(ascii: "{"): (GHOSTTY_KEY_BRACKET_LEFT, UInt8(ascii: "[")),
        UInt8(ascii: "}"): (GHOSTTY_KEY_BRACKET_RIGHT, UInt8(ascii: "]")),
        UInt8(ascii: "|"): (GHOSTTY_KEY_BACKSLASH, UInt8(ascii: "\\")),
        UInt8(ascii: ":"): (GHOSTTY_KEY_SEMICOLON, UInt8(ascii: ";")),
        UInt8(ascii: "\""): (GHOSTTY_KEY_QUOTE, UInt8(ascii: "'")),
        UInt8(ascii: "~"): (GHOSTTY_KEY_BACKQUOTE, UInt8(ascii: "`")),
        UInt8(ascii: "<"): (GHOSTTY_KEY_COMMA, UInt8(ascii: ",")),
        UInt8(ascii: ">"): (GHOSTTY_KEY_PERIOD, UInt8(ascii: ".")),
        UInt8(ascii: "?"): (GHOSTTY_KEY_SLASH, UInt8(ascii: "/")),
    ]
}
