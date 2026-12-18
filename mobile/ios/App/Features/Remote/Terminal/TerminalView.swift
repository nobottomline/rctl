import CoreText
import RctlTerminal
import UIKit

@MainActor
protocol TerminalViewDelegate: AnyObject {
    func terminalView(_ view: TerminalView, insert text: String)
    func terminalViewDeleteBackward(_ view: TerminalView)
    func terminalView(_ view: TerminalView, press key: TerminalKey, modifiers: TerminalModifiers)
    func terminalViewCopy(_ view: TerminalView)
    func terminalViewPaste(_ view: TerminalView)
    func terminalViewHasSelection(_ view: TerminalView) -> Bool
    func terminalViewFocusChanged(_ view: TerminalView)
}

/// Draws the terminal grid from engine frames and takes keyboard input.
///
/// Drawing: each frame replaces only the rows that changed. Rows are
/// prepared once into Core Text lines (one per run of equally styled ASCII
/// cells, one per other grapheme so it sits on its column), and only the
/// changed rows' rectangles are invalidated. Fonts and colors are cached.
///
/// Input: `UIKeyInput` with every text-changing assistance off; hardware
/// keys (arrows, Escape, Control and Alt combinations) arrive through
/// `pressesBegan` on iOS 13.4 and later and through key commands before.
final class TerminalView: UIView, UIKeyInput {
    weak var delegate: TerminalViewDelegate?

    private(set) var metrics: TerminalFontMetrics
    /// Space between the view's edge and the grid.
    let padding = UIEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
    private(set) var gridSize = TerminalGridSize(columns: 80, rows: 24)
    private var rows: [TerminalRowContent] = []
    private var prepared: [[PreparedRun]] = []
    private var cursor: TerminalCursor?
    private var cursorColor = TerminalRGB(hex: 0xF6A93B)
    private var background = TerminalTheme.console.background
    private var foreground = TerminalTheme.console.foreground
    private let selectionColor: CGColor
    private var colorCache: [TerminalRGB: CGColor] = [:]
    private var fadedColorCache: [TerminalRGB: CGColor] = [:]
    var accessoryView: UIView?

