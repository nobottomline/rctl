import RctlClient
import UIKit

// Shared base for item detail screens. Each area keeps its screen in its own
// file (device, controller, session).

/// Key/value rows in one group, reused across renders.
@MainActor
final class AdminDetailRows {
    let section: AdminGroupSectionView
    private var rows: [String: AdminKeyValueRowView] = [:]

    init(title: String) {
        section = AdminGroupSectionView(title: title)
        section.group.separatorInset = 16
    }

    func apply(_ values: [(String, String)], animated: Bool) {
        section.setRows(values.map { key, value in
            let row = rows[key] ?? AdminKeyValueRowView()
            rows[key] = row
            row.configure(key: key, value: value)
            return RCListGroupView.Item(id: key, view: row)
        }, animated: animated)
    }
}

/// A detail screen made of key/value groups.
@MainActor
class AdminDetailViewController: AdminSectionViewController {
    private var groups: [AdminDetailRows] = []

    func addGroup(_ title: String) -> AdminDetailRows {
        let group = AdminDetailRows(title: title)
        group.section.group.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        groups.append(group)
        contentView.addSubview(group.section)
        return group
    }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let visible = groups.filter { !$0.section.isHidden }
        return visible.map { $0.section.sizeThatFits(fit).height }.reduce(0, +) + CGFloat(max(0, visible.count - 1)) * RCSpace.xxl
    }

    override func layoutContent(width: CGFloat) {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y: CGFloat = 0
        for group in groups where !group.section.isHidden {
            let height = group.section.sizeThatFits(fit).height
            group.section.frame = CGRect(x: 0, y: y, width: width, height: height)
            group.section.layoutIfNeeded()
            y += height + RCSpace.xxl
        }
    }
}
