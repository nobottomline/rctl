import Foundation
import GhosttyVt

/// A VT terminal backed by libghostty-vt: feed it PTY output, read frames to
/// draw, and encode keys and pastes for the PTY.
///
/// The engine owns every libghostty handle. It is confined to the main actor
/// (feeding, drawing and input all happen there, a frame at a time), and the
/// handles are freed when the engine is closed or released, whichever comes
/// first. A closed engine ignores input and produces no frames.
@MainActor
public final class TerminalEngine {
    public struct Limits: Sendable {
        /// Scrollback kept above the screen, in lines.
        public var scrollbackLines = 5_000
        /// Upper bound for scrollback memory (whole pages of about 400 KB).
        public var scrollbackBytes = 8 * 1024 * 1024
        /// Bytes of replies a program can queue for the PTY between drains
        /// (device attribute and cursor position reports).
        public var replyBytes = 64 * 1024
        /// Largest paste accepted, in UTF-8 bytes.
        public var pasteBytes = 256 * 1024

        public init() {}
    }

    public private(set) var size: TerminalGridSize
    public let theme: TerminalTheme
    public let limits: Limits
    public var isClosed: Bool { handles == nil }

    private var handles: GhosttyHandles?
    private var cellPixels: (width: UInt32, height: UInt32) = (8, 16)
    private var scratch = [UInt8](repeating: 0, count: 64)

    public init(size: TerminalGridSize, theme: TerminalTheme = .console, limits: Limits = Limits()) throws {
        self.size = size
        self.theme = theme
        self.limits = limits
        let handles = try GhosttyHandles(columns: UInt16(size.columns), rows: UInt16(size.rows), replyLimit: limits.replyBytes)
        self.handles = handles
        configure(handles)
    }

    /// Frees the terminal now. Later calls do nothing.
    public func close() {
        handles = nil
    }

    // MARK: Output from the PTY

    /// Processes PTY output. Returns bytes the terminal must send back to the
    /// PTY (answers to device queries), in order.
    @discardableResult
    public func feed(_ bytes: UnsafeRawBufferPointer) -> [UInt8] {
        guard let handles, let base = bytes.baseAddress, !bytes.isEmpty else { return [] }
        ghostty_terminal_vt_write(handles.terminal, base.assumingMemoryBound(to: UInt8.self), bytes.count)
        return handles.callbacks.takeReplies()
    }

    @discardableResult
    public func feed(_ data: Data) -> [UInt8] {
        data.withUnsafeBytes { feed($0) }
    }

    @discardableResult
    public func feed(_ text: String) -> [UInt8] {
        var text = text
        return text.withUTF8 { feed(UnsafeRawBufferPointer($0)) }
    }

    /// True once per bell (BEL) since the last call.
    public func takeBell() -> Bool {
        handles?.callbacks.takeBell() ?? false
    }

    // MARK: Geometry

    /// Changes the grid. `cellPixels` is the device-pixel size of one cell,
    /// used for pixel size reports and selection geometry.
    public func resize(_ next: TerminalGridSize, cellWidthPixels: UInt32, cellHeightPixels: UInt32) {
        guard let handles else { return }
        cellPixels = (max(cellWidthPixels, 1), max(cellHeightPixels, 1))
        guard ghostty_terminal_resize(handles.terminal, UInt16(next.columns), UInt16(next.rows),
                                      cellPixels.width, cellPixels.height) == GHOSTTY_SUCCESS else { return }
        size = next
    }

    // MARK: Viewport

    public func scrollViewport(byRows delta: Int) {
        guard let handles, delta != 0 else { return }
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA
        behavior.value.delta = delta
        ghostty_terminal_scroll_viewport(handles.terminal, behavior)
    }

    public func scrollToBottom() {
        guard let handles else { return }
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM
        ghostty_terminal_scroll_viewport(handles.terminal, behavior)
    }

    public var scrollPosition: TerminalScrollPosition {
        guard let handles else { return TerminalScrollPosition(total: 0, offset: 0, visible: 0) }
        var bar = GhosttyTerminalScrollbar()
        guard ghostty_terminal_get(handles.terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar) == GHOSTTY_SUCCESS else {
            return TerminalScrollPosition(total: size.rows, offset: 0, visible: size.rows)
        }
        return TerminalScrollPosition(total: Int(clamping: bar.total), offset: Int(clamping: bar.offset), visible: Int(clamping: bar.len))
    }

    /// Lines kept above the screen.
    public var scrollbackRows: Int {
        guard let handles else { return 0 }
        var rows = 0
        ghostty_terminal_get(handles.terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &rows)
        return rows
    }

