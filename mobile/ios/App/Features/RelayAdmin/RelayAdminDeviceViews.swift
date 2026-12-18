import UIKit

// Views used only by the device administration screens. They follow the
// design system's row metrics so they sit in `RCListGroupView` cards beside
// `RCKeyValueRow` and `RCListRow`.

extension RelayAdminDeviceTone {
    var badgeTone: RCStatusBadge.Tone {
        switch self {
        case .neutral: .neutral
        case .success: .success
        case .attention: .attention
        case .danger: .danger
        case .accent: .accent
        }
    }

    var calloutTone: RCCallout.Tone {
        switch self {
        case .neutral: .neutral
        case .success: .success
        case .attention, .accent: .accent
        case .danger: .danger
        }
    }

    var valueTone: RCKeyValueRow.Tone {
        switch self {
        case .neutral: .secondary
        case .success: .success
        case .attention, .accent: .accent
        case .danger: .danger
        }
    }
}

extension RelayAdminDeviceFact {
    var rowContent: RCKeyValueRow.Content {
        RCKeyValueRow.Content(label: label, value: value, valueIsMonospaced: isMonospaced,
                              tone: tone?.valueTone ?? .primary, isCopyable: isCopyable)
    }
}

// MARK: - Fact rows

/// Key/value rows of one section, keyed by label and reused across renders
/// so values change in place.
@MainActor
final class RelayAdminDeviceFactRows {
    let section: RCSection
    /// A value was copied (identifiers); the screen confirms with a toast.
    var onCopy: ((RelayAdminDeviceFact) -> Void)?
    private var rows: [String: RCKeyValueRow] = [:]
    private var skeletons: [String: RelayAdminDeviceSkeletonRow] = [:]
    private var facts: [String: RelayAdminDeviceFact] = [:]

    init(title: String, identifierPrefix: String) {
        section = RCSection(title: title)
        section.group.separatorInset = RCKeyValueRow.insets.left
        section.accessibilityIdentifier = identifierPrefix
        self.identifierPrefix = identifierPrefix
    }

    private let identifierPrefix: String

    /// Rows for `facts`, plus `extra` views (already configured) after them.
    func apply(_ facts: [RelayAdminDeviceFact], extra: [RCListGroupView.Item] = [], animated: Bool) {
        let items = facts.map { fact -> RCListGroupView.Item in
            let row = rows[fact.label] ?? makeRow(label: fact.label)
            self.facts[fact.label] = fact
            row.configure(fact.rowContent, animated: animated)
            return RCListGroupView.Item(id: "fact-\(fact.label)", view: row)
        }
        section.setItems(items + extra, animated: animated)
    }

    /// Placeholder rows with the real labels, the same height as loaded rows.
    func applySkeleton(labels: [String], animated: Bool) {
        let items = labels.map { label -> RCListGroupView.Item in
            let row = skeletons[label] ?? RelayAdminDeviceSkeletonRow(label: label)
            skeletons[label] = row
            return RCListGroupView.Item(id: "skeleton-\(label)", view: row)
        }
        section.setItems(items, animated: animated)
    }

    /// One message in place of the rows.
    func applyNotice(_ notice: RelayAdminDeviceNoticeRow, animated: Bool) {
        section.setItems([RCListGroupView.Item(id: "notice", view: notice)], animated: animated)
    }

    private func makeRow(label: String) -> RCKeyValueRow {
        let row = RCKeyValueRow(label: label)
        row.accessibilityIdentifier = "\(identifierPrefix)-\(label.lowercased().replacingOccurrences(of: " ", with: "-"))"
        row.onCopy = { [weak self] _ in
            guard let self, let fact = self.facts[label] else { return }
            self.onCopy?(fact)
        }
        rows[label] = row
        return row
    }
}

// MARK: - Skeleton row