    init(metrics: TerminalFontMetrics, theme: TerminalTheme = .console) {
        self.metrics = metrics
        let selection = theme.selection
        selectionColor = UIColor(rgb: UInt32(selection.red) << 16 | UInt32(selection.green) << 8 | UInt32(selection.blue),
                                 alpha: CGFloat(theme.selectionAlpha)).cgColor
        background = theme.background
        foreground = theme.foreground
        cursorColor = theme.cursor
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = uiColor(background)
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityLabel = "Terminal"
        accessibilityHint = "Double-tap to type."
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    // MARK: Geometry

    /// The grid that fits `size` at the current font size.
    func gridSize(fitting size: CGSize) -> TerminalGridSize {
        TerminalGridSize.fitting(CGSize(width: size.width - padding.left - padding.right,
                                        height: size.height - padding.top - padding.bottom), cell: metrics.cell)
    }

    func setMetrics(_ next: TerminalFontMetrics) {
        guard next != metrics else { return }
        metrics = next
        prepared = rows.map(prepare)
        setNeedsDisplay()
    }

    /// The viewport cell under a point, clamped to the grid.
    func cell(at point: CGPoint) -> (column: Int, row: Int) {
        let column = Int(((point.x - padding.left) / metrics.cell.width).rounded(.down))
        let row = Int(((point.y - padding.top) / metrics.cell.height).rounded(.down))
        return (min(max(column, 0), gridSize.columns - 1), min(max(row, 0), gridSize.rows - 1))
    }

    func rect(forRow row: Int) -> CGRect {
        CGRect(x: 0, y: padding.top + CGFloat(row) * metrics.cell.height,
               width: bounds.width, height: metrics.cell.height).insetBy(dx: 0, dy: -1)
    }

    /// Height of the grid at `rows` rows, padding included.
    func height(forRows rows: Int) -> CGFloat {
        padding.top + padding.bottom + CGFloat(rows) * metrics.cell.height
    }

    // MARK: Frames

    func apply(_ frame: TerminalFrame) {
        if frame.size != gridSize || rows.count != frame.size.rows {
            gridSize = frame.size
            rows = Array(repeating: .empty, count: frame.size.rows)
            prepared = Array(repeating: [], count: frame.size.rows)
            setNeedsDisplay()
        }
        if frame.background != background {
            background = frame.background
            backgroundColor = uiColor(background)
            setNeedsDisplay()
        }
        if frame.foreground != foreground {
            foreground = frame.foreground
        }
        cursorColor = frame.cursorColor
        for (index, content) in frame.rows where index >= 0 && index < rows.count {
            guard content != rows[index] || frame.isFull else { continue }
            rows[index] = content
            prepared[index] = prepare(content)
            setNeedsDisplay(rect(forRow: index))
        }
        if frame.cursor != cursor {
            if let old = cursor, old.row < rows.count { setNeedsDisplay(rect(forRow: old.row)) }
            cursor = frame.cursor
            if let new = cursor, new.row < rows.count { setNeedsDisplay(rect(forRow: new.row)) }
        }
    }

    /// Visible text, for VoiceOver and tests.
    var screenText: String {
        var lines = rows.map { $0.text.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    override var accessibilityValue: String? {
        get { screenText.isEmpty ? "Empty" : screenText }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        becomeFirstResponder()
    }

    // MARK: Drawing

    private struct PreparedRun {
        var x: CGFloat
        var width: CGFloat
        var background: CGColor?
        var line: CTLine?
        var foreground: CGColor
        var underline: TerminalUnderline
        var strikethrough: Bool
    }

    private func prepare(_ row: TerminalRowContent) -> [PreparedRun] {
        row.runs.map { run in
            let style = run.style
            let color = style.faint ? fadedColor(style.foreground) : cgColor(style.foreground)
            var line: CTLine?
            if !style.invisible, run.text.contains(where: { !$0.isWhitespace }) {
                let attributes: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): metrics.font(bold: style.bold, italic: style.italic),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                ]
                line = CTLineCreateWithAttributedString(NSAttributedString(string: run.text, attributes: attributes))
            }
            return PreparedRun(
                x: padding.left + CGFloat(run.column) * metrics.cell.width,
                width: CGFloat(run.width) * metrics.cell.width,
                background: style.background.map(cgColor),
                line: line, foreground: color,
                underline: style.underline, strikethrough: style.strikethrough
            )
        }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), !rows.isEmpty else { return }
        let cell = metrics.cell
        let first = max(0, Int(((rect.minY - padding.top) / cell.height).rounded(.down)))
        let last = min(rows.count - 1, Int(((rect.maxY - padding.top) / cell.height).rounded(.up)))
        guard first <= last else { return }
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for index in first...last {
            let top = padding.top + CGFloat(index) * cell.height
            let runs = prepared[index]
            for run in runs {
                guard let fill = run.background else { continue }
                context.setFillColor(fill)
                context.fill(CGRect(x: run.x, y: top, width: run.width, height: cell.height))
            }
            if let selection = rows[index].selection {
                context.setFillColor(selectionColor)
                context.fill(CGRect(x: padding.left + CGFloat(selection.lowerBound) * cell.width, y: top,
                                    width: CGFloat(selection.count) * cell.width, height: cell.height))
            }
            for run in runs {
                if let line = run.line {
                    context.textPosition = CGPoint(x: run.x, y: top + metrics.baseline)
                    CTLineDraw(line, context)
                }
                drawDecorations(run, top: top, in: context)
            }
            if let cursor, cursor.visible, cursor.row == index {
                drawCursor(cursor, top: top, in: context)
            }
        }
    }