    public var isAlternateScreen: Bool {
        guard let handles else { return false }
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        ghostty_terminal_get(handles.terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
        return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    /// Erases the scrollback (ED 3) without touching the screen or the PTY.
    public func clearScrollback() {
        feed("\u{1b}[3J")
    }

    // MARK: Rendering

    /// Reads what changed since the previous call and marks it clean. Rows
    /// absent from `rows` are unchanged.
    public func frame() -> TerminalFrame? {
        guard let handles else { return nil }
        let state = handles.renderState
        guard ghostty_render_state_update(state, handles.terminal) == GHOSTTY_SUCCESS else { return nil }

        var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty)

        var colors = GhosttyRenderStateColors()
        colors.size = MemoryLayout<GhosttyRenderStateColors>.size
        ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors)
        let background = TerminalRGB(colors.background)
        let foreground = TerminalRGB(colors.foreground)

        var rows: [Int: TerminalRowContent] = [:]
        let full = dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL
        if dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE {
            rows.reserveCapacity(full ? size.rows : 4)
            var iterator: GhosttyRenderStateRowIterator? = handles.rowIterator
            ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &iterator)
            if full {
                var y = 0
                while ghostty_render_state_row_iterator_next(iterator) {
                    rows[y] = readRow(iterator, handles: handles, foreground: foreground, background: background)
                    y += 1
                }
            } else {
                var y: UInt16 = 0
                while ghostty_render_state_row_iterator_next_dirty(iterator, &y) {
                    rows[Int(y)] = readRow(iterator, handles: handles, foreground: foreground, background: background)
                }
            }
        }

