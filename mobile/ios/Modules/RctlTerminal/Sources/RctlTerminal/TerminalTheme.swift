/// Terminal colors. The default is the browser client's dark terminal theme
/// (`web/src/lib/terminalTheme.ts`): the console background, text and amber
/// accent, and sixteen ANSI colors that each reach 4.5:1 on the background.
/// ANSI black stays dimmer on purpose: programs use it for de-emphasis.
public struct TerminalTheme: Equatable, Sendable {
    public var background: TerminalRGB
    public var foreground: TerminalRGB
    public var cursor: TerminalRGB
    /// Drawn over selected cells at `selectionAlpha`.
    public var selection: TerminalRGB
    public var selectionAlpha: Double
    /// ANSI colors 0–15. Colors 16–255 keep the standard xterm cube and ramp.
    public var ansi: [TerminalRGB]

    public init(background: TerminalRGB, foreground: TerminalRGB, cursor: TerminalRGB,
                selection: TerminalRGB, selectionAlpha: Double, ansi: [TerminalRGB]) {
        precondition(ansi.count == 16, "A terminal theme has sixteen ANSI colors.")
        self.background = background
        self.foreground = foreground
        self.cursor = cursor
        self.selection = selection
        self.selectionAlpha = selectionAlpha
        self.ansi = ansi
    }

    public static let console = TerminalTheme(
        background: TerminalRGB(hex: 0x0A0B0D),
        foreground: TerminalRGB(hex: 0xE9EBEF),
        cursor: TerminalRGB(hex: 0xF6A93B),
        selection: TerminalRGB(hex: 0xF6A93B),
        selectionAlpha: Double(0x55) / 255,
        ansi: [
            0x6B6B76, 0xFF7B72, 0x5FD38D, 0xE8C35A, 0x6CB6FF, 0xD2A8FF, 0x56D4DD, 0xD2D2D8,
            0x8B8B96, 0xFFA198, 0x86E3A9, 0xF5D98A, 0x96CCFF, 0xE2C5FF, 0x8CE6EC, 0xF3F3F5,
        ].map(TerminalRGB.init(hex:))
    )

    /// The full 256-color palette: the theme's ANSI colors, the 6×6×6 cube
    /// and the 24-step gray ramp.
    public var palette: [TerminalRGB] {
        var colors = ansi
        let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
        for red in levels {
            for green in levels {
                for blue in levels { colors.append(TerminalRGB(red: red, green: green, blue: blue)) }
            }
        }
        for step in 0..<24 {
            let value = UInt8(8 + step * 10)
            colors.append(TerminalRGB(red: value, green: value, blue: value))
        }
        return colors
    }
}
