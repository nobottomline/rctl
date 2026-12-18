import Foundation

public struct HIDKeyStroke: Equatable, Sendable {
    public let usage: Int
    public let requiresShift: Bool

    public init(usage: Int, requiresShift: Bool = false) {
        self.usage = usage
        self.requiresShift = requiresShift
    }
}

public enum HIDKeyboardMappingError: Error, Equatable, Sendable {
    case tooLong(maximumCharacters: Int)
    case unsupportedCharacter(Character)
}

public enum HIDKeyboard {
    public static let page = 0x07
    public static let leftShift = 0xe1
    public static let maximumTextCharacters = 256

    public static func strokes(
        for text: String,
        maximumCharacters: Int = HIDKeyboard.maximumTextCharacters
    ) throws -> [HIDKeyStroke] {
        guard maximumCharacters >= 0 else {
            throw HIDKeyboardMappingError.tooLong(maximumCharacters: maximumCharacters)
        }
        let utf8Count = text.utf8.count
        if utf8Count <= maximumCharacters {
            // Fast path for pure ASCII without CRLF grapheme clusters: every byte is
            // guaranteed to be a single-scalar Character, so text.count == utf8Count.
            var textCopy = text
            let fastResult: [HIDKeyStroke]? = textCopy.withUTF8 { bytes in
                var result: [HIDKeyStroke] = []
                result.reserveCapacity(bytes.count)
                var prevCR = false
                let table = Self.asciiTable
                for idx in 0..<bytes.count {
                    let b = bytes[idx]
                    if b >= 0x80 || (prevCR && b == 0x0a) {
                        return nil
                    }
                    let packed = table[Int(b)]
                    if packed == 0 {
                        return nil
                    }
                    result.append(HIDKeyStroke(usage: Int(packed & 0x7f), requiresShift: (packed & 0x80) != 0))
                    prevCR = (b == 0x0d)
                }
                return result
            }
            if let fastResult {
                return fastResult
            }
        }

        guard text.count <= maximumCharacters else {
            throw HIDKeyboardMappingError.tooLong(maximumCharacters: maximumCharacters)
        }
        var result: [HIDKeyStroke] = []
        result.reserveCapacity(min(utf8Count, maximumCharacters))
        for character in text {
            guard let stroke = stroke(for: character) else {
                throw HIDKeyboardMappingError.unsupportedCharacter(character)
            }
            result.append(stroke)
        }
        return result
    }

    public static func stroke(for character: Character) -> HIDKeyStroke? {
        var iterator = character.unicodeScalars.makeIterator()
        guard let scalar = iterator.next(),
              iterator.next() == nil,
              scalar.value <= 0x7f else {
            return nil
        }
        let packed = asciiTable[Int(scalar.value)]
        guard packed != 0 else { return nil }
        return HIDKeyStroke(usage: Int(packed & 0x7f), requiresShift: (packed & 0x80) != 0)
    }

    /// 128-byte ASCII -> packed HID table: 0 = unsupported, bits 0...6 = usage, bit 7 = requiresShift.
    private static let asciiTable: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 128)
        for v: UInt8 in 0x61...0x7a { table[Int(v)] = 0x04 + (v - 0x61) } // a-z
        for v: UInt8 in 0x41...0x5a { table[Int(v)] = (0x04 + (v - 0x41)) | 0x80 } // A-Z
        for v: UInt8 in 0x31...0x39 { table[Int(v)] = 0x1e + (v - 0x31) } // 1-9
        table[0x30] = 0x27 // 0
        table[0x20] = 0x2c // space
        table[0x0a] = 0x28 // \n
        table[0x0d] = 0x28 // \r
        table[0x09] = 0x2b // \t
        table[0x2d] = 0x2d // -
        table[0x5f] = 0x2d | 0x80 // _
        table[0x3d] = 0x2e // =
        table[0x2b] = 0x2e | 0x80 // +
        table[0x5b] = 0x2f // [
        table[0x7b] = 0x2f | 0x80 // {
        table[0x5d] = 0x30 // ]
        table[0x7d] = 0x30 | 0x80 // }
        table[0x5c] = 0x31 // \
        table[0x7c] = 0x31 | 0x80 // |
        table[0x3b] = 0x33 // ;
        table[0x3a] = 0x33 | 0x80 // :
        table[0x27] = 0x34 // '
        table[0x22] = 0x34 | 0x80 // "
        table[0x60] = 0x35 // `
        table[0x7e] = 0x35 | 0x80 // ~
        table[0x2c] = 0x36 // ,
        table[0x3c] = 0x36 | 0x80 // <
        table[0x2e] = 0x37 // .
        table[0x3e] = 0x37 | 0x80 // >
        table[0x2f] = 0x38 // /
        table[0x3f] = 0x38 | 0x80 // ?
        table[0x21] = 0x1e | 0x80 // !
        table[0x40] = 0x1f | 0x80 // @
        table[0x23] = 0x20 | 0x80 // #
        table[0x24] = 0x21 | 0x80 // $
        table[0x25] = 0x22 | 0x80 // %
        table[0x5e] = 0x23 | 0x80 // ^
        table[0x26] = 0x24 | 0x80 // &
        table[0x2a] = 0x25 | 0x80 // *
        table[0x28] = 0x26 | 0x80 // (
        table[0x29] = 0x27 | 0x80 // )
        return table
    }()
}
