import UIKit

/// One list row of an administration screen.
struct AdminRowModel: Equatable {
    var id: String
    var content: RCListRow.Content
    var accessibilityIdentifier: String?
    var accessibilityHint: String?
}

/// A titled group of `RCListRow`s keyed by id. Rows are reused across
/// renders, so content changes animate in place. Taps report the row id.
@MainActor
final class AdminRowList {
    let section: AdminGroupSectionView
    var onSelect: ((String) -> Void)?
    private var rows: [String: RCListRow] = [:]

    init(title: String) {
        section = AdminGroupSectionView(title: title)
    }

    func apply(_ models: [AdminRowModel], animated: Bool) {
        let items = models.map { model -> RCListGroupView.Item in
            let row: RCListRow
            if let existing = rows[model.id] {
                row = existing
                if row.content != model.content { row.configure(model.content, animated: animated) }
            } else {
                row = RCListRow(content: model.content)
                let id = model.id
                row.onTap = { [weak self] in self?.onSelect?(id) }
                rows[model.id] = row
            }
            row.accessibilityIdentifier = model.accessibilityIdentifier
            row.accessibilityHintText = model.accessibilityHint
            return RCListGroupView.Item(id: model.id, view: row)
        }
        let keep = Set(models.map(\.id))
        for id in rows.keys where !keep.contains(id) { rows[id] = nil }
        section.setRows(items, animated: animated)
    }
}