    private func drawDecorations(_ run: PreparedRun, top: CGFloat, in context: CGContext) {
        guard run.underline != .none || run.strikethrough else { return }
        let thickness = metrics.lineWidth
        context.setFillColor(run.foreground)
        if run.underline != .none {
            let y = top + metrics.underlineOffset
            context.fill(CGRect(x: run.x, y: y, width: run.width, height: thickness))
            if run.underline == .double {
                context.fill(CGRect(x: run.x, y: y + thickness * 2, width: run.width, height: thickness))
            }
        }
        if run.strikethrough {
            context.fill(CGRect(x: run.x, y: top + metrics.cell.height / 2, width: run.width, height: thickness))
        }
    }

    private func drawCursor(_ cursor: TerminalCursor, top: CGFloat, in context: CGContext) {
        let cell = metrics.cell
        let width = cell.width * (cursor.wide ? 2 : 1)
        let x = padding.left + CGFloat(cursor.column) * cell.width
        let box = CGRect(x: x, y: top, width: width, height: cell.height)
        let color = cgColor(cursorColor)
        let thickness = max(metrics.lineWidth * 2, 2 / metrics.scale)
        // Without focus the cursor is an outline, as in desktop terminals.
        let shape: TerminalCursorShape = isFirstResponder ? cursor.shape : .hollowBlock
        switch shape {
        case .block:
            context.setFillColor(color)
            context.fill(box)
            if let glyph = character(atColumn: cursor.column, row: cursor.row) {
                let attributes: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): metrics.font(bold: glyph.style.bold, italic: glyph.style.italic),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): cgColor(background),
                ]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: glyph.text, attributes: attributes))
                context.textPosition = CGPoint(x: x, y: top + metrics.baseline)
                CTLineDraw(line, context)
            }
        case .bar:
            context.setFillColor(color)
            context.fill(CGRect(x: x, y: top, width: thickness, height: cell.height))
        case .underline:
            context.setFillColor(color)
            context.fill(CGRect(x: x, y: top + cell.height - thickness, width: width, height: thickness))
        case .hollowBlock:
            context.setStrokeColor(color)
            context.setLineWidth(thickness / 2)
            context.stroke(box.insetBy(dx: thickness / 4, dy: thickness / 4))
        }
    }

    private func character(atColumn column: Int, row: Int) -> (text: String, style: TerminalTextStyle)? {
        guard row < rows.count else { return nil }
        for run in rows[row].runs where column >= run.column && column < run.column + run.width {
            // Grouped runs are ASCII, one character per cell; others are one grapheme.
            let characters = Array(run.text)
            if characters.count == run.width { return (String(characters[column - run.column]), run.style) }
            return (run.text, run.style)
        }
        return nil
    }

    private func cgColor(_ color: TerminalRGB) -> CGColor {
        if let cached = colorCache[color] { return cached }
        let made = uiColor(color).cgColor
        if colorCache.count > 512 { colorCache.removeAll() }
        colorCache[color] = made
        return made
    }

    private func fadedColor(_ color: TerminalRGB) -> CGColor {
        if let cached = fadedColorCache[color] { return cached }
        let made = uiColor(color).withAlphaComponent(0.55).cgColor
        if fadedColorCache.count > 256 { fadedColorCache.removeAll() }
        fadedColorCache[color] = made
        return made
    }

    private func uiColor(_ color: TerminalRGB) -> UIColor {
        UIColor(red: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255, blue: CGFloat(color.blue) / 255, alpha: 1)
    }

    // MARK: Focus

    override var canBecomeFirstResponder: Bool { true }

    override var inputAccessoryView: UIView? { accessoryView }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { focusChanged() }
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged() }
        return resigned
    }

    private func focusChanged() {
        if let cursor, cursor.row < rows.count { setNeedsDisplay(rect(forRow: cursor.row)) }
        delegate?.terminalViewFocusChanged(self)
    }

    // MARK: UIKeyInput and traits

    var hasText: Bool { true }

    func insertText(_ text: String) {
        delegate?.terminalView(self, insert: text)
    }

    func deleteBackward() {
        delegate?.terminalViewDeleteBackward(self)
    }

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default
    var enablesReturnKeyAutomatically = false

    // MARK: Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if #available(iOS 13.4, *) {
            var unhandled: Set<UIPress> = []
            for press in presses {
                if let key = press.key, let mapped = TerminalHardwareKey.map(key) {
                    delegate?.terminalView(self, press: mapped.key, modifiers: mapped.modifiers)
                } else {
                    unhandled.insert(press)
                }
            }
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
            return
        }
        super.pressesBegan(presses, with: event)
    }

    override var keyCommands: [UIKeyCommand]? {
        if #available(iOS 13.4, *) { return nil }
        return [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow, UIKeyCommand.inputLeftArrow,
                UIKeyCommand.inputRightArrow, UIKeyCommand.inputEscape].map {
            UIKeyCommand(input: $0, modifierFlags: [], action: #selector(legacyKeyCommand(_:)))
        }
    }

    @objc private func legacyKeyCommand(_ command: UIKeyCommand) {
        let key: TerminalKey? = switch command.input {
        case UIKeyCommand.inputUpArrow: .up
        case UIKeyCommand.inputDownArrow: .down
        case UIKeyCommand.inputLeftArrow: .left
        case UIKeyCommand.inputRightArrow: .right
        case UIKeyCommand.inputEscape: .escape
        default: nil
        }
        if let key { delegate?.terminalView(self, press: key, modifiers: []) }
    }

    // MARK: Edit actions

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): delegate?.terminalViewHasSelection(self) ?? false
        case #selector(paste(_:)): UIPasteboard.general.hasStrings
        default: false
        }
    }

    override func copy(_ sender: Any?) {
        delegate?.terminalViewCopy(self)
    }

    override func paste(_ sender: Any?) {
        delegate?.terminalViewPaste(self)
    }
}

