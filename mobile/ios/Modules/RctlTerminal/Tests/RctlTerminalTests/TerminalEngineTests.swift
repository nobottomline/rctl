import Foundation
import XCTest
@testable import RctlTerminal

@MainActor
final class TerminalEngineTests: XCTestCase {
    private func makeEngine(columns: Int = 40, rows: Int = 10, limits: TerminalEngine.Limits = .init()) throws -> TerminalEngine {
        try TerminalEngine(size: TerminalGridSize(columns: columns, rows: rows), limits: limits)
    }

    private func screen(_ engine: TerminalEngine) -> [Int: TerminalRowContent] {
        engine.frame()?.rows ?? [:]
    }

    func testWrittenTextReachesTheScreen() throws {
        let engine = try makeEngine()
        engine.feed("hello\r\nworld")
        let rows = screen(engine)
        XCTAssertEqual(rows[0]?.text, "hello")
        XCTAssertEqual(rows[1]?.text, "world")
        XCTAssertEqual(engine.plainText(), "hello\nworld")
    }

    func testFirstFrameIsFullAndLaterFramesCarryOnlyChangedRows() throws {
        let engine = try makeEngine()
        engine.feed("one\r\ntwo\r\nthree")
        let first = try XCTUnwrap(engine.frame())
        XCTAssertTrue(first.isFull)
        XCTAssertEqual(first.rows.count, 10)

        XCTAssertEqual(engine.frame()?.rows.count, 0, "nothing changed")

        engine.feed("\u{1b}[2;1Hcat")
        let next = try XCTUnwrap(engine.frame())
        XCTAssertFalse(next.isFull)
        XCTAssertEqual(next.rows[1]?.text, "cat")
        XCTAssertNil(next.rows[5], "untouched rows are not rebuilt")
        XCTAssertEqual(next.cursor?.row, 1)
        XCTAssertEqual(next.cursor?.column, 3)
    }

    func testSGRColorsResolveThroughTheTheme() throws {
        let engine = try makeEngine()
        let theme = TerminalTheme.console
        engine.feed("\u{1b}[31mred\u{1b}[0m \u{1b}[1;44mbold\u{1b}[0m \u{1b}[38;2;1;2;3mrgb\u{1b}[0m \u{1b}[7minv\u{1b}[0m")
        let runs = try XCTUnwrap(screen(engine)[0]?.runs)
        let red = try XCTUnwrap(runs.first { $0.text == "red" })
        XCTAssertEqual(red.style.foreground, theme.ansi[1])
        XCTAssertNil(red.style.background)

        let bold = try XCTUnwrap(runs.first { $0.text == "bold" })
        XCTAssertTrue(bold.style.bold)
        XCTAssertEqual(bold.style.background, theme.ansi[4])

        let rgb = try XCTUnwrap(runs.first { $0.text == "rgb" })
        XCTAssertEqual(rgb.style.foreground, TerminalRGB(red: 1, green: 2, blue: 3))

        let inverse = try XCTUnwrap(runs.first { $0.text == "inv" })
        XCTAssertEqual(inverse.style.foreground, theme.background)
        XCTAssertEqual(inverse.style.background, theme.foreground)

        let plain = try XCTUnwrap(runs.first { $0.text.hasPrefix(" ") || $0.text == " " })
        XCTAssertEqual(plain.style.foreground, theme.foreground)
    }

    func testPaletteColorsAboveSixteenUseTheXtermCube() throws {
        let engine = try makeEngine()
        engine.feed("\u{1b}[38;5;196mX")
        let run = try XCTUnwrap(screen(engine)[0]?.runs.first)
        XCTAssertEqual(run.style.foreground, TerminalRGB(red: 255, green: 0, blue: 0))
    }

