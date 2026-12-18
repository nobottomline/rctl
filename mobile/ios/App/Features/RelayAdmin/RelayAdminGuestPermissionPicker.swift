import RctlProtocol
import UIKit

/// Chooses guest permissions for creating a link and for changing one.
///
/// Narrow layouts expand categories in place instead of pushing a page per
/// category. A push puts every return trip on the Back button in the top
/// corner, out of reach of the thumb, and hides the running count and the
/// commit button; expanding keeps the thumb in the list, leaves rows above a
/// tapped category where they were, and lets several categories stay open
/// while comparing. Wide layouts show the categories as a column with the
/// chosen category's permissions beside it.
///
/// The host owns the selection: it sets `selection` and receives edits
/// through `onChange`. Unsupported permissions follow the device: without
/// `guest.operations_v1` only the basic set is selectable and View screen is
/// required, so the relay never has to refuse the grant.
@MainActor
final class RelayAdminGuestPermissionPicker: RCView {
    var onChange: ((Set<String>) -> Void)?
    /// The content height changed; called inside the animation when animated.
    var onHeightChange: (() -> Void)?

    private(set) var selection: Set<String> = RelayAdminGuestPermissionRules.defaultSelection
    private(set) var operationsSupported = true
    private(set) var deviceName = ""
    /// Categories column beside the permissions (wide forms).
    private(set) var usesColumns = false
    var isEnabled = true {
        didSet { if isEnabled != oldValue { render(animated: false) } }
    }

    private var query = ""
    private var reviewing = false
    private var expanded: Set<String> = []
    private var focusedCategory = GuestPermissionCatalog.groups[0].id
    private var hasPlacedInitialPosition = false
    private(set) var state: RelayAdminGuestPickerState

    private let titleLabel = RCLabel("Permissions", style: .headline, lines: 0)
    private let summaryLabel = RCLabel(style: .footnote, color: RCColor.textSecondary, lines: 0)
    private let viewOnlyButton = RCButton(title: "View only", icon: .eye, variant: .secondary, size: .small)
    private let noteCallout = RCCallout(text: "", icon: .info, tone: .neutral)
    let searchField = RCSearchField(placeholder: "Find a permission…")
    private let listTitleLabel = RCLabel(style: .footnoteStrong, color: RCColor.textSecondary, lines: 0)
    private let toggleButton = RCButton(title: "Review selected", variant: .ghost, size: .small)
    /// Narrow: categories with their open permissions, or a flat result list.
    private let listCard = RCListGroupView()
    /// Wide: the categories column and the permissions column.
    private let categoryCard = RCListGroupView()
    private let permissionCard = RCListGroupView()
    private let emptyLabel = RCLabel(style: .callout, color: RCColor.textTertiary, lines: 0, alignment: .center)
    private var callouts: [String: RCCallout] = [:]
    private var calloutOrder: [String] = []

    private var listCategoryRows: [String: RelayAdminGuestCategoryRow] = [:]
    private var columnCategoryRows: [String: RelayAdminGuestCategoryRow] = [:]
    private var listCheckRows: [String: RCCheckRow] = [:]
    private var columnCheckRows: [String: RCCheckRow] = [:]

    static let columnsMinimumWidth: CGFloat = 500

    override init(frame: CGRect) {
        state = RelayAdminGuestPickerState(selection: RelayAdminGuestPermissionRules.defaultSelection, operationsSupported: true,
                                           device: "", mode: .browse, focusedCategory: nil)
        super.init(frame: frame)
        render(animated: false)
    }

    override func setUp() {
        titleLabel.accessibilityTraits = .header
        summaryLabel.usesMonospacedDigits = true
        viewOnlyButton.accessibilityIdentifier = "guest-view-only"
        viewOnlyButton.accessibilityHint = "Keeps only View screen."
        viewOnlyButton.onTap = { [weak self] in self?.commit(RelayAdminGuestPermissionRules.defaultSelection) }
        noteCallout.accessibilityIdentifier = "guest-basic-device-note"
        noteCallout.isHidden = true
        searchField.accessibilityLabel = "Search permissions"
        searchField.accessibilityIdentifier = "guest-permission-search"
        searchField.onChange = { [weak self] text in
            guard let self else { return }
            self.query = text
            if !text.trimmingCharacters(in: .whitespaces).isEmpty { self.reviewing = false }
            self.render(animated: true)
        }
        searchField.onSubmit = { [weak self] _ in _ = self?.searchField.resignFirstResponder() }
        listTitleLabel.accessibilityTraits = .header
        toggleButton.accessibilityIdentifier = "guest-review-toggle"
        toggleButton.onTap = { [weak self] in self?.toggleReview() }
        for card in [listCard, categoryCard, permissionCard] {
            card.separatorInset = RCCheckRow.textLeadingInset
            card.onHeightChange = { [weak self] _ in self?.onHeightChange?() }
        }
        categoryCard.separatorInset = RCListRow.insets.left + 4
        emptyLabel.isHidden = true
        [titleLabel, summaryLabel, viewOnlyButton, noteCallout, searchField, listTitleLabel, toggleButton,
         listCard, categoryCard, permissionCard, emptyLabel].forEach(addSubview)
    }