/// Hardware keys the terminal handles itself. Plain typing and Return go
/// through `insertText`; Command shortcuts stay with the system.
@available(iOS 13.4, *)
@MainActor
enum TerminalHardwareKey {
    static func map(_ key: UIKey) -> (key: TerminalKey, modifiers: TerminalModifiers)? {
        let flags = key.modifierFlags
        if flags.contains(.command) { return nil }
        var modifiers: TerminalModifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.alternate) { modifiers.insert(.alt) }

        let special: TerminalKey? = switch key.keyCode {
        case .keyboardUpArrow: .up
        case .keyboardDownArrow: .down
        case .keyboardLeftArrow: .left
        case .keyboardRightArrow: .right
        case .keyboardHome: .home
        case .keyboardEnd: .end
        case .keyboardPageUp: .pageUp
        case .keyboardPageDown: .pageDown
        case .keyboardEscape: .escape
        case .keyboardDeleteForward: .delete
        case .keyboardTab: .tab
        case .keyboardF1: .function(1)
        case .keyboardF2: .function(2)
        case .keyboardF3: .function(3)
        case .keyboardF4: .function(4)
        case .keyboardF5: .function(5)
        case .keyboardF6: .function(6)
        case .keyboardF7: .function(7)
        case .keyboardF8: .function(8)
        case .keyboardF9: .function(9)
        case .keyboardF10: .function(10)
        case .keyboardF11: .function(11)
        case .keyboardF12: .function(12)
        default: nil
        }
        if let special {
            // Plain Tab types itself through insertText.
            if special == .tab, modifiers.isEmpty { return nil }
            return (special, modifiers)
        }
        // Control with a character key. Option alone keeps typing its
        // character (many layouts need it for | @ { }); the key bar's Alt
        // latch is the Meta key.
        guard modifiers.contains(.control) else { return nil }
        if key.keyCode == .keyboardDeleteOrBackspace { return (.backspace, modifiers.subtracting(.shift)) }
        if key.keyCode == .keyboardReturnOrEnter { return (.enter, modifiers.subtracting(.shift)) }
        let base = key.charactersIgnoringModifiers
        guard base.count == 1, let character = base.first else { return nil }
        return (.character(character), modifiers.subtracting(.shift))
    }
}