    func testAlternateScreenKeepsThePrimaryScreen() throws {
        let engine = try makeEngine()
        engine.feed("prompt $ ")
        _ = engine.frame()
        engine.feed("\u{1b}[?1049h\u{1b}[Hfull screen app")
        let alternate = try XCTUnwrap(engine.frame())
        XCTAssertTrue(alternate.isAlternateScreen)
        XCTAssertEqual(alternate.rows[0]?.text, "full screen app")

        engine.feed("\u{1b}[?1049l")
        let primary = try XCTUnwrap(engine.frame())
        XCTAssertFalse(primary.isAlternateScreen)
        XCTAssertEqual(primary.rows[0]?.text, "prompt $ ")
    }

    func testScrollbackIsBoundedAndScrollable() throws {
        var limits = TerminalEngine.Limits()
        limits.scrollbackLines = 1_000
        let engine = try makeEngine(columns: 40, rows: 10, limits: limits)
        for line in 0..<20_000 { engine.feed("line \(line)\r\n") }
        let kept = engine.scrollbackRows
        // Pruning drops whole pages from the top, so the count sits between
        // the limit less one page and the limit plus a little.
        XCTAssertGreaterThan(kept, 0)
        XCTAssertLessThan(kept, 2_000)

        XCTAssertTrue(engine.scrollPosition.isAtBottom)
        engine.scrollViewport(byRows: -5)
        XCTAssertFalse(engine.scrollPosition.isAtBottom)
        let scrolled = try XCTUnwrap(engine.frame())
        XCTAssertTrue(scrolled.isFull)
        // The last row is the empty line after the final newline.
        XCTAssertEqual(scrolled.rows[9]?.text, "line 19995")
        engine.scrollToBottom()
        XCTAssertTrue(engine.scrollPosition.isAtBottom)
    }

    func testResizeReflowsAndReportsTheNewSize() throws {
        let engine = try makeEngine(columns: 40, rows: 10)
        engine.feed(String(repeating: "a", count: 30))
        engine.resize(TerminalGridSize(columns: 20, rows: 5), cellWidthPixels: 16, cellHeightPixels: 32)
        let frame = try XCTUnwrap(engine.frame())
        XCTAssertEqual(frame.size, TerminalGridSize(columns: 20, rows: 5))
        XCTAssertTrue(frame.isFull)
        XCTAssertEqual(frame.rows.count, 5)
        XCTAssertEqual(frame.rows[0]?.text, String(repeating: "a", count: 20))
        XCTAssertEqual(frame.rows[1]?.text, String(repeating: "a", count: 10))
    }

    func testUTF8SplitAcrossChunksAndWideCharacters() throws {
        let engine = try makeEngine()
        let bytes = Array("é日本x".utf8)
        for byte in bytes { engine.feed(Data([byte])) }
        let runs = try XCTUnwrap(screen(engine)[0]?.runs)
        XCTAssertEqual(runs.map(\.text), ["é", "日", "本", "x"])
        XCTAssertEqual(runs.map(\.column), [0, 1, 3, 5])
        XCTAssertEqual(runs.map(\.width), [1, 2, 2, 1])
    }

    func testDeviceQueriesProduceRepliesForThePTY() throws {
        let engine = try makeEngine()
        engine.feed("ab")
        XCTAssertEqual(engine.feed("\u{1b}[6n"), Array("\u{1b}[1;3R".utf8))
        XCTAssertEqual(engine.feed("\u{1b}[c"), Array("\u{1b}[?62;22c".utf8))
        XCTAssertEqual(engine.feed("plain"), [])
    }

    func testRepliesAreBoundedWhenAProgramFloodsQueries() throws {
        var limits = TerminalEngine.Limits()
        limits.replyBytes = 1024
        let engine = try makeEngine(limits: limits)
        let replies = engine.feed(String(repeating: "\u{1b}[6n", count: 10_000))
        XCTAssertLessThanOrEqual(replies.count, 1024)
        XCTAssertFalse(replies.isEmpty)
    }

