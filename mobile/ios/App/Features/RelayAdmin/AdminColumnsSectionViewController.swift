import UIKit

/// Base for item detail screens that split into two columns on wide windows
/// (device detail and diagnostics, controller detail, session detail).
///
/// Sections are listed once, in their single-column reading order, each with
/// the column it takes when two fit. On a wide regular-width window the base
/// raises `maximumContentWidth`, so the title, stale notice, placeholders and
/// top bar share the wide column with the content; otherwise the screen keeps
/// the 620 pt reading column and stacks the same sections.
@MainActor
class AdminColumnsSectionViewController: AdminSectionViewController {
    enum Column: Equatable {
        case leading, trailing
        /// The shorter column at layout time (masonry).
        case balanced
        /// Across both columns; the sections after it start below it.
        case full
    }

    struct ColumnItem {
        var view: UIView
        var column: Column
        /// Gap above the section when another section sits above it in its column.
        var spacing: CGFloat = RCSpace.xxl
    }

    static let sectionGap: CGFloat = RCSpace.xxl

    // MARK: Hooks

    /// Visible sections in single-column reading order, with their column on
    /// wide layouts. Leave hidden sections out.
    func columnItems() -> [ColumnItem] { [] }

    /// Narrowest width (inside gutters and safe areas) that gets two columns.
    var twoColumnMinimumWidth: CGFloat { 760 }

    /// Share of the wide width given to the leading column.
    var leadingFraction: CGFloat { 0.5 }

    var columnGap: CGFloat { RCSpace.xxl }

    /// Whether this screen wants two columns at all right now (for example
    /// only when its trailing column has something to show).
    var prefersTwoColumns: Bool { true }

    // MARK: Columns

    /// Two columns fit and are wanted. Phones in portrait never qualify:
    /// they are compact width.
    final var isShowingTwoColumns: Bool {
        isViewLoaded && prefersTwoColumns && traitCollection.horizontalSizeClass == .regular
            && availableContentWidth >= twoColumnMinimumWidth
    }

    override var maximumContentWidth: CGFloat {
        isShowingTwoColumns ? Self.maximumWideContentWidth : RCLayout.maxContentWidth
    }

    private struct Placement {
        var frames: [CGRect]
        var height: CGFloat
    }

    private func placement(_ items: [ColumnItem], width: CGFloat, twoColumns: Bool) -> Placement {
        func height(_ view: UIView, _ width: CGFloat) -> CGFloat {
            ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        guard twoColumns else {
            var y: CGFloat = 0
            var frames: [CGRect] = []
            for (index, item) in items.enumerated() {
                if index > 0 { y += item.spacing }
                let h = height(item.view, width)
                frames.append(CGRect(x: 0, y: y, width: width, height: h))
                y += h
            }
            return Placement(frames: frames, height: y)
        }
        let leadingWidth = ((width - columnGap) * leadingFraction).rounded()
        let trailingWidth = width - columnGap - leadingWidth
        // The bottom of each column, and whether anything sits there yet.
        var leading: (y: CGFloat, used: Bool) = (0, false)
        var trailing: (y: CGFloat, used: Bool) = (0, false)
        var frames: [CGRect] = []
        for item in items {
            switch item.column {
            case .full:
                let top = max(leading.y, trailing.y) + (leading.used || trailing.used ? item.spacing : 0)
                let h = height(item.view, width)
                frames.append(CGRect(x: 0, y: top, width: width, height: h))
                leading = (top + h, true)
                trailing = (top + h, true)
            case .leading, .trailing, .balanced:
                let isLeading = switch item.column {
                case .leading: true
                case .trailing: false
                default: leading.y <= trailing.y
                }
                var column = isLeading ? leading : trailing
                let x = isLeading ? 0 : leadingWidth + columnGap
                let columnWidth = isLeading ? leadingWidth : trailingWidth
                let top = column.y + (column.used ? item.spacing : 0)
                let h = height(item.view, columnWidth)
                frames.append(CGRect(x: x, y: top, width: columnWidth, height: h))
                column = (top + h, true)
                if isLeading { leading = column } else { trailing = column }
            }
        }
        return Placement(frames: frames, height: max(leading.y, trailing.y))
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        placement(columnItems(), width: width, twoColumns: isShowingTwoColumns).height
    }

    override func layoutContent(width: CGFloat) {
        let items = columnItems()
        let layout = placement(items, width: width, twoColumns: isShowingTwoColumns)
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        for (item, frame) in zip(items, layout.frames) {
            item.view.frame = rtl ? CGRect(x: width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height) : frame
            item.view.layoutIfNeeded()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.horizontalSizeClass != previousTraitCollection?.horizontalSizeClass {
            view.setNeedsLayout()
        }
    }
}