        var cursorState = GhosttyRenderStateCursor()
        cursorState.size = MemoryLayout<GhosttyRenderStateCursor>.size
        var cursor: TerminalCursor?
        if ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursorState) == GHOSTTY_SUCCESS,
           cursorState.viewport_has_value {
            cursor = TerminalCursor(
                column: Int(cursorState.viewport_x), row: Int(cursorState.viewport_y),
                visible: cursorState.visible, shape: TerminalCursorShape(cursorState.visual_style),
                wide: cursorState.wide_tail
            )
        }
        ghostty_render_state_clean(state)

        return TerminalFrame(
            size: size, isFull: full, rows: rows, cursor: cursor,
            background: background, foreground: foreground,
            cursorColor: colors.cursor_has_value ? TerminalRGB(colors.cursor) : theme.cursor,
            scroll: scrollPosition, isAlternateScreen: isAlternateScreen
        )
    }

    /// The whole screen and scrollback as plain text, trailing blanks trimmed.
    public func plainText(selectionOnly: Bool = false) -> String? {
        guard let handles else { return nil }
        var selection = GhosttySelection()
        if selectionOnly {
            guard ghostty_terminal_get(handles.terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) == GHOSTTY_SUCCESS else {
                return nil
            }
        }
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, handles.terminal) == GHOSTTY_SUCCESS, let formatter else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var emit = GHOSTTY_FORMATTER_FORMAT_PLAIN
        var trim = true
        var unwrap = true
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EMIT, &emit)
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &trim)
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap)
        if selectionOnly {
            ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection)
        }
        var buffer: UnsafeMutablePointer<UInt8>?
        var length = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &buffer, &length) == GHOSTTY_SUCCESS, let buffer else { return nil }
        defer { ghostty_free(nil, buffer, length) }
        return String(decoding: UnsafeBufferPointer(start: buffer, count: length), as: UTF8.self)
    }

    // MARK: Input

    /// Bytes for a key press in the terminal's current modes (application
    /// cursor keys, keypad mode, Kitty keyboard flags). Empty when the key
    /// has no encoding.
    public func encode(_ key: TerminalKey, modifiers: TerminalModifiers = []) -> [UInt8] {
        guard let handles else { return [] }
        let encoder = handles.keyEncoder
        let event = handles.keyEvent
        ghostty_key_encoder_set_from_terminal(encoder, handles.terminal)
        // Alt is a meta key that sends ESC before the key, as most terminal
        // programs expect, rather than an Option key that changes the text.
        var altPrefix = true
        var optionAsAlt = GHOSTTY_OPTION_AS_ALT_TRUE
        ghostty_key_encoder_set(encoder, GHOSTTY_KEY_ENCODER_OPT_ALT_ESC_PREFIX, &altPrefix)
        ghostty_key_encoder_set(encoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &optionAsAlt)

        // Without the Kitty keyboard protocol, Control with a character is
        // the classic C0 control code (^C, ^[, ^_), as xterm and the browser
        // client send it.
        if case let .character(character) = key, modifiers.contains(.control),
           let control = Self.controlCode(character), kittyKeyboardFlags(handles) == 0 {
            return modifiers.contains(.alt) ? [0x1B, control] : [control]
        }

        let mapping = TerminalKeyMapping.map(key)
        var mods: GhosttyMods = 0
        let effective = modifiers.union(mapping.impliedModifiers)
        if effective.contains(.shift) { mods |= GhosttyMods(GHOSTTY_MODS_SHIFT) }
        if effective.contains(.control) { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
        if effective.contains(.alt) { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }

        ghostty_key_event_set_action(event, GHOSTTY_KEY_ACTION_PRESS)
        ghostty_key_event_set_key(event, mapping.key)
        ghostty_key_event_set_mods(event, mods)
        ghostty_key_event_set_consumed_mods(event, mapping.impliedModifiers.contains(.shift) ? GhosttyMods(GHOSTTY_MODS_SHIFT) : 0)
        ghostty_key_event_set_unshifted_codepoint(event, mapping.unshiftedCodepoint)

        var written = 0
        var result: GhosttyResult
        if var text = mapping.text {
            result = text.withUTF8 { utf8 in
                ghostty_key_event_set_utf8(event, GhosttyString(ptr: utf8.baseAddress, len: utf8.count))
                return encodeEvent(encoder, event, &written)
            }
        } else {
            ghostty_key_event_set_utf8(event, GhosttyString(ptr: nil, len: 0))
            result = encodeEvent(encoder, event, &written)
        }
        ghostty_key_event_set_utf8(event, GhosttyString(ptr: nil, len: 0))
        if result == GHOSTTY_SUCCESS, written > 0 {
            return Array(scratch[0..<written])
        }
        // Keys the encoder has no sequence for still type their text.
        guard case let .character(character) = key else { return [] }
        let text = Array(String(character).utf8)
        return effective.contains(.alt) ? [0x1B] + text : text
    }

    /// Letters and `@[\\]^_?` with Control, as C0 codes.
    static func controlCode(_ character: Character) -> UInt8? {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first, scalar.isASCII else { return nil }
        let value = UInt8(scalar.value)
        switch value {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): return value - UInt8(ascii: "a") + 1
        case 0x40...0x5F: return value & 0x1F
        case UInt8(ascii: " "): return 0
        case UInt8(ascii: "?"): return 0x7F
        default: return nil
        }
    }

    private func kittyKeyboardFlags(_ handles: GhosttyHandles) -> UInt8 {
        var flags: UInt8 = 0
        ghostty_terminal_get(handles.terminal, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &flags)
        return flags
    }

    private func encodeEvent(_ encoder: GhosttyKeyEncoder, _ event: GhosttyKeyEvent, _ written: inout Int) -> GhosttyResult {
        var result = scratch.withUnsafeMutableBufferPointer { buffer in
            ghostty_key_encoder_encode(encoder, event, buffer.baseAddress, buffer.count, &written)
        }
        if result == GHOSTTY_OUT_OF_SPACE, written > scratch.count, written <= 4096 {
            scratch = [UInt8](repeating: 0, count: written)
            result = scratch.withUnsafeMutableBufferPointer { buffer in
                ghostty_key_encoder_encode(encoder, event, buffer.baseAddress, buffer.count, &written)
            }
        }
        return result
    }

    /// Bytes for pasted text, framed for bracketed paste when the program
    /// asked for it. Text that could run commands on its own is refused
    /// unless `allowUnsafe`.
    public func paste(_ text: String, allowUnsafe: Bool = false) -> TerminalPasteResult {
        guard let handles else { return .empty }
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return .empty }
        guard bytes.count <= limits.pasteBytes else { return .tooLarge }

        let source = PasteSource(bytes: bytes)
        handles.callbacks.beginCapture(limit: bytes.count * 2 + 64)
        var pasted = false
        let result: GhosttyResult = withExtendedLifetime(source) {
            var mime = "text/plain"
            return mime.withUTF8 { mimeBytes in
                var mimeString = GhosttyString(ptr: mimeBytes.baseAddress, len: mimeBytes.count)
                return withUnsafePointer(to: &mimeString) { mimes in
                    var paste = GhosttyPaste()
                    paste.size = MemoryLayout<GhosttyPaste>.size
                    paste.location = GHOSTTY_CLIPBOARD_LOCATION_STANDARD
                    paste.source = GHOSTTY_PASTE_SOURCE_CLIPBOARD
                    paste.mimes = mimes
                    paste.mimes_len = 1
                    paste.reader = GhosttyMimeReader(read: pasteRead, userdata: Unmanaged.passUnretained(source).toOpaque())
                    paste.allow_unsafe = allowUnsafe
                    return ghostty_terminal_paste(handles.terminal, &paste, &pasted)
                }
            }
        }
        let output = handles.callbacks.endCapture()
        if result == GHOSTTY_REJECTED {
            return .needsConfirmation(lines: bytes.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 })
        }
        guard result == GHOSTTY_SUCCESS, pasted, let output else { return output == nil ? .tooLarge : .empty }
        return output.isEmpty ? .empty : .bytes(output)
    }

    // MARK: Selection

    public var hasSelection: Bool {
        guard let handles else { return false }
        var selection = GhosttySelection()
        return ghostty_terminal_get(handles.terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) == GHOSTTY_SUCCESS
    }

    /// Starts a touch selection at a viewport cell: the word under the finger
    /// is selected, as a long press does in a text view, and dragging later
    /// extends the selection a word at a time.
    @discardableResult
    public func beginSelection(column: Int, row: Int, pixelX: Double, pixelY: Double) -> Bool {
        guard let handles, var ref = gridRef(column: column, row: row) else { return false }
        let gesture = handles.gesture
        ghostty_selection_gesture_reset(gesture, handles.terminal)
        let press = SelectionEvent(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS)
        guard let event = press.handle else { return false }
        var position = GhosttySurfacePosition(x: pixelX, y: pixelY)
        // A touch press behaves like a double click: words, not cells.
        var behaviors = GhosttySelectionGestureBehaviors(
            single_click: GHOSTTY_SELECTION_GESTURE_BEHAVIOR_WORD,
            double_click: GHOSTTY_SELECTION_GESTURE_BEHAVIOR_WORD,
            triple_click: GHOSTTY_SELECTION_GESTURE_BEHAVIOR_LINE
        )
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref)
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position)
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_BEHAVIORS, &behaviors)
        var selection = GhosttySelection()
        if ghostty_selection_gesture_event(gesture, handles.terminal, event, &selection) != GHOSTTY_SUCCESS {
            var options = GhosttyTerminalSelectWordOptions()
            options.size = MemoryLayout<GhosttyTerminalSelectWordOptions>.size
            options.ref = ref
            guard ghostty_terminal_select_word(handles.terminal, &options, &selection) == GHOSTTY_SUCCESS else { return false }
        }
        return ghostty_terminal_set(handles.terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS
    }

    /// Extends the selection that `beginSelection` started to a viewport cell.
    public func extendSelection(column: Int, row: Int, pixelX: Double, pixelY: Double) {
        guard let handles, var ref = gridRef(column: column, row: row) else { return }
        let drag = SelectionEvent(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG)
        guard let event = drag.handle else { return }
        var position = GhosttySurfacePosition(x: pixelX, y: pixelY)
        var geometry = GhosttySelectionGestureGeometry(
            columns: UInt32(size.columns), cell_width: cellPixels.width, padding_left: 0,
            screen_height: cellPixels.height * UInt32(size.rows)
        )
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref)
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &position)
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &geometry)
        var selection = GhosttySelection()
        if ghostty_selection_gesture_event(handles.gesture, handles.terminal, event, &selection) == GHOSTTY_SUCCESS {
            ghostty_terminal_set(handles.terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection)
        }
    }

    public func endSelectionGesture() {
        guard let handles else { return }
        let release = SelectionEvent(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_RELEASE)
        if let event = release.handle {
            ghostty_selection_gesture_event(handles.gesture, handles.terminal, event, nil)
        }
    }

    public func selectAll() {
        guard let handles else { return }
        var selection = GhosttySelection()
        if ghostty_terminal_select_all(handles.terminal, &selection) == GHOSTTY_SUCCESS {
            ghostty_terminal_set(handles.terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection)
        }
    }

    public func clearSelection() {
        guard let handles else { return }
        ghostty_selection_gesture_reset(handles.gesture, handles.terminal)
        ghostty_terminal_set(handles.terminal, GHOSTTY_TERMINAL_OPT_SELECTION, nil)
    }

    public var selectedText: String? {
        guard hasSelection, let text = plainText(selectionOnly: true), !text.isEmpty else { return nil }
        return text
    }

    // MARK: Internals

    private func configure(_ handles: GhosttyHandles) {
        let terminal = handles.terminal
        var lines = limits.scrollbackLines
        var bytes = limits.scrollbackBytes
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &lines)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes)
        // Images are not drawn here; keep none in memory.
        var imageBytes: UInt64 = 0
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &imageBytes)

        var foreground = GhosttyColorRgb(theme.foreground)
        var background = GhosttyColorRgb(theme.background)
        var cursor = GhosttyColorRgb(theme.cursor)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background)
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor)
        var palette = theme.palette.map(GhosttyColorRgb.init)
        palette.withUnsafeMutableBufferPointer { buffer in
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, buffer.baseAddress)
        }
    }

    private func gridRef(column: Int, row: Int) -> GhosttyGridRef? {
        guard let handles else { return nil }
        let x = UInt16(min(max(column, 0), size.columns - 1))
        let y = UInt32(min(max(row, 0), size.rows - 1))
        let point = GhosttyPoint(tag: GHOSTTY_POINT_TAG_VIEWPORT, value: GhosttyPointValue(coordinate: GhosttyPointCoordinate(x: x, y: y)))
        var ref = GhosttyGridRef()
        guard ghostty_terminal_grid_ref(handles.terminal, point, &ref) == GHOSTTY_SUCCESS else { return nil }
        return ref
    }

    private func readRow(_ iterator: GhosttyRenderStateRowIterator?, handles: GhosttyHandles,
                         foreground: TerminalRGB, background: TerminalRGB) -> TerminalRowContent {
        var row = TerminalRowContent()
        var rowSelection = GhosttyRenderStateRowSelection()
        rowSelection.size = MemoryLayout<GhosttyRenderStateRowSelection>.size
        if ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &rowSelection) == GHOSTTY_SUCCESS,
           rowSelection.end_x >= rowSelection.start_x {
            row.selection = Int(rowSelection.start_x)...Int(rowSelection.end_x)
        }

        // Fast bulk read of the row's raw packed cells decoded using the
        // authoritative `ghostty_type_json()` manifest (no hardcoded bit offsets).
        var rawView = GhosttyCellsView(ptr: nil, len: 0)
        guard let layout = GhosttyCellLayout.shared,
              ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW, &rawView) == GHOSTTY_SUCCESS,
              let rawPtr = rawView.ptr, rawView.len > 0 else {
            return readRowFallback(iterator, handles: handles, foreground: foreground, background: background, row: row)
        }

        let defaultStyle = TerminalTextStyle(foreground: foreground, background: nil)
        var cells: GhosttyRenderStateRowCells? = handles.rowCells
        var cellsLoaded = false
        var cachedStyleID: UInt16 = 0
        var cachedStyle = defaultStyle

        let count = rawView.len
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { runBuf in
            guard let runBase = runBuf.baseAddress else { return }
            var runStart = -1
            var runLen = 0
            var runStyle = defaultStyle

            @inline(__always)
            func flushRun() {
                guard runLen > 0 else { return }
                let text = String(decoding: UnsafeBufferPointer(start: runBase, count: runLen), as: UTF8.self)
                row.runs.append(TerminalRun(column: runStart, width: runLen, text: text, style: runStyle))
                runLen = 0
                runStart = -1
            }

            @inline(__always)
            func appendASCII(_ byte: UInt8, column: Int, style: TerminalTextStyle) {
                if runLen > 0, runStyle == style, runStart + runLen == column {
                    runBase[runLen] = byte
                    runLen += 1
                } else {
                    if runLen > 0 { flushRun() }
                    runStart = column
                    runStyle = style
                    runBase[0] = byte
                    runLen = 1
                }
            }

            @inline(__always)
            func ensureCellsLoaded() -> Bool {
                if cellsLoaded { return true }
                if ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells) == GHOSTTY_SUCCESS {
                    cellsLoaded = true
                    return true
                }
                return false
            }

            @inline(__always)
            func resolveSelectedStyle(column: Int) -> TerminalTextStyle {
                guard ensureCellsLoaded(),
                      ghostty_render_state_row_cells_select(cells, UInt16(column)) == GHOSTTY_SUCCESS else {
                    return defaultStyle
                }
                var style = GhosttyStyle()
                ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style)
                var fg = GhosttyColorRgb()
                let fgResult = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg)
                var bg = GhosttyColorRgb()
                let bgResult = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg)
                return TerminalTextStyle(
                    style: style,
                    foreground: fgResult == GHOSTTY_SUCCESS ? TerminalRGB(fg) : foreground,
                    background: bgResult == GHOSTTY_SUCCESS ? TerminalRGB(bg) : nil,
                    defaultBackground: background
                )
            }

            @inline(__always)
            func styleForID(_ styleID: UInt16, column: Int) -> TerminalTextStyle {
                if styleID == 0 { return defaultStyle }
                if styleID == cachedStyleID { return cachedStyle }
                let resolved = resolveSelectedStyle(column: column)
                cachedStyleID = styleID
                cachedStyle = resolved
                return resolved
            }

            let tagCodepoint = UInt32(GHOSTTY_CELL_CONTENT_CODEPOINT.rawValue)
            let tagBgPalette = UInt32(GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE.rawValue)
            let tagBgRGB = UInt32(GHOSTTY_CELL_CONTENT_BG_COLOR_RGB.rawValue)
            let wideNarrow = UInt32(GHOSTTY_CELL_WIDE_NARROW.rawValue)
            let wideWide = UInt32(GHOSTTY_CELL_WIDE_WIDE.rawValue)

            for column in 0..<count {
                let raw = rawPtr[column]
                let contentTag = layout.contentTag(raw)
                let wide = layout.wide(raw)

                // Fast path for spacer cells
                if wide != wideNarrow && wide != wideWide {
                    if runLen > 0 { flushRun() }
                    continue
                }

                let styleID = layout.styleID(raw)
                if contentTag == tagCodepoint {
                    let codepoint = layout.codepoint(raw)
                    if styleID == 0 {
                        if codepoint == 0 {
                            if runLen > 0 { flushRun() }
                            continue
                        }
                        if wide == wideNarrow && codepoint >= 0x20 && codepoint <= 0x7E {
                            appendASCII(UInt8(codepoint), column: column, style: defaultStyle)
                            continue
                        }
                        if runLen > 0 { flushRun() }
                        let width = wide == wideWide ? 2 : 1
                        let glyph = Unicode.Scalar(codepoint).map(String.init) ?? "\u{FFFD}"
                        row.runs.append(TerminalRun(column: column, width: width, text: glyph, style: defaultStyle))
                        continue
                    }

                    let resolved = styleForID(styleID, column: column)
                    if codepoint == 0 {
                        if resolved.background == nil {
                            if runLen > 0 { flushRun() }
                        } else if wide == wideNarrow {
                            appendASCII(0x20, column: column, style: resolved)
                        } else {
                            if runLen > 0 { flushRun() }
                            row.runs.append(TerminalRun(column: column, width: 2, text: " ", style: resolved))
                        }
                    } else if wide == wideNarrow && codepoint >= 0x20 && codepoint <= 0x7E {
                        appendASCII(UInt8(codepoint), column: column, style: resolved)
                    } else {
                        if runLen > 0 { flushRun() }
                        let width = wide == wideWide ? 2 : 1
                        let glyph = Unicode.Scalar(codepoint).map(String.init) ?? "\u{FFFD}"
                        row.runs.append(TerminalRun(column: column, width: width, text: glyph, style: resolved))
                    }
                } else if contentTag == tagBgPalette || contentTag == tagBgRGB {
                    let resolved = resolveSelectedStyle(column: column)
                    if resolved.background == nil {
                        if runLen > 0 { flushRun() }
                    } else if wide == wideNarrow {
                        appendASCII(0x20, column: column, style: resolved)
                    } else {
                        if runLen > 0 { flushRun() }
                        row.runs.append(TerminalRun(column: column, width: 2, text: " ", style: resolved))
                    }
                } else {
                    // Multi-codepoint grapheme cluster
                    let resolved = styleForID(styleID, column: column)
                    let text: String
                    if ensureCellsLoaded(), ghostty_render_state_row_cells_select(cells, UInt16(column)) == GHOSTTY_SUCCESS {
                        text = cellText(cells)
                    } else {
                        text = ""
                    }
                    if text.isEmpty, resolved.background == nil {
                        if runLen > 0 { flushRun() }
                        continue
                    }
                    let glyph = text.isEmpty ? " " : text
                    let width = wide == wideWide ? 2 : 1
                    if width == 1 && glyph.utf8.count == 1, let byte = glyph.utf8.first, byte >= 0x20 && byte <= 0x7E {
                        appendASCII(byte, column: column, style: resolved)
                    } else {
                        if runLen > 0 { flushRun() }
                        row.runs.append(TerminalRun(column: column, width: width, text: glyph, style: resolved))
                    }
                }
            }
            if runLen > 0 { flushRun() }
        }
        return row
    }

    private func readRowFallback(_ iterator: GhosttyRenderStateRowIterator?, handles: GhosttyHandles,
                                 foreground: TerminalRGB, background: TerminalRGB,
                                 row initialRow: TerminalRowContent) -> TerminalRowContent {
        var row = initialRow
        var cells: GhosttyRenderStateRowCells? = handles.rowCells
        guard ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells) == GHOSTTY_SUCCESS else {
            return row
        }
        var column = 0
        var groupable = false
        while ghostty_render_state_row_cells_next(cells) {
            defer { column += 1 }
            var raw: GhosttyCell = 0
            ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw)
            var wide = GHOSTTY_CELL_WIDE_NARROW
            ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
            if wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD {
                groupable = false
                continue
            }
            let width = wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : 1
            var style = GhosttyStyle()
            ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style)
            var fg = GhosttyColorRgb()
            let fgResult = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg)
            var bg = GhosttyColorRgb()
            let bgResult = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg)
            let resolved = TerminalTextStyle(
                style: style,
                foreground: fgResult == GHOSTTY_SUCCESS ? TerminalRGB(fg) : foreground,
                background: bgResult == GHOSTTY_SUCCESS ? TerminalRGB(bg) : nil,
                defaultBackground: background
            )
            let text = cellText(cells)
            if text.isEmpty, resolved.background == nil {
                groupable = false
                continue
            }
            let glyph = text.isEmpty ? " " : text
            let ascii = width == 1 && glyph.utf8.count == 1 && (0x20...0x7E).contains(glyph.utf8.first!)
            if ascii, groupable, var last = row.runs.last, last.style == resolved, last.column + last.width == column {
                last.text += glyph
                last.width += 1
                row.runs[row.runs.count - 1] = last
            } else {
                row.runs.append(TerminalRun(column: column, width: width, text: glyph, style: resolved))
            }
            groupable = ascii
        }
        return row
    }

    private func cellText(_ cells: GhosttyRenderStateRowCells?) -> String {
        var length: UInt32 = 0
        ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &length)
        guard length > 0 else { return "" }
        var result = scratch.withUnsafeMutableBufferPointer { buffer in
            var out = GhosttyBuffer(ptr: buffer.baseAddress, cap: buffer.count, len: 0)
            let status = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &out)
            return (status, out.len)
        }
        if result.0 == GHOSTTY_OUT_OF_SPACE, result.1 <= 4096 {
            scratch = [UInt8](repeating: 0, count: max(result.1, scratch.count * 2))
            result = scratch.withUnsafeMutableBufferPointer { buffer in
                var out = GhosttyBuffer(ptr: buffer.baseAddress, cap: buffer.count, len: 0)
                let status = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &out)
                return (status, out.len)
            }
        }
        guard result.0 == GHOSTTY_SUCCESS else { return "\u{FFFD}" }
        return String(decoding: scratch[0..<min(result.1, scratch.count)], as: UTF8.self)
    }
}