    func testHostileInputNeverCrashesAndStaysBounded() throws {
        var limits = TerminalEngine.Limits()
        limits.scrollbackLines = 100
        limits.scrollbackBytes = 256 * 1024
        limits.replyBytes = 4096
        let engine = try makeEngine(columns: 80, rows: 24, limits: limits)
        var generator = SplitMix64(seed: 0x5EED)
        for _ in 0..<400 {
            var chunk = [UInt8](repeating: 0, count: Int(generator.next() % 4096) + 1)
            for index in chunk.indices { chunk[index] = UInt8(truncatingIfNeeded: generator.next()) }
            let replies = engine.feed(Data(chunk))
            XCTAssertLessThanOrEqual(replies.count, 4096)
            if generator.next() % 8 == 0 { _ = engine.frame() }
        }
        let hostile = [
            "\u{1b}[" + String(repeating: "9", count: 100_000) + "m",
            "\u{1b}[" + String(repeating: "1;", count: 50_000) + "H",
            "\u{1b}]0;" + String(repeating: "t", count: 500_000),
            "\u{1b}P" + String(repeating: "q", count: 500_000) + "\u{1b}\\",
            "\u{1b}_G" + String(repeating: "A", count: 200_000) + "\u{1b}\\",
            "\u{1b}[99999;99999H\u{1b}[99999L\u{1b}[99999M\u{1b}[99999@",
            "\u{1b}[?1049h\u{1b}[?1049h\u{1b}[?1049l\u{1b}[?1049l",
            String(repeating: "\u{1b}#8", count: 100),
            "\u{1b}]52;c;" + String(repeating: "QUFB", count: 100_000) + "\u{07}",
            String(decoding: [0xF4, 0x90, 0x80, 0x80, 0xED, 0xA0, 0x80, 0xC0, 0xAF, 0xFF], as: UTF8.self),
        ]
        for sequence in hostile { _ = engine.feed(sequence) }
        _ = engine.frame()
        engine.feed("\u{1b}c\u{1b}[0mstill here")
        let frame = try XCTUnwrap(engine.frame())
        XCTAssertEqual(frame.rows[0]?.text, "still here")
        XCTAssertLessThan(engine.scrollbackRows, 2_000)
    }

    func testArrowKeysFollowApplicationCursorMode() throws {
        let engine = try makeEngine()
        XCTAssertEqual(engine.encode(.up), Array("\u{1b}[A".utf8))
        XCTAssertEqual(engine.encode(.left), Array("\u{1b}[D".utf8))
        engine.feed("\u{1b}[?1h")
        XCTAssertEqual(engine.encode(.up), Array("\u{1b}OA".utf8))
        XCTAssertEqual(engine.encode(.right), Array("\u{1b}OC".utf8))
        engine.feed("\u{1b}[?1l")
        XCTAssertEqual(engine.encode(.down), Array("\u{1b}[B".utf8))
    }