/// A key/value row whose value is still loading: the label is real, the
/// value is a shimmer bar, and the height matches the loaded row exactly.
@MainActor
final class RelayAdminDeviceSkeletonRow: RCView, RCListGroupRow {
    private let labelView = RCLabel(style: .subheadline, color: RCColor.textSecondary)
    private let bar = RCSkeletonView()
    private let label: String
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    init(label: String) {
        self.label = label
        super.init(frame: .zero)
        labelView.text = label
    }

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        bar.cornerRadius = RCRadius.xs
        addSubview(labelView)
        addSubview(bar)
    }

    override var accessibilityLabel: String? {
        get { label }
        set {}
    }

    override var accessibilityValue: String? {
        get { "Loading" }
        set {}
    }

    private var sample: RCKeyValueRow.Content { RCKeyValueRow.Content(label: label, value: "Loading value") }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: RCKeyValueRow.layout(for: sample, width: size.width, traits: traitCollection).size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = RCKeyValueRow.layout(for: sample, width: bounds.width, traits: traitCollection)
        labelView.numberOfLines = layout.isStacked ? 0 : 1
        labelView.frame = layout.labelFrame
        let barHeight = (layout.valueFrame.height * 0.55).rounded()
        let barWidth = min(layout.valueFrame.width, layout.isStacked ? layout.valueFrame.width * 0.5 : 96)
        let x = layout.isStacked || effectiveUserInterfaceLayoutDirection == .rightToLeft ? layout.valueFrame.minX : layout.valueFrame.maxX - barWidth
        bar.frame = CGRect(x: x, y: layout.valueFrame.midY - barHeight / 2, width: barWidth, height: barHeight)
    }
}

// MARK: - Notice row

/// One sentence in a card where rows would be: why live info is missing,
/// or that a read failed.
@MainActor
final class RelayAdminDeviceNoticeRow: RCView, RCListGroupRow {
    private let label = RCLabel(style: .subheadline, color: RCColor.textSecondary, lines: 0)
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    private static let insets = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        addSubview(label)
    }

    func configure(text: String, tone: RelayAdminDeviceTone = .neutral, hint: String? = nil) {
        let color = tone == .danger ? RCColor.dangerText : RCColor.textSecondary
        let changed = label.text != text
        label.text = text
        label.color = color
        accessibilityLabel = text
        accessibilityHint = hint
        guard changed, bounds.width > 0 else { return }
        if let groupSizeHandler {
            groupSizeHandler(self, window != nil)
        } else {
            superview?.setNeedsLayout()
        }
    }

    var text: String? { label.text }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let width = max(0, size.width - Self.insets.left - Self.insets.right)
        let height = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: size.width, height: max(RCLayout.minimumHitTarget, ceil(height + Self.insets.top + Self.insets.bottom)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: Self.insets)
    }
}

// MARK: - Header badges

/// The device's status badges under its name ("Approved", "Online",
/// "Update available"). Wraps onto more lines when they do not fit; read by
/// VoiceOver as one sentence.
@MainActor
final class RelayAdminDeviceBadgesView: RCView {
    private var badges: [RCStatusBadge] = []
    private var values: [RelayAdminDeviceBadge] = []

    private static let spacing: CGFloat = RCSpace.sm

    override func setUp() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityIdentifier = "admin-device-badges"
    }

    func configure(_ next: [RelayAdminDeviceBadge], animated: Bool) {
        guard next != values else { return }
        values = next
        while badges.count < next.count {
            let badge = RCStatusBadge()
            badge.isAccessibilityElement = false
            badges.append(badge)
            addSubview(badge)
        }
        for (index, badge) in badges.enumerated() {
            if index < next.count {
                badge.isHidden = false
                badge.configure(text: next[index].text, tone: next[index].tone.badgeTone, animated: animated && window != nil)
            } else {
                badge.isHidden = true
            }
        }
        accessibilityLabel = next.map(\.text).joined(separator: ", ")
        setNeedsLayout()
    }

    private func frames(width: CGFloat) -> (frames: [CGRect], height: CGFloat) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var frames: [CGRect] = []
        for badge in badges where !badge.isHidden {
            var size = badge.sizeThatFits(.zero)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + Self.spacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + Self.spacing
            lineHeight = max(lineHeight, size.height)
        }
        return (frames, frames.isEmpty ? 0 : y + lineHeight)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: frames(width: size.width).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let resolved = frames(width: bounds.width).frames
        for (badge, frame) in zip(badges.filter { !$0.isHidden }, resolved) {
            badge.frame = frame
            if effectiveUserInterfaceLayoutDirection == .rightToLeft {
                badge.frame.origin.x = bounds.width - frame.maxX
            }
        }
    }
}

// MARK: - Option card

/// One choice of a single-choice set, as a card: title, detail, and a radio
/// mark. Selection shows by the mark and the accent border, and VoiceOver
/// reads it as selected.
@MainActor
final class RelayAdminDeviceOptionCard: RCControl {
    var onSelect: (() -> Void)?
    var isChosen = false {
        didSet {
            guard isChosen != oldValue else { return }
            updateAppearance()
            updateAccessibility()
        }
    }