// MARK: - Handles

/// Owns the libghostty objects of one terminal and frees them in dependency
/// order. Not shared: only `TerminalEngine` holds it.
private final class GhosttyHandles {
    let terminal: GhosttyTerminal
    let renderState: GhosttyRenderState
    let rowIterator: GhosttyRenderStateRowIterator
    let rowCells: GhosttyRenderStateRowCells
    let keyEncoder: GhosttyKeyEncoder
    let keyEvent: GhosttyKeyEvent
    let gesture: GhosttySelectionGesture
    let callbacks: TerminalCallbacks

    init(columns: UInt16, rows: UInt16, replyLimit: Int) throws {
        var terminal: GhosttyTerminal?
        var renderState: GhosttyRenderState?
        var rowIterator: GhosttyRenderStateRowIterator?
        var rowCells: GhosttyRenderStateRowCells?
        var keyEncoder: GhosttyKeyEncoder?
        var keyEvent: GhosttyKeyEvent?
        var gesture: GhosttySelectionGesture?
        let created = ghostty_terminal_new(nil, &terminal, columns, rows) == GHOSTTY_SUCCESS
            && ghostty_render_state_new(nil, &renderState) == GHOSTTY_SUCCESS
            && ghostty_render_state_row_iterator_new(nil, &rowIterator) == GHOSTTY_SUCCESS
            && ghostty_render_state_row_cells_new(nil, &rowCells) == GHOSTTY_SUCCESS
            && ghostty_key_encoder_new(nil, &keyEncoder) == GHOSTTY_SUCCESS
            && ghostty_key_event_new(nil, &keyEvent) == GHOSTTY_SUCCESS
            && ghostty_selection_gesture_new(nil, &gesture) == GHOSTTY_SUCCESS
        guard created, let terminal, let renderState, let rowIterator, let rowCells, let keyEncoder, let keyEvent, let gesture else {
            if let gesture, let terminal { ghostty_selection_gesture_free(gesture, terminal) }
            if let keyEvent { ghostty_key_event_free(keyEvent) }
            if let keyEncoder { ghostty_key_encoder_free(keyEncoder) }
            if let rowCells { ghostty_render_state_row_cells_free(rowCells) }
            if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator) }
            if let renderState { ghostty_render_state_free(renderState) }
            if let terminal { ghostty_terminal_free(terminal) }
            throw TerminalEngineError.outOfMemory
        }
        self.terminal = terminal
        self.renderState = renderState
        self.rowIterator = rowIterator
        self.rowCells = rowCells
        self.keyEncoder = keyEncoder
        self.keyEvent = keyEvent
        self.gesture = gesture
        callbacks = TerminalCallbacks(replyLimit: replyLimit)

        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, Unmanaged.passUnretained(callbacks).toOpaque())
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(writePty, to: UnsafeRawPointer.self))
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(ringBell, to: UnsafeRawPointer.self))
    }

    deinit {
        ghostty_selection_gesture_free(gesture, terminal)
        ghostty_key_event_free(keyEvent)
        ghostty_key_encoder_free(keyEncoder)
        ghostty_render_state_row_cells_free(rowCells)
        ghostty_render_state_row_iterator_free(rowIterator)
        ghostty_render_state_free(renderState)
        ghostty_terminal_free(terminal)
    }
}