    func testSpecialKeysAndModifierCombinations() throws {
        let engine = try makeEngine()
        XCTAssertEqual(engine.encode(.escape), [0x1B])
        XCTAssertEqual(engine.encode(.tab), [0x09])
        XCTAssertEqual(engine.encode(.tab, modifiers: .shift), Array("\u{1b}[Z".utf8))
        XCTAssertEqual(engine.encode(.enter), [0x0D])
        XCTAssertEqual(engine.encode(.backspace), [0x7F])
        XCTAssertEqual(engine.encode(.home), Array("\u{1b}[H".utf8))
        XCTAssertEqual(engine.encode(.end), Array("\u{1b}[F".utf8))
        XCTAssertEqual(engine.encode(.pageUp), Array("\u{1b}[5~".utf8))
        XCTAssertEqual(engine.encode(.pageDown), Array("\u{1b}[6~".utf8))
        XCTAssertEqual(engine.encode(.delete), Array("\u{1b}[3~".utf8))
        XCTAssertEqual(engine.encode(.function(1)), Array("\u{1b}OP".utf8))
        XCTAssertEqual(engine.encode(.left, modifiers: .control), Array("\u{1b}[1;5D".utf8))
        XCTAssertEqual(engine.encode(.up, modifiers: .shift), Array("\u{1b}[1;2A".utf8))

        XCTAssertEqual(engine.encode(.character("c"), modifiers: .control), [0x03])
        XCTAssertEqual(engine.encode(.character("a"), modifiers: .control), [0x01])
        XCTAssertEqual(engine.encode(.character("z"), modifiers: .control), [0x1A])
        XCTAssertEqual(engine.encode(.character("["), modifiers: .control), [0x1B])
        XCTAssertEqual(engine.encode(.character("b"), modifiers: .alt), [0x1B, UInt8(ascii: "b")])
        XCTAssertEqual(engine.encode(.character("c"), modifiers: [.control, .alt]), [0x1B, 0x03])
        XCTAssertEqual(engine.encode(.character("|")), Array("|".utf8))
        XCTAssertEqual(engine.encode(.character("A")), Array("A".utf8))
        XCTAssertEqual(engine.encode(.character("é")), Array("é".utf8))
        XCTAssertEqual(engine.encode(.character("é"), modifiers: .alt), [0x1B] + Array("é".utf8))
    }

    func testPasteIsBracketedOnlyWhenTheProgramAsks() throws {
        let engine = try makeEngine()
        XCTAssertEqual(engine.paste("ls -la"), .bytes(Array("ls -la".utf8)))
        XCTAssertEqual(engine.paste(""), .empty)
        XCTAssertEqual(engine.paste("rm -rf x\necho done\n"), .needsConfirmation(lines: 3))
        guard case let .bytes(unsafe) = engine.paste("a\nb", allowUnsafe: true) else {
            return XCTFail("confirmed paste produced no bytes")
        }
        XCTAssertEqual(unsafe.first, UInt8(ascii: "a"))
        XCTAssertFalse(unsafe.starts(with: Array("\u{1b}[200~".utf8)))

        engine.feed("\u{1b}[?2004h")
        guard case let .bytes(bracketed) = engine.paste("line one\nline two") else {
            return XCTFail("bracketed paste needed confirmation")
        }
        XCTAssertTrue(bracketed.starts(with: Array("\u{1b}[200~".utf8)))
        XCTAssertEqual(Array(bracketed.suffix(6)), Array("\u{1b}[201~".utf8))
        XCTAssertNotNil(String(bytes: bracketed, encoding: .utf8)?.range(of: "line one"))
    }

    func testPasteRejectsOversizedText() throws {
        var limits = TerminalEngine.Limits()
        limits.pasteBytes = 16
        let engine = try makeEngine(limits: limits)
        XCTAssertEqual(engine.paste(String(repeating: "x", count: 17)), .tooLarge)
        XCTAssertEqual(engine.paste(String(repeating: "x", count: 16)), .bytes(Array(repeating: UInt8(ascii: "x"), count: 16)))
    }

    func testTouchSelectionSelectsWordsAndCopiesText() throws {
        let engine = try makeEngine()
        engine.resize(TerminalGridSize(columns: 40, rows: 10), cellWidthPixels: 10, cellHeightPixels: 20)
        engine.feed("hello brave world")
        XCTAssertFalse(engine.hasSelection)
        XCTAssertTrue(engine.beginSelection(column: 7, row: 0, pixelX: 7 * 10 + 2, pixelY: 5))
        XCTAssertEqual(engine.selectedText, "brave")
        let frame = try XCTUnwrap(engine.frame())
        XCTAssertEqual(frame.rows[0]?.selection, 6...10)

        engine.extendSelection(column: 14, row: 0, pixelX: 14 * 10 + 5, pixelY: 5)
        engine.endSelectionGesture()
        XCTAssertEqual(engine.selectedText, "brave world")

        engine.clearSelection()
        XCTAssertFalse(engine.hasSelection)
        XCTAssertNil(engine.selectedText)

        engine.selectAll()
        XCTAssertEqual(engine.selectedText, "hello brave world")
    }

