import UIKit

/// Sheet displaying every field of one audit event: label, absolute time,
/// actor (kind, label, copyable ID), IP, HTTP request, and all detail
/// key/value pairs with wrapping and local-only expiring copy.
@MainActor
final class RelayAdminActivityDetailSheetController: UIViewController, RCSheetScrollable {
    let detailState: RelayAdminActivityDetailState
    private let isFilteredToActor: Bool
    private let onFilterActor: (@MainActor (String) -> Void)?

    private let scrollView = AdminScrollView()
    private let tile: RCIconTile
    private let titleLabel = RCLabel(style: .title2, lines: 0)
    private let subtitleLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 0)
    private let closeButton = RCIconButton(icon: .x, variant: .plain, diameter: 32, iconSize: 16, accessibilityLabel: "Close")
    private var filterActorButton: RCButton?
    private let eventSection = RCSection(title: "Event")
    private let actorSection = RCSection(title: "Actor")
    private let detailSection = RCSection(title: "Details")

    private static let horizontalPadding: CGFloat = RCSpace.xl
    private static let topPadding: CGFloat = RCSpace.xxxl

    init(
        state: RelayAdminActivityDetailState,
        isFilteredToActor: Bool = false,
        onFilterActor: (@MainActor (String) -> Void)? = nil
    ) {
        detailState = state
        self.isFilteredToActor = isFilteredToActor
        self.onFilterActor = onFilterActor
        tile = RCIconTile(
            glyph: state.glyph,
            tone: RelayAdminActivityPresentation.tileTone(for: state.tone),
            side: 44
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var sheetScrollView: UIScrollView? { scrollView }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = RCColor.surface
        view.accessibilityIdentifier = "admin-activity-detail-sheet"
        scrollView.alwaysBounceVertical = false
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)

        titleLabel.text = detailState.title
        titleLabel.accessibilityTraits = .header
        subtitleLabel.text = detailState.subtitle
        closeButton.accessibilityIdentifier = "admin-activity-detail-close"
        closeButton.onTap = { [weak self] in
            guard let self else { return }
            RCSheet.dismiss(self)
        }

        [tile, titleLabel, subtitleLabel, closeButton].forEach(scrollView.addSubview)

        if let actorKey = detailState.filterableActorKey, let actorLabel = detailState.filterableActorLabel, let onFilterActor {
            let button = RCButton(
                title: isFilteredToActor ? "Filtered to \(actorLabel)" : "Filter by \(actorLabel)",
                icon: .user,
                variant: .secondary,
                size: .medium
            )
            button.accessibilityIdentifier = "admin-activity-detail-filter-actor"
            button.isEnabled = !isFilteredToActor
            button.onTap = { [weak self] in
                guard let self else { return }
                RCSheet.dismiss(self) {
                    onFilterActor(actorKey)
                }
            }
            filterActorButton = button
            scrollView.addSubview(button)
        }

        configureSection(eventSection, fields: detailState.eventFields)
        scrollView.addSubview(eventSection)

        if detailState.actorFields.isEmpty {
            actorSection.isHidden = true
        } else {
            configureSection(actorSection, fields: detailState.actorFields)
            scrollView.addSubview(actorSection)
        }

        if detailState.detailFields.isEmpty {
            detailSection.isHidden = true
        } else {
            configureSection(detailSection, fields: detailState.detailFields)
            scrollView.addSubview(detailSection)
        }
    }

    func prepareFittingSize(width: CGFloat) {
        loadViewIfNeeded()
        preferredContentSize = CGSize(width: width, height: layoutContent(width: width))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let height = layoutContent(width: view.bounds.width)
        scrollView.contentSize = CGSize(width: view.bounds.width, height: height + view.safeAreaInsets.bottom)
        let preferred = CGSize(width: view.bounds.width, height: height)
        if abs(preferredContentSize.height - preferred.height) > 0.5 {
            preferredContentSize = preferred
            RCSheet.contentSizeDidChange(for: self, animated: false)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            view.setNeedsLayout()
        }
    }

    private func configureSection(_ section: RCSection, fields: [RelayAdminActivityDetailState.Field]) {
        section.group.separatorInset = RCKeyValueRow.insets.left
        let items: [RCListGroupView.Item] = fields.map { field in
            if field.wrapsValue, let value = field.value, !value.isEmpty {
                let row = RelayAdminWrappingValueRow(content: .init(
                    label: field.label,
                    value: value,
                    valueIsMonospaced: field.isMonospaced,
                    isCopyable: field.isCopyable
                ))
                row.accessibilityIdentifier = "admin-activity-detail-\(field.id)"
                return RCListGroupView.Item(id: field.id, view: row)
            }
            let row = RCKeyValueRow(
                label: field.label,
                value: field.value,
                valueIsMonospaced: field.isMonospaced,
                isCopyable: field.isCopyable
            )
            row.accessibilityIdentifier = "admin-activity-detail-\(field.id)"
            return RCListGroupView.Item(id: field.id, view: row)
        }
        section.setItems(items, animated: false)
    }

    @discardableResult
    private func layoutContent(width: CGFloat) -> CGFloat {
        let safe = view.safeAreaInsets
        let left = Self.horizontalPadding + safe.left
        let right = Self.horizontalPadding + safe.right
        let column = max(0, width - left - right)
        let fit = CGSize(width: column, height: .greatestFiniteMagnitude)
        var y = Self.topPadding

        let closeSide: CGFloat = 32
        closeButton.frame = CGRect(x: width - right - closeSide + 4, y: y - 4, width: closeSide, height: closeSide)
        tile.frame = CGRect(x: left, y: y, width: tile.side, height: tile.side)
        let textX = left + tile.side + RCSpace.md
        let textWidth = max(0, closeButton.frame.minX - RCSpace.sm - textX)
        let textFit = CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        let titleHeight = ceil(titleLabel.sizeThatFits(textFit).height)
        titleLabel.frame = CGRect(x: textX, y: y, width: textWidth, height: titleHeight)
        let subtitleHeight = ceil(subtitleLabel.sizeThatFits(textFit).height)
        subtitleLabel.frame = CGRect(x: textX, y: titleLabel.frame.maxY + RCSpace.xxs, width: textWidth, height: subtitleHeight)
        y = max(tile.frame.maxY, subtitleLabel.frame.maxY) + RCSpace.xl

        if let filterActorButton {
            let buttonHeight = max(RCButton.Size.medium.height, ceil(filterActorButton.sizeThatFits(fit).height))
            filterActorButton.frame = CGRect(x: left, y: y, width: column, height: buttonHeight)
            y = filterActorButton.frame.maxY + RCSpace.xl
        }

        for section in [eventSection, actorSection, detailSection] where !section.isHidden {
            let height = ceil(section.sizeThatFits(fit).height)
            section.frame = CGRect(x: left, y: y, width: column, height: height)
            section.layoutIfNeeded()
            y = section.frame.maxY + RCSpace.xl
        }

        return ceil(y + RCSpace.sm)
    }
}