public enum TerminalEngineError: Error, Equatable {
    case outOfMemory
}

/// Collects what the terminal asks of its host while `vt_write` or `paste`
/// runs. Used only synchronously inside those calls, on the engine's actor.
private final class TerminalCallbacks {
    private let replyLimit: Int
    private var replies: [UInt8] = []
    private var bell = false
    private var capture: [UInt8]?
    private var captureLimit = 0
    private var captureOverflow = false

    init(replyLimit: Int) {
        self.replyLimit = replyLimit
    }

    func write(_ bytes: UnsafeBufferPointer<UInt8>) {
        if capture != nil {
            guard !captureOverflow, capture!.count + bytes.count <= captureLimit else {
                captureOverflow = true
                return
            }
            capture!.append(contentsOf: bytes)
            return
        }
        // A program flooding queries cannot grow the reply queue without bound.
        guard replies.count + bytes.count <= replyLimit else { return }
        replies.append(contentsOf: bytes)
    }

    func ring() { bell = true }

    func takeReplies() -> [UInt8] {
        guard !replies.isEmpty else { return [] }
        defer { replies.removeAll(keepingCapacity: true) }
        return replies
    }

    func takeBell() -> Bool {
        defer { bell = false }
        return bell
    }

    func beginCapture(limit: Int) {
        capture = []
        captureLimit = limit
        captureOverflow = false
    }

