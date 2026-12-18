import CoreGraphics

/// The PTY size in character cells, clamped to what the device bridge and a
/// phone screen can sensibly use.
public struct TerminalGridSize: Equatable, Hashable, Sendable {
    public static let columnRange = 20...500
    public static let rowRange = 5...200

    public let columns: Int
    public let rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = min(max(columns, Self.columnRange.lowerBound), Self.columnRange.upperBound)
        self.rows = min(max(rows, Self.rowRange.lowerBound), Self.rowRange.upperBound)
    }

    /// The largest grid whose cells fit in `size`.
    public static func fitting(_ size: CGSize, cell: CGSize) -> TerminalGridSize {
        guard cell.width > 0, cell.height > 0, size.width.isFinite, size.height.isFinite else {
            return TerminalGridSize(columns: 80, rows: 24)
        }
        let columns = Int((max(size.width, 0) / cell.width).rounded(.down))
        let rows = Int((max(size.height, 0) / cell.height).rounded(.down))
        return TerminalGridSize(columns: columns, rows: rows)
    }
}

public struct TerminalRGB: Equatable, Hashable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init(hex: UInt32) {
        self.init(red: UInt8((hex >> 16) & 0xFF), green: UInt8((hex >> 8) & 0xFF), blue: UInt8(hex & 0xFF))
    }
}

public enum TerminalUnderline: UInt8, Equatable, Hashable, Sendable {
    case none, single, double, curly, dotted, dashed
}

/// The resolved look of a run of cells: colors already account for the
/// palette, the theme defaults and inverse video.
public struct TerminalTextStyle: Equatable, Hashable, Sendable {
    public var foreground: TerminalRGB
    /// Nil draws the terminal background.
    public var background: TerminalRGB?
    public var bold = false
    public var italic = false
    public var faint = false
    public var underline: TerminalUnderline = .none
    public var strikethrough = false
    public var invisible = false

    public init(foreground: TerminalRGB, background: TerminalRGB? = nil) {
        self.foreground = foreground
        self.background = background
    }
}

/// Consecutive cells of one row that share a style. Narrow ASCII cells are
/// grouped; every other grapheme (wide, combining, emoji, symbols that may
/// fall back to another font) is a run of its own so it is drawn at its
/// column rather than wherever the font's advance would put it.
public struct TerminalRun: Equatable, Sendable {
    public var column: Int
    /// Width in cells.
    public var width: Int
    public var text: String
    public var style: TerminalTextStyle

    public init(column: Int, width: Int, text: String, style: TerminalTextStyle) {
        self.column = column
        self.width = width
        self.text = text
        self.style = style
    }
}

public struct TerminalRowContent: Equatable, Sendable {
    public var runs: [TerminalRun]
    /// Selected columns, inclusive.
    public var selection: ClosedRange<Int>?

    public init(runs: [TerminalRun] = [], selection: ClosedRange<Int>? = nil) {
        self.runs = runs
        self.selection = selection
    }

    public static let empty = TerminalRowContent()

    /// The row's text with blank cells as spaces, for tests and accessibility.
    public var text: String {
        var result = ""
        var column = 0
        for run in runs {
            if run.column > column { result += String(repeating: " ", count: run.column - column) }
            result += run.text
            column = run.column + run.width
        }
        return result
    }
}

public enum TerminalCursorShape: Equatable, Sendable {
    case block, bar, underline, hollowBlock
}

public struct TerminalCursor: Equatable, Sendable {
    public var column: Int
    public var row: Int
    public var visible: Bool
    public var shape: TerminalCursorShape
    /// The cursor sits on a wide character and covers two cells.
    public var wide: Bool

    public init(column: Int, row: Int, visible: Bool, shape: TerminalCursorShape, wide: Bool) {
        self.column = column
        self.row = row
        self.visible = visible
        self.shape = shape
        self.wide = wide
    }
}

/// Scroll position of the viewport within the scrollback, in rows.
public struct TerminalScrollPosition: Equatable, Sendable {
    public var total: Int
    public var offset: Int
    public var visible: Int

    public init(total: Int, offset: Int, visible: Int) {
        self.total = total
        self.offset = offset
        self.visible = visible
    }

    public var isAtBottom: Bool { offset + visible >= total }
}

/// What changed since the previous frame.
public struct TerminalFrame: Equatable, Sendable {
    public var size: TerminalGridSize
    /// True when every row was rebuilt (resize, screen switch, scroll).
    public var isFull: Bool
    public var rows: [Int: TerminalRowContent]
    public var cursor: TerminalCursor?
    public var background: TerminalRGB
    public var foreground: TerminalRGB
    public var cursorColor: TerminalRGB
    public var scroll: TerminalScrollPosition
    public var isAlternateScreen: Bool

    public var isEmpty: Bool { rows.isEmpty && !isFull }
}

/// Keys that are not plain text. Characters typed with Control or Alt use
/// `.character` with the modifier.
public enum TerminalKey: Equatable, Hashable, Sendable {
    case escape, tab, enter, backspace, delete, insert
    case up, down, left, right
    case home, end, pageUp, pageDown
    case function(Int)
    case character(Character)
}

public struct TerminalModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = TerminalModifiers(rawValue: 1 << 0)
    public static let control = TerminalModifiers(rawValue: 1 << 1)
    public static let alt = TerminalModifiers(rawValue: 1 << 2)
}

public enum TerminalPasteResult: Equatable, Sendable {
    /// Bytes to send to the PTY.
    case bytes([UInt8])
    /// The text could run commands (a newline outside bracketed paste).
    /// Nothing was produced; ask, then paste again with `allowUnsafe`.
    case needsConfirmation(lines: Int)
    case tooLarge
    case empty
}