    private let surface = RCSurfaceView(style: .inset, cornerRadius: RCRadius.lg)
    private let titleLabel = RCLabel(style: .bodyStrong, lines: 0)
    private let detailLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 0)
    private let ring = CAShapeLayer()
    private let dot = CAShapeLayer()
    private let border = CAShapeLayer()

    private static let insets = UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
    private static let markSide: CGFloat = 22

    init(title: String, detail: String) {
        super.init(frame: .zero)
        titleLabel.text = title
        detailLabel.text = detail
        updateAccessibility()
    }

    override func setUp() {
        isAccessibilityElement = true
        surface.isUserInteractionEnabled = false
        addSubview(surface)
        for label in [titleLabel, detailLabel] {
            label.isUserInteractionEnabled = false
            addSubview(label)
        }
        border.fillColor = nil
        border.lineWidth = 2
        ring.fillColor = nil
        ring.lineWidth = 1.5
        [border, ring, dot].forEach { layer.addSublayer($0) }
        addTapAction { [weak self] in
            guard let self, self.isEnabled else { return }
            RCHaptics.play(.selection)
            self.onSelect?()
        }
    }

    override var isEnabled: Bool {
        didSet {
            updateAppearance()
            updateAccessibility()
        }
    }

    override var isHighlighted: Bool {
        didSet { surface.alpha = isHighlighted ? 0.7 : 1 }
    }

    override func updateAppearance() {
        withoutImplicitAnimations {
            border.strokeColor = (isChosen ? RCColor.accent : UIColor.clear).resolved(for: self).cgColor
            ring.strokeColor = (isChosen ? RCColor.accent : RCColor.lineStrong).resolved(for: self).cgColor
            dot.fillColor = RCColor.accent.resolved(for: self).cgColor
            dot.opacity = isChosen ? 1 : 0
        }
        titleLabel.color = isEnabled ? RCColor.text : RCColor.textSecondary
        alpha = isEnabled ? 1 : 0.6
    }

    private func updateAccessibility() {
        accessibilityLabel = titleLabel.text
        accessibilityValue = detailLabel.text
        var traits: UIAccessibilityTraits = .button
        if isChosen { traits.insert(.selected) }
        if !isEnabled { traits.insert(.notEnabled) }
        accessibilityTraits = traits
    }

    private func textWidth(for width: CGFloat) -> CGFloat {
        max(0, width - Self.insets.left - Self.insets.right - Self.markSide - RCSpace.md)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let fit = CGSize(width: textWidth(for: size.width), height: .greatestFiniteMagnitude)
        let text = ceil(titleLabel.sizeThatFits(fit).height) + 2 + ceil(detailLabel.sizeThatFits(fit).height)
        return CGSize(width: size.width, height: max(RCLayout.minimumHitTarget + 12, text + Self.insets.top + Self.insets.bottom))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface.frame = bounds
        let width = textWidth(for: bounds.width)
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let titleHeight = ceil(titleLabel.sizeThatFits(fit).height)
        let detailHeight = ceil(detailLabel.sizeThatFits(fit).height)
        let top = ((bounds.height - titleHeight - 2 - detailHeight) / 2).rounded()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let textX = rtl ? Self.insets.left + Self.markSide + RCSpace.md : Self.insets.left
        titleLabel.frame = CGRect(x: textX, y: top, width: width, height: titleHeight)
        detailLabel.frame = CGRect(x: textX, y: titleLabel.frame.maxY + 2, width: width, height: detailHeight)
        let markX = rtl ? Self.insets.left : bounds.width - Self.insets.right - Self.markSide
        let mark = CGRect(x: markX, y: ((bounds.height - Self.markSide) / 2).rounded(), width: Self.markSide, height: Self.markSide)
        withoutImplicitAnimations {
            border.frame = bounds
            border.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerRadius: RCRadius.lg - 1).cgPath
            ring.frame = mark
            ring.path = UIBezierPath(ovalIn: CGRect(origin: .zero, size: mark.size).insetBy(dx: 0.75, dy: 0.75)).cgPath
            dot.frame = mark
            dot.path = UIBezierPath(ovalIn: CGRect(origin: .zero, size: mark.size).insetBy(dx: 5.5, dy: 5.5)).cgPath
        }
    }
}
