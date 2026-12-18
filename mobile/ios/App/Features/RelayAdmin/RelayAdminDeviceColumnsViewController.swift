import UIKit

/// Base for the per-device screens (detail, diagnostics): sections stack in
/// the readable column, and on wide regular-width windows they split into
/// two columns (facts beside actions, or diagnostics groups side by side).
///
/// `AdminSectionViewController` keeps every screen in the 620 pt column and
/// has no hook for a wider one, so this widens the content column itself
/// and aligns the title, stale notice and placeholders to its leading edge.
@MainActor
class RelayAdminDeviceColumnsViewController: AdminSectionViewController {
    enum Column: Equatable {
        case leading, trailing
        /// The shorter column at layout time (masonry).
        case balanced
    }

    /// Below this width (inside gutters and safe areas) one column reads better.
    static let twoColumnMinimumWidth: CGFloat = 760
    static let maximumWideWidth: CGFloat = 960
    static let columnGap: CGFloat = RCSpace.xxl
    static let sectionGap: CGFloat = RCSpace.xxl

    /// Share of the wide width given to the leading column.
    var leadingFraction: CGFloat { 0.5 }

    /// Visible sections in single-column reading order, with their column
    /// on wide layouts. Subclasses hide sections by leaving them out.
    func columnSections() -> [(view: UIView, column: Column)] { [] }

    /// The content column when two columns fit, else nil.
    private func wideColumn() -> (x: CGFloat, width: CGFloat)? {
        guard isViewLoaded, traitCollection.horizontalSizeClass == .regular else { return nil }
        let safe = view.safeAreaInsets
        let available = view.bounds.width - safe.left - safe.right - 2 * RCLayout.gutter
        guard available >= Self.twoColumnMinimumWidth else { return nil }
        let width = min(available, Self.maximumWideWidth)
        return (safe.left + RCLayout.gutter + ((available - width) / 2).rounded(), width)
    }

    var isShowingTwoColumns: Bool { wideColumn() != nil }

    private struct Placement {
        var frames: [CGRect]
        var height: CGFloat
    }

    private func placement(width: CGFloat, twoColumns: Bool) -> Placement {
        let sections = columnSections()
        let fit = { (view: UIView, width: CGFloat) in ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) }
        guard twoColumns else {
            var y: CGFloat = 0
            var frames: [CGRect] = []
            for section in sections {
                let height = fit(section.view, width)
                frames.append(CGRect(x: 0, y: y, width: width, height: height))
                y += height + Self.sectionGap
            }
            return Placement(frames: frames, height: max(0, y - Self.sectionGap))
        }
        let leadingWidth = ((width - Self.columnGap) * leadingFraction).rounded()
        let trailingWidth = width - Self.columnGap - leadingWidth
        var leadingY: CGFloat = 0
        var trailingY: CGFloat = 0
        var frames: [CGRect] = []
        for section in sections {
            let leading: Bool = switch section.column {
            case .leading: true
            case .trailing: false
            case .balanced: leadingY <= trailingY
            }
            if leading {
                let height = fit(section.view, leadingWidth)
                frames.append(CGRect(x: 0, y: leadingY, width: leadingWidth, height: height))
                leadingY += height + Self.sectionGap
            } else {
                let height = fit(section.view, trailingWidth)
                frames.append(CGRect(x: leadingWidth + Self.columnGap, y: trailingY, width: trailingWidth, height: height))
                trailingY += height + Self.sectionGap
            }
        }
        return Placement(frames: frames, height: max(0, max(leadingY, trailingY) - Self.sectionGap))
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        if let wide = wideColumn() { return placement(width: wide.width, twoColumns: true).height }
        return placement(width: width, twoColumns: false).height
    }

    override func layoutContent(width: CGFloat) {
        let wide = wideColumn()
        let columnWidth = wide?.width ?? width
        if let wide {
            alignChrome(toX: wide.x)
            contentView.frame.origin.x = wide.x
            contentView.frame.size.width = wide.width
        }
        let columnSetting: CGFloat? = wide?.width ?? RCLayout.maxContentWidth
        if topBar.contentColumnWidth != columnSetting { topBar.contentColumnWidth = columnSetting }
        let layout = placement(width: columnWidth, twoColumns: wide != nil)
        for (section, frame) in zip(columnSections(), layout.frames) {
            section.view.frame = frame
            section.view.layoutIfNeeded()
        }
    }

    /// The base places its title, stale notice and placeholders at the
    /// readable column's leading edge; move them to the wide column's edge
    /// so the page keeps one left margin.
    private func alignChrome(toX x: CGFloat) {
        let baseX = RCLayout.columnInset(width: view.bounds.width, safeArea: view.safeAreaInsets).left
        guard abs(baseX - x) > 0.5 else { return }
        for subview in scrollView.subviews where subview !== contentView && abs(subview.frame.minX - baseX) < 0.5 {
            subview.frame.origin.x = x
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.horizontalSizeClass != previousTraitCollection?.horizontalSizeClass {
            view.setNeedsLayout()
        }
    }
}