    // MARK: Input

    /// Applies the host's state. The first call opens the categories that
    /// already hold a selection (Screen when nothing is selected).
    func configure(selection: Set<String>, operationsSupported: Bool, deviceName: String, animated: Bool) {
        guard selection != self.selection || operationsSupported != self.operationsSupported || deviceName != self.deviceName
            || !hasPlacedInitialPosition else { return }
        self.selection = selection
        self.operationsSupported = operationsSupported
        self.deviceName = deviceName
        if !hasPlacedInitialPosition {
            hasPlacedInitialPosition = true
            placeAtSelection()
        }
        render(animated: animated)
    }

    /// Back to browsing with the selected categories open, e.g. after a reload.
    func resetPosition() {
        placeAtSelection()
        render(animated: false)
    }

    private func placeAtSelection() {
        query = ""
        searchField.text = ""
        reviewing = false
        let holding = GuestPermissionCatalog.groups.filter { group in group.permissions.contains { selection.contains($0.id) } }.map(\.id)
        expanded = Set(holding.isEmpty ? [GuestPermissionCatalog.groups[0].id] : holding)
        focusedCategory = holding.first ?? GuestPermissionCatalog.groups[0].id
    }

    func setUsesColumns(_ columns: Bool) {
        guard columns != usesColumns else { return }
        usesColumns = columns
        render(animated: false)
    }

