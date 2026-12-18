import UIKit

/// A section whose content is one or more row lists. The stub screens use it;
/// full screens may keep it or lay out their own content.
@MainActor
class AdminListSectionViewController: AdminSectionViewController {
    private(set) var lists: [AdminRowList] = []

    func addList(title: String, onSelect: @escaping (String) -> Void) -> AdminRowList {
        let list = AdminRowList(title: title)
        list.onSelect = onSelect
        list.section.group.onHeightChange = { [weak self] _ in self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0) }
        lists.append(list)
        contentView.addSubview(list.section)
        return list
    }

    private var visibleLists: [AdminRowList] { lists.filter { !$0.section.isHidden } }

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let heights = visibleLists.map { $0.section.sizeThatFits(fit).height }
        return heights.reduce(0, +) + CGFloat(max(0, heights.count - 1)) * RCSpace.xxl
    }

    override func layoutContent(width: CGFloat) {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y: CGFloat = 0
        for list in visibleLists {
            let height = list.section.sizeThatFits(fit).height
            list.section.frame = CGRect(x: 0, y: y, width: width, height: height)
            list.section.layoutIfNeeded()
            y += height + RCSpace.xxl
        }
    }
}