    func testClosedEngineIgnoresEverything() throws {
        let engine = try makeEngine()
        engine.feed("text")
        engine.close()
        XCTAssertTrue(engine.isClosed)
        XCTAssertEqual(engine.feed("\u{1b}[6n"), [])
        XCTAssertNil(engine.frame())
        XCTAssertEqual(engine.encode(.up), [])
        XCTAssertEqual(engine.paste("x"), .empty)
        XCTAssertNil(engine.plainText())
        engine.close()
    }

    func testEnginesAreReleasedWithTheirHandles() throws {
        weak var released: TerminalEngine?
        do {
            let engine = try makeEngine()
            engine.feed("bye")
            released = engine
        }
        XCTAssertNil(released)
    }

    func testBellIsReportedOnce() throws {
        let engine = try makeEngine()
        XCTAssertFalse(engine.takeBell())
        engine.feed("\u{07}")
        XCTAssertTrue(engine.takeBell())
        XCTAssertFalse(engine.takeBell())
    }

    func testClearScrollbackKeepsTheScreen() throws {
        let engine = try makeEngine(columns: 20, rows: 5)
        for line in 0..<50 { engine.feed("row \(line)\r\n") }
        XCTAssertGreaterThan(engine.scrollbackRows, 0)
        engine.feed("$ ")
        engine.clearScrollback()
        XCTAssertEqual(engine.scrollbackRows, 0)
        XCTAssertEqual(engine.frame()?.rows[4]?.text, "$ ")
    }

    func testPackedCellLayoutDecodesStyledEmptyWideAndGraphemeCells() throws {
        XCTAssertNotNil(GhosttyCellLayout.shared, "ghostty_type_json() must provide packed GhosttyCell layout")
        let engine = try makeEngine(columns: 40, rows: 6)
        // Exercise: default ASCII, SGR fg/bg/bold/inverse, bg-only spaces, wide CJK, combining grapheme, trailing empty cells.
        engine.feed("plain \u{1b}[1;31;44mboldred\u{1b}[0m \u{1b}[42m   \u{1b}[0m 日本 e\u{0301} \u{1b}[7minv\u{1b}[0m\r\n")
        engine.feed("\u{1b}[48;2;10;20;30m\u{1b}[K") // BCE background-only RGB fill across entire row
        let frame = try XCTUnwrap(engine.frame())
        let row0 = try XCTUnwrap(frame.rows[0])
        XCTAssertTrue(row0.runs.contains { $0.text == "plain " })
        XCTAssertTrue(row0.runs.contains { $0.text == "boldred" && $0.style.bold && $0.style.background == TerminalTheme.console.ansi[4] })
        XCTAssertTrue(row0.runs.contains { $0.text == "   " && $0.style.background == TerminalTheme.console.ansi[2] })
        XCTAssertTrue(row0.runs.contains { $0.text == "日" && $0.width == 2 })
        XCTAssertTrue(row0.runs.contains { $0.text == "本" && $0.width == 2 })
        XCTAssertTrue(row0.runs.contains { $0.text == "e\u{0301}" && $0.width == 1 })
        XCTAssertTrue(row0.runs.contains { $0.text == "inv" && $0.style.background == TerminalTheme.console.foreground })

        let row1 = try XCTUnwrap(frame.rows[1])
        XCTAssertEqual(row1.runs.count, 1, "Contiguous RGB background fill should coalesce into one run")
        XCTAssertEqual(row1.runs[0].width, 40)
        XCTAssertEqual(row1.runs[0].style.background, TerminalRGB(red: 10, green: 20, blue: 30))
    }
}

/// Deterministic generator for the fuzz test.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