    /// Nil when the output exceeded the limit.
    func endCapture() -> [UInt8]? {
        defer { capture = nil }
        return captureOverflow ? nil : capture
    }
}

private final class PasteSource {
    let bytes: [UInt8]
    init(bytes: [UInt8]) { self.bytes = bytes }
}

private final class SelectionEvent {
    let handle: GhosttySelectionGestureEvent?
    init(_ type: GhosttySelectionGestureEventType) {
        var event: GhosttySelectionGestureEvent?
        handle = ghostty_selection_gesture_event_new(nil, &event, type) == GHOSTTY_SUCCESS ? event : nil
    }
    deinit {
        if let handle { ghostty_selection_gesture_event_free(handle) }
    }
}

private let writePty: @convention(c) (GhosttyTerminal?, UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void = { _, userdata, data, length in
    guard let userdata, let data, length > 0 else { return }
    Unmanaged<TerminalCallbacks>.fromOpaque(userdata).takeUnretainedValue().write(UnsafeBufferPointer(start: data, count: length))
}

private let ringBell: @convention(c) (GhosttyTerminal?, UnsafeMutableRawPointer?) -> Void = { _, userdata in
    guard let userdata else { return }
    Unmanaged<TerminalCallbacks>.fromOpaque(userdata).takeUnretainedValue().ring()
}

private let pasteRead: @convention(c) (UnsafeMutableRawPointer?, GhosttyString, GhosttyWriter) -> Bool = { userdata, _, writer in
    guard let userdata, let write = writer.write else { return false }
    let source = Unmanaged<PasteSource>.fromOpaque(userdata).takeUnretainedValue()
    return source.bytes.withUnsafeBufferPointer { buffer in
        write(writer.userdata, buffer.baseAddress, buffer.count)
    }
}

// MARK: - Conversions

extension TerminalRGB {
    init(_ color: GhosttyColorRgb) {
        self.init(red: color.r, green: color.g, blue: color.b)
    }
}

extension GhosttyColorRgb {
    init(_ color: TerminalRGB) {
        self.init(r: color.red, g: color.green, b: color.blue)
    }
}

extension TerminalCursorShape {
    init(_ style: GhosttyCursorStyle) {
        switch style {
        case GHOSTTY_CURSOR_STYLE_BAR: self = .bar
        case GHOSTTY_CURSOR_STYLE_UNDERLINE: self = .underline
        case GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW: self = .hollowBlock
        default: self = .block
        }
    }
}

extension TerminalTextStyle {
    init(style: GhosttyStyle, foreground: TerminalRGB, background: TerminalRGB?, defaultBackground: TerminalRGB) {
        let flags = style.flags
        func has(_ flag: Int32) -> Bool { flags & GhosttyStyleFlags(flag) != 0 }
        if has(GHOSTTY_STYLE_FLAG_INVERSE_RAW) {
            self.init(foreground: background ?? defaultBackground, background: foreground)
        } else {
            self.init(foreground: foreground, background: background)
        }
        bold = has(GHOSTTY_STYLE_FLAG_BOLD_RAW)
        italic = has(GHOSTTY_STYLE_FLAG_ITALIC_RAW)
        faint = has(GHOSTTY_STYLE_FLAG_FAINT_RAW)
        strikethrough = has(GHOSTTY_STYLE_FLAG_STRIKETHROUGH_RAW)
        invisible = has(GHOSTTY_STYLE_FLAG_INVISIBLE_RAW)
        let underlineValue = (flags >> 8) & 0x7
        underline = TerminalUnderline(rawValue: UInt8(underlineValue)) ?? .single
    }
}

private let GHOSTTY_STYLE_FLAG_BOLD_RAW: Int32 = 1 << 0
private let GHOSTTY_STYLE_FLAG_ITALIC_RAW: Int32 = 1 << 1
private let GHOSTTY_STYLE_FLAG_FAINT_RAW: Int32 = 1 << 2
private let GHOSTTY_STYLE_FLAG_INVERSE_RAW: Int32 = 1 << 4
private let GHOSTTY_STYLE_FLAG_INVISIBLE_RAW: Int32 = 1 << 5
private let GHOSTTY_STYLE_FLAG_STRIKETHROUGH_RAW: Int32 = 1 << 6

/// Bit layout for `GhosttyCell` discovered dynamically once from the linked
/// library's authoritative `ghostty_type_json()` manifest (no hardcoded shifts).
/// Falls back to `ghostty_cell_get()` if the manifest layout ever changes.
struct GhosttyCellLayout: Sendable {
    let contentTagShift: UInt64
    let contentTagMask: UInt64
    let codepointShift: UInt64
    let codepointMask: UInt64
    let styleIDShift: UInt64
    let styleIDMask: UInt64
    let wideShift: UInt64
    let wideMask: UInt64

    static let shared: GhosttyCellLayout? = parseFromTypeJSON()

    @inline(__always)
    func contentTag(_ raw: GhosttyCell) -> UInt32 {
        UInt32((raw >> contentTagShift) & contentTagMask)
    }

    @inline(__always)
    func codepoint(_ raw: GhosttyCell) -> UInt32 {
        UInt32((raw >> codepointShift) & codepointMask)
    }

    @inline(__always)
    func styleID(_ raw: GhosttyCell) -> UInt16 {
        UInt16((raw >> styleIDShift) & styleIDMask)
    }

    @inline(__always)
    func wide(_ raw: GhosttyCell) -> UInt32 {
        UInt32((raw >> wideShift) & wideMask)
    }

    private static func parseFromTypeJSON() -> GhosttyCellLayout? {
        guard let cStr = ghostty_type_json() else { return nil }
        let data = Data(bytes: cStr, count: strlen(cStr))
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let types = root["types"] as? [String: Any],
              let cell = types["GhosttyCell"] as? [String: Any],
              cell["kind"] as? String == "packed",
              (cell["size"] as? Int) == 8,
              cell["underlying"] as? String == "u64",
              let bits = cell["bits"] as? [String: Any],
              let tag = bits["content_tag"] as? [String: Any],
              let tagLSB = tag["lsb"] as? Int, let tagWidth = tag["width"] as? Int,
              let content = bits["content"] as? [String: Any],
              let contentLSB = content["lsb"] as? Int,
              let arms = content["arms"] as? [String: Any],
              let cpArm = arms["CODEPOINT"] as? [String: Any],
              let cpBits = cpArm["bits"] as? [String: Any],
              let cp = cpBits["codepoint"] as? [String: Any],
              let cpRelLSB = cp["lsb"] as? Int, let cpWidth = cp["width"] as? Int,
              let style = bits["style_id"] as? [String: Any],
              let styleLSB = style["lsb"] as? Int, let styleWidth = style["width"] as? Int,
              let wide = bits["wide"] as? [String: Any],
              let wideLSB = wide["lsb"] as? Int, let wideWidth = wide["width"] as? Int,
              tagWidth > 0, tagWidth <= 32, cpWidth > 0, cpWidth <= 32,
              styleWidth > 0, styleWidth <= 16, wideWidth > 0, wideWidth <= 32,
              tagLSB + tagWidth <= 64, contentLSB + cpRelLSB + cpWidth <= 64,
              styleLSB + styleWidth <= 64, wideLSB + wideWidth <= 64 else {
            return nil
        }
        return GhosttyCellLayout(
            contentTagShift: UInt64(tagLSB),
            contentTagMask: (1 << UInt64(tagWidth)) - 1,
            codepointShift: UInt64(contentLSB + cpRelLSB),
            codepointMask: (1 << UInt64(cpWidth)) - 1,
            styleIDShift: UInt64(styleLSB),
            styleIDMask: (1 << UInt64(styleWidth)) - 1,
            wideShift: UInt64(wideLSB),
            wideMask: (1 << UInt64(wideWidth)) - 1
        )
    }
}
