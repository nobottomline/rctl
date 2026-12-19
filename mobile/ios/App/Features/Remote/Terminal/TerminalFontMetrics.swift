import CoreText
import UIKit

/// Monospaced faces and the cell grid they produce at one point size. Cells
/// are pixel-aligned so rows and columns land on whole device pixels.
struct TerminalFontMetrics: Equatable {
    static let sizeRange: ClosedRange<CGFloat> = 9...24
    /// Line height as a multiple of the font's natural height, like the
    /// browser terminal's `lineHeight: 1.15`.
    static let lineSpacing: CGFloat = 1.15

    let pointSize: CGFloat
    let cell: CGSize
    /// Distance from a cell's top to the text baseline.
    let baseline: CGFloat
    let underlineOffset: CGFloat
    let lineWidth: CGFloat
    let scale: CGFloat
    private let faces: [CTFont]

    init(pointSize: CGFloat, scale: CGFloat) {
        let size = min(max(pointSize, Self.sizeRange.lowerBound), Self.sizeRange.upperBound)
        self.pointSize = size
        self.scale = max(scale, 1)
        let regular = UIFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont
        let bold = UIFont.monospacedSystemFont(ofSize: size, weight: .bold) as CTFont
        let italic = CTFontCreateCopyWithSymbolicTraits(regular, 0, nil, .traitItalic, .traitItalic) ?? regular
        let boldItalic = CTFontCreateCopyWithSymbolicTraits(bold, 0, nil, .traitItalic, .traitItalic) ?? bold
        faces = [regular, bold, italic, boldItalic]

        var glyph = CGGlyph(0)
        var character = UniChar(UInt8(ascii: "M"))
        CTFontGetGlyphsForCharacters(regular, &character, &glyph, 1)
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(regular, .horizontal, &glyph, &advance, 1)
        let ascent = CTFontGetAscent(regular)
        let descent = CTFontGetDescent(regular)
        let natural = ascent + descent + CTFontGetLeading(regular)
        let pixel = 1 / self.scale
        let width = max((advance.width * self.scale).rounded() / self.scale, pixel)
        let height = max((natural * Self.lineSpacing * self.scale).rounded(.up) / self.scale, pixel)
        cell = CGSize(width: width, height: height)
        baseline = (((height - ascent - descent) / 2 + ascent) * self.scale).rounded() / self.scale
        underlineOffset = min(baseline + max(descent * 0.45, pixel * 2), height - pixel)
        lineWidth = max((size / 14 * self.scale).rounded() / self.scale, pixel)
    }

    func font(bold: Bool, italic: Bool) -> CTFont {
        faces[(bold ? 1 : 0) + (italic ? 2 : 0)]
    }

    static func == (lhs: TerminalFontMetrics, rhs: TerminalFontMetrics) -> Bool {
        lhs.pointSize == rhs.pointSize && lhs.scale == rhs.scale
    }
}