    private var mode: RelayAdminGuestPickerState.Mode {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return .search(trimmed) }
        return reviewing ? .review : .browse
    }

    private func commit(_ next: Set<String>) {
        guard next != selection else { return }
        selection = next
        render(animated: true)
        onChange?(next)
    }

    private func toggle(_ id: String, checked: Bool) {
        var next = selection
        if checked { next.insert(id) } else { next.remove(id) }
        commit(next)
    }

    private func toggleReview() {
        if reviewing {
            reviewing = false
        } else {
            reviewing = true
            query = ""
            searchField.text = ""
            _ = searchField.resignFirstResponder()
        }
        render(animated: true)
    }

    private func tapCategory(_ id: String) {
        if usesColumns {
            focusedCategory = id
            query = ""
            searchField.text = ""
            reviewing = false
        } else if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
        }
        render(animated: true)
    }

    // MARK: Render

    private func render(animated: Bool) {
        let mode = mode
        let next = RelayAdminGuestPickerState(selection: selection, operationsSupported: operationsSupported, device: deviceName,
                                              mode: mode, focusedCategory: focusedCategory)
        state = next
        let animate = animated && window != nil && bounds.width > 0
        summaryLabel.text = next.summary
        summaryLabel.accessibilityLabel = next.summary
        viewOnlyButton.isEnabled = isEnabled && selection != RelayAdminGuestPermissionRules.defaultSelection
        searchField.isEnabled = isEnabled
        toggleButton.isEnabled = isEnabled
        toggleButton.title = next.toggleTitle
        noteCallout.text = next.note ?? ""
        noteCallout.isHidden = next.note == nil
        emptyLabel.text = next.emptyMessage
        emptyLabel.isHidden = next.emptyMessage == nil

        if usesColumns {
            listTitleLabel.text = next.listTitle
            apply(listCard, [], transition: .none)
            listCard.isHidden = true
            categoryCard.isHidden = false
            permissionCard.isHidden = next.emptyMessage != nil
            let browsing = mode == .browse
            apply(categoryCard, next.categories.map { category in
                let row = columnCategoryRows[category.id] ?? makeCategoryRow(category.id, column: true)
                row.configure(category, style: .selectable(selected: browsing && category.id == focusedCategory), animated: animate)
                row.isEnabled = isEnabled
                return RCListGroupView.Item(id: category.id, view: row)
            }, transition: .none)
            apply(permissionCard, next.permissions.map { item(for: $0, column: true, animated: animate) }, transition: animate ? .replace : .none)
        } else {
            apply(categoryCard, [], transition: .none)
            apply(permissionCard, [], transition: .none)
            categoryCard.isHidden = true
            permissionCard.isHidden = true
            listCard.isHidden = next.emptyMessage != nil
            var items: [RCListGroupView.Item] = []
            switch mode {
            case .browse:
                listTitleLabel.text = "Categories"
                for category in next.categories {
                    let row = listCategoryRows[category.id] ?? makeCategoryRow(category.id, column: false)
                    let open = expanded.contains(category.id)
                    row.configure(category, style: .disclosure(expanded: open), animated: animate)
                    row.isEnabled = isEnabled
                    items.append(RCListGroupView.Item(id: "category:\(category.id)", view: row))
                    guard open else { continue }
                    let rows = RelayAdminGuestPickerState.permissions(in: category.id, selection: selection, operationsSupported: operationsSupported)
                    items += rows.map { item(for: $0, column: false, animated: animate) }
                }
                apply(listCard, items, transition: animate ? .rows : .none)
            case .search, .review:
                listTitleLabel.text = next.listTitle
                items = next.permissions.map { item(for: $0, column: false, animated: animate) }
                apply(listCard, items, transition: animate ? .replace : .none)
            }
        }
        renderCallouts(next, animated: animate)
        setNeedsLayout()
        if animate {
            onHeightChange?()
        }
    }

    /// Changes a card's rows only when the set or order of rows changed;
    /// rows already shown update in place through their own `configure`.
    private func apply(_ card: RCListGroupView, _ items: [RCListGroupView.Item], transition: RCListGroupView.Transition) {
        guard card.isTargetPlaceholder || card.targetItemIDs != items.map(\.id) else { return }
        card.setItems(items, transition: transition)
    }

    private func makeCategoryRow(_ id: String, column: Bool) -> RelayAdminGuestCategoryRow {
        let row = RelayAdminGuestCategoryRow()
        row.accessibilityIdentifier = "guest-category-\(Self.slug(id))"
        row.onTap = { [weak self] in self?.tapCategory(id) }
        if column { columnCategoryRows[id] = row } else { listCategoryRows[id] = row }
        return row
    }

    private func item(for permission: RelayAdminGuestPickerState.Permission, column: Bool, animated: Bool) -> RCListGroupView.Item {
        let existing = column ? columnCheckRows[permission.id] : listCheckRows[permission.id]
        let row = existing ?? {
            let row = RCCheckRow(title: permission.title)
            row.accessibilityIdentifier = "guest-permission-\(permission.id)"
            let id = permission.id
            row.onToggle = { [weak self] checked in self?.toggle(id, checked: checked) }
            if column { columnCheckRows[permission.id] = row } else { listCheckRows[permission.id] = row }
            return row
        }()
        let availability: RCCheckRow.Availability = switch permission.availability {
        case .enabled: .enabled
        case .required: .disabled
        case .unsupported: permission.isChecked ? .disabledRemovable : .disabled
        }
        let hint: String? = switch permission.availability {
        case .required: "Required: this device serves guests only with View screen included."
        case .unsupported where permission.isChecked: "Double-tap to remove. This device needs an update before it can serve it."
        default: nil
        }
        row.configure(RCCheckRow.Content(title: permission.title, detail: permission.detail, trailingCaption: permission.caption,
                                         isChecked: permission.isChecked, availability: availability, disabledHint: hint),
                      animated: animated)
        row.isEnabled = isEnabled
        return RCListGroupView.Item(id: permission.id, view: row)
    }

    private func renderCallouts(_ state: RelayAdminGuestPickerState, animated: Bool) {
        var order: [String] = []
        func callout(_ id: String, text: String, tone: RCCallout.Tone, icon: RCIconGlyph, action: (String, () -> Void)?) {
            let view = callouts[id] ?? {
                let view = RCCallout(text: text, icon: icon, tone: tone)
                view.accessibilityIdentifier = "guest-picker-\(id)"
                callouts[id] = view
                addSubview(view)
                if animated { view.alpha = 0 }
                return view
            }()
            view.text = text
            view.tone = tone
            view.icon = icon
            if let action {
                view.setAction(title: action.0, handler: action.1)
            } else {
                view.setAction(title: nil, handler: nil)
            }
            order.append(id)
        }
        for issue in state.issues {
            let id: String
            switch issue {
            case .noneSelected: id = "none-selected"
            case .unsupported: id = "unsupported"
            case .viewScreenRequired: id = "view-screen-required"
            }
            let action: (String, () -> Void)? = issue.actionTitle.map { title in
                (title, { [weak self] in
                    guard let self else { return }
                    self.commit(RelayAdminGuestPermissionRules.resolve(issue, in: self.selection, operationsSupported: self.operationsSupported))
                })
            }
            callout(id, text: issue.message, tone: .danger, icon: .circleAlert, action: isEnabled ? action : nil)
        }
        for warning in state.warnings {
            switch warning {
            case .rootTerminal: callout("root", text: warning.message, tone: .danger, icon: .shieldAlert, action: nil)
            case .input: callout("input", text: warning.message, tone: .neutral, icon: .hand, action: nil)
            case .unknownPermissions: callout("unknown", text: warning.message, tone: .neutral, icon: .info, action: nil)
            }
        }
        for (id, view) in callouts where !order.contains(id) {
            callouts[id] = nil
            if animated {
                RCMotion.animate(duration: RCMotion.quickDuration, animations: { view.alpha = 0 }, completion: { _ in view.removeFromSuperview() })
            } else {
                view.removeFromSuperview()
            }
        }
        if animated {
            for id in order where callouts[id]?.alpha == 0 {
                guard let view = callouts[id] else { continue }
                RCMotion.animate(duration: 0.22, delay: 0.08) { view.alpha = 1 }
            }
        }
        calloutOrder = order
    }

    static func slug(_ id: String) -> String {
        id.lowercased().replacingOccurrences(of: " ", with: "-")
    }

    // MARK: Layout

    private struct Layout {
        var title: CGRect
        var summary: CGRect
        var viewOnly: CGRect
        var note: CGRect
        var search: CGRect
        var listTitle: CGRect
        var toggle: CGRect
        var list: CGRect
        var categories: CGRect
        var permissions: CGRect
        var empty: CGRect
        var callouts: [CGRect]
        var height: CGFloat
    }

    private func makeLayout(width: CGFloat) -> Layout {
        let fit = { (view: UIView, width: CGFloat) -> CGFloat in ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) }
        // At accessibility sizes the headers' buttons move under their text,
        // so neither is squeezed into a sliver.
        let stacksHeaders = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let buttonSize = viewOnlyButton.sizeThatFits(CGSize(width: stacksHeaders ? width : width / 2, height: .greatestFiniteMagnitude))
        let buttonWidth = min(width, ceil(buttonSize.width))
        let buttonHeight = max(RCButton.Size.small.height, ceil(buttonSize.height))
        let headerTextWidth = stacksHeaders ? width : max(0, width - buttonWidth - RCSpace.md)
        let titleHeight = fit(titleLabel, headerTextWidth)
        let summaryHeight = fit(summaryLabel, headerTextWidth)
        let title: CGRect
        let summary: CGRect
        let viewOnly: CGRect
        var y: CGFloat
        if stacksHeaders {
            title = CGRect(x: 0, y: 0, width: width, height: titleHeight)
            summary = CGRect(x: 0, y: title.maxY + 2, width: width, height: summaryHeight)
            viewOnly = CGRect(x: 0, y: summary.maxY + RCSpace.sm, width: buttonWidth, height: buttonHeight)
            y = viewOnly.maxY + RCSpace.md
        } else {
            let headerHeight = max(titleHeight + 2 + summaryHeight, buttonHeight)
            let textTop = (headerHeight - titleHeight - 2 - summaryHeight) / 2
            title = CGRect(x: 0, y: textTop, width: headerTextWidth, height: titleHeight)
            summary = CGRect(x: 0, y: title.maxY + 2, width: headerTextWidth, height: summaryHeight)
            viewOnly = CGRect(x: width - buttonWidth, y: (headerHeight - buttonHeight) / 2, width: buttonWidth, height: buttonHeight)
            y = headerHeight + RCSpace.md
        }

        var note = CGRect(x: 0, y: y, width: width, height: 0)
        if !noteCallout.isHidden {
            note.size.height = fit(noteCallout, width)
            y = note.maxY + RCSpace.md
        }
        let search = CGRect(x: 0, y: y, width: width, height: fit(searchField, width))
        y = search.maxY + RCSpace.lg

        let columnWidth = usesColumns ? min(260, floor(width * 0.38)) : width
        let permissionsX = usesColumns ? columnWidth + RCSpace.lg : 0
        let permissionsWidth = width - permissionsX
        let toggleSize = toggleButton.sizeThatFits(CGSize(width: stacksHeaders ? permissionsWidth : permissionsWidth / 2, height: .greatestFiniteMagnitude))
        let toggleWidth = min(permissionsWidth, ceil(toggleSize.width))
        let toggleHeight = max(RCButton.Size.small.height, ceil(toggleSize.height))
        let listTitleWidth = max(0, (stacksHeaders ? permissionsWidth : permissionsWidth - toggleWidth - RCSpace.sm) - 4)
        let listTitleHeight = fit(listTitleLabel, listTitleWidth)
        let categoriesTop = y
        let listTitle: CGRect
        let toggle: CGRect
        if stacksHeaders {
            listTitle = CGRect(x: permissionsX + 4, y: y, width: listTitleWidth, height: listTitleHeight)
            toggle = CGRect(x: permissionsX, y: listTitle.maxY + RCSpace.xs, width: toggleWidth, height: toggleHeight)
            y = toggle.maxY + RCSpace.sm
        } else {
            let rowHeight = max(toggleHeight, listTitleHeight)
            listTitle = CGRect(x: permissionsX + 4, y: y + (rowHeight - listTitleHeight) / 2, width: listTitleWidth, height: listTitleHeight)
            toggle = CGRect(x: width - toggleWidth, y: y + (rowHeight - toggleHeight) / 2, width: toggleWidth, height: toggleHeight)
            y += rowHeight + RCSpace.sm
        }

        var list = CGRect(x: 0, y: y, width: width, height: 0)
        var categories = CGRect(x: 0, y: categoriesTop, width: columnWidth, height: 0)
        var permissions = CGRect(x: permissionsX, y: y, width: permissionsWidth, height: 0)
        var empty = CGRect(x: permissionsX, y: y, width: permissionsWidth, height: 0)
        if !emptyLabel.isHidden {
            empty.size.height = fit(emptyLabel, permissionsWidth) + RCSpace.xxl * 2
        }
        if usesColumns {
            categories.size.height = fit(categoryCard, columnWidth)
            if !permissionCard.isHidden { permissions.size.height = fit(permissionCard, permissionsWidth) }
            let rightBottom = max(permissions.maxY, empty.maxY)
            y = max(categories.maxY, rightBottom)
        } else if !listCard.isHidden {
            list.size.height = fit(listCard, width)
            y = list.maxY
        } else {
            y = empty.maxY
        }

        var calloutFrames: [CGRect] = []
        for id in calloutOrder {
            guard let view = callouts[id] else { continue }
            y += RCSpace.md
            let frame = CGRect(x: 0, y: y, width: width, height: fit(view, width))
            calloutFrames.append(frame)
            y = frame.maxY
        }
        return Layout(title: title, summary: summary, viewOnly: viewOnly, note: note, search: search, listTitle: listTitle,
                      toggle: toggle, list: list, categories: categories, permissions: permissions, empty: empty,
                      callouts: calloutFrames, height: y)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: ceil(makeLayout(width: size.width).height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = makeLayout(width: bounds.width)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func place(_ view: UIView, _ rect: CGRect) {
            view.frame = RCLayout.pixelAligned(rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect)
        }
        place(titleLabel, layout.title)
        place(summaryLabel, layout.summary)
        place(viewOnlyButton, layout.viewOnly)
        place(noteCallout, layout.note)
        place(searchField, layout.search)
        place(listTitleLabel, layout.listTitle)
        place(toggleButton, layout.toggle)
        place(listCard, layout.list)
        place(categoryCard, layout.categories)
        place(permissionCard, layout.permissions)
        place(emptyLabel, layout.empty)
        for (id, frame) in zip(calloutOrder, layout.callouts) {
            guard let view = callouts[id] else { continue }
            if view.frame.width == 0 {
                UIView.performWithoutAnimation { place(view, frame); view.layoutIfNeeded() }
            } else {
                place(view, frame)
            }
        }
        for card in [listCard, categoryCard, permissionCard] { card.layoutIfNeeded() }
    }
}
