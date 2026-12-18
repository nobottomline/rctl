import UIKit

/// Section wrapper: `RCSectionHeader` + `RCListGroupView` + optional footnote.
///
/// Provides a pure `layout(width:)` / `sizeThatFits(_:)` geometry pass and
/// propagates height changes from the inner `RCListGroupView`, header updates,
/// footnote changes, and Dynamic Type changes through `onHeightChange`.
@MainActor
final class RCSection: RCView {
    struct Layout: Equatable {
        var size: CGSize
        var headerFrame: CGRect
        var groupFrame: CGRect
        var footnoteFrame: CGRect
    }

    let header: RCSectionHeader
    let group = RCListGroupView()
    let footnoteLabel = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)

    /// Called whenever the section's fitted height changes. When triggered by an
    /// animated `RCListGroupView` change, this runs inside the group's spring
    /// animation so hosts can re-lay out in lockstep.
    var onHeightChange: ((CGFloat) -> Void)?

    var title: String {
        get { header.title }
        set {
            guard header.title != newValue else { return }
            header.title = newValue
            reportHeightChangeIfNeeded()
        }
    }

    var subtitle: String? {
        get { header.subtitle }
        set {
            guard header.subtitle != newValue else { return }
            header.subtitle = newValue
            reportHeightChangeIfNeeded()
        }
    }

    var accessoryView: UIView? {
        get { header.accessoryView }
        set {
            guard header.accessoryView !== newValue else { return }
            header.accessoryView = newValue
            reportHeightChangeIfNeeded()
        }
    }

    var footnote: String? {
        get { storedFootnote }
        set { setFootnote(newValue, animated: false) }
    }

    private(set) var showsFootnote = false

    static let headerGap: CGFloat = RCSpace.sm
    static let footnoteGap: CGFloat = RCSpace.sm + 2
    static let footnoteHorizontalInset: CGFloat = 4

    private var storedFootnote: String?

    init(
        title: String,
        subtitle: String? = nil,
        accessoryView: UIView? = nil,
        footnote: String? = nil
    ) {
        header = RCSectionHeader(title: title, subtitle: subtitle)
        super.init(frame: .zero)
        header.accessoryView = accessoryView
        addSubview(header)
        addSubview(group)
        addSubview(footnoteLabel)
        footnoteLabel.alpha = 0
        footnoteLabel.isHidden = true
        footnoteLabel.isAccessibilityElement = false
        footnoteLabel.accessibilityElementsHidden = true
        group.onHeightChange = { [weak self] _ in
            self?.handleGroupHeightChange()
        }
        if let footnote {
            setFootnote(footnote, animated: false)
        }
        updateAccessibilityElements()
    }

    // MARK: Rows & footnote

    func setItems(_ items: [RCListGroupView.Item], animated: Bool) {
        group.setItems(items, animated: animated)
    }

    func setItems(_ items: [RCListGroupView.Item], transition: RCListGroupView.Transition) {
        group.setItems(items, transition: transition)
    }

    func showPlaceholder(rows: Int, animated: Bool) {
        group.showPlaceholder(rows: rows, animated: animated)
    }

    func showPlaceholder(rows: Int, transition: RCListGroupView.Transition) {
        group.showPlaceholder(rows: rows, transition: transition)
    }

    func setFootnote(_ text: String?, animated: Bool) {
        let normalized = text?.isEmpty == false ? text : nil
        guard normalized != storedFootnote || (normalized != nil) != showsFootnote else { return }
        storedFootnote = normalized
        let visible = normalized != nil
        if let normalized {
            footnoteLabel.text = normalized
        }
        let visibilityChanged = visible != showsFootnote
        showsFootnote = visible
        footnoteLabel.isAccessibilityElement = visible
        footnoteLabel.accessibilityElementsHidden = !visible
        updateAccessibilityElements()

        let animate = animated && window != nil && bounds.width > 0
        if visible {
            footnoteLabel.isHidden = false
            if animate, visibilityChanged {
                footnoteLabel.alpha = 0
                RCMotion.animate(duration: RCMotion.quickDuration) {
                    self.footnoteLabel.alpha = 1
                }
            } else {
                footnoteLabel.alpha = 1
            }
        } else if animate, visibilityChanged {
            RCMotion.animate(duration: RCMotion.quickDuration, animations: {
                self.footnoteLabel.alpha = 0
            }, completion: { [weak self] _ in
                guard let self, !self.showsFootnote else { return }
                self.footnoteLabel.isHidden = true
            })
        } else {
            footnoteLabel.alpha = 0
            footnoteLabel.isHidden = true
        }
        reportHeightChangeIfNeeded()
    }

    private func handleGroupHeightChange() {
        setNeedsLayout()
        invalidateIntrinsicContentSize()
        guard bounds.width > 0 else { return }
        let newHeight = layout(width: bounds.width).size.height
        if abs(newHeight - bounds.height) > 0.5 {
            onHeightChange?(newHeight)
        }
    }

    private func reportHeightChangeIfNeeded() {
        setNeedsLayout()
        invalidateIntrinsicContentSize()
        guard bounds.width > 0 else { return }
        let newHeight = layout(width: bounds.width).size.height
        if abs(newHeight - bounds.height) > 0.5 {
            onHeightChange?(newHeight)
        }
    }

    private func updateAccessibilityElements() {
        isAccessibilityElement = false
        accessibilityElements = showsFootnote ? [header, group, footnoteLabel] : [header, group]
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.reportHeightChangeIfNeeded()
            }
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // The header extends beyond y = 0 so small accessory buttons retain 44 pt hit targets.
        super.point(inside: point, with: event) || header.frame.contains(point)
    }

    // MARK: Layout

    /// Pure geometry calculation for `width`.
    func layout(width: CGFloat) -> Layout {
        let width = max(0, width)
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let headerHeight = header.sizeThatFits(fit).height
        let headerOutset = max(0, (RCLayout.minimumHitTarget - headerHeight) / 2)
        let headerFrame = CGRect(x: 0, y: -headerOutset, width: width, height: headerHeight + headerOutset * 2)

        let groupHeight = group.sizeThatFits(fit).height
        let groupFrame = CGRect(x: 0, y: headerHeight + Self.headerGap, width: width, height: groupHeight)

        let footnoteFrame: CGRect
        let totalHeight: CGFloat
        if showsFootnote {
            let footnoteWidth = max(0, width - Self.footnoteHorizontalInset * 2)
            let footnoteHeight = ceil(footnoteLabel.sizeThatFits(CGSize(width: footnoteWidth, height: .greatestFiniteMagnitude)).height)
            footnoteFrame = CGRect(
                x: Self.footnoteHorizontalInset,
                y: groupFrame.maxY + Self.footnoteGap,
                width: footnoteWidth,
                height: footnoteHeight
            )
            totalHeight = ceil(footnoteFrame.maxY)
        } else {
            footnoteFrame = .zero
            totalHeight = ceil(groupFrame.maxY)
        }

        return Layout(
            size: CGSize(width: width, height: totalHeight),
            headerFrame: headerFrame,
            groupFrame: groupFrame,
            footnoteFrame: footnoteFrame
        )
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: bounds.width > 0 ? layout(width: bounds.width).size.height : 0)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        layout(width: size.width).size
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let resolved = layout(width: bounds.width)
        header.frame = resolved.headerFrame
        group.frame = resolved.groupFrame
        if showsFootnote {
            footnoteLabel.frame = resolved.footnoteFrame
        }
        // Header subtitle changes should not re-truncate mid-spring.
        UIView.performWithoutAnimation { header.layoutIfNeeded() }
        group.layoutIfNeeded()
    }
}
