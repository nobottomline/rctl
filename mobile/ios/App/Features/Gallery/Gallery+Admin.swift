#if DEBUG
import UIKit

/// Relay administration primitives: toggle rows, multi-select check rows,
/// search fields, key/value rows, section wrappers, and recycling lists.
///
/// Debug hooks (combine with `--rctl-gallery=admin`):
/// - `--rctl-gallery-scroll=<points>` scrolls the gallery after launch.
extension GalleryCatalog {
    static func admin() -> [GallerySection] {
        [
            GallerySection(id: "admin", title: "Admin primitives", items: [
                GalleryItem("Toggle rows") { host in
                    AdminGalleryHooks.install(on: host)
                    return AdminToggleDemo()
                },
                GalleryItem("Multi-select check rows") { _ in
                    let group = RCListGroupView()
                    group.separatorInset = RCCheckRow.textLeadingInset
                    let rows = [
                        RCCheckRow(title: "View screen", detail: "Screen", isChecked: true),
                        RCCheckRow(title: "Touch input", detail: "Input", isChecked: false),
                        RCCheckRow(
                            title: "Root terminal",
                            detail: "Operations",
                            trailingCaption: "Device update required",
                            isChecked: true,
                            availability: .disabledRemovable
                        ),
                        RCCheckRow(
                            title: "File upload",
                            detail: "Files",
                            trailingCaption: "Device update required",
                            isChecked: false,
                            availability: .disabled
                        ),
                    ]
                    group.setItems(rows.enumerated().map { .init(id: "check-\($0.offset)", view: $0.element) }, animated: false)
                    return group
                },
                GalleryItem("Search fields") { _ in
                    AdminSearchFieldsDemo()
                },
                GalleryItem("Key / value rows") { _ in
                    let group = RCListGroupView()
                    group.separatorInset = RCKeyValueRow.insets.left
                    let rows = [
                        RCKeyValueRow(label: "Controller", value: "Studio iPhone"),
                        RCKeyValueRow(
                            label: "Controller ID",
                            value: "ctrl_0195f2c8-9a4e-7c30-8f41-b71d8a39e204",
                            valueIsMonospaced: true,
                            isCopyable: true
                        ),
                        RCKeyValueRow(label: "Presence", value: "Online", tone: .success),
                        RCKeyValueRow(label: "Authorization", value: "Revoked", tone: .danger),
                        RCKeyValueRow(label: "Update", value: "v0.4.2 available", tone: .accent),
                        RCKeyValueRow(label: "Last heartbeat", value: nil),
                    ]
                    group.setItems(rows.enumerated().map { .init(id: "kv-\($0.offset)", view: $0.element) }, animated: false)
                    return group
                },
                GalleryItem("Key / value rows · accessibility size (AX3)") { host in
                    AdminTraitPreview.make(host: host, category: .accessibilityExtraLarge) {
                        let group = RCListGroupView()
                        group.separatorInset = RCKeyValueRow.insets.left
                        let rows = [
                            RCKeyValueRow(
                                label: "Controller ID",
                                value: "ctrl_0195f2c8-9a4e-7c30-8f41-b71d8a39e204",
                                valueIsMonospaced: true,
                                isCopyable: true
                            ),
                            RCKeyValueRow(label: "Presence", value: "Online", tone: .success),
                        ]
                        group.setItems(rows.enumerated().map { .init(id: "kv-ax-\($0.offset)", view: $0.element) }, animated: false)
                        return group
                    }
                },
                GalleryItem("Key / value rows · wrapping values") { _ in
                    let group = RCListGroupView()
                    group.separatorInset = RCKeyValueRow.insets.left
                    let rows = [
                        RCKeyValueRow(content: .init(
                            label: "Browser",
                            value: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_2) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Safari/605.1.15",
                            isCopyable: true,
                            wrapsValue: true
                        )),
                        RCKeyValueRow(label: "Signed in", value: "12 minutes ago"),
                    ]
                    group.setItems(rows.enumerated().map { .init(id: "kv-wrap-\($0.offset)", view: $0.element) }, animated: false)
                    return group
                },
                GalleryItem("Section wrapper (header + group + footnote)") { host in
                    AdminSectionDemo(host: host)
                },
                GalleryItem("Recycling collection list · activity log", height: 340) { _ in
                    AdminCollectionListDemo()
                },
                GalleryItem("Recycling collection list · skeleton", height: 260) { _ in
                    let list = RCCollectionList<AdminActivityEntry> { $0.rowContent }
                    list.cardTopInset = RCSpace.sm
                    list.cardBottomInset = RCSpace.sm
                    list.showSkeleton(rows: 3, animated: false)
                    return AdminFramedList(list)
                },
                GalleryItem("Recycling collection list · empty state", height: 260) { _ in
                    let list = RCCollectionList<AdminActivityEntry> { $0.rowContent }
                    list.setEmptyState(
                        icon: .history,
                        title: "No activity yet",
                        message: "Session openings, permission updates, and revocations appear here."
                    )
                    list.apply(items: [], animated: false)
                    return AdminFramedList(list)
                },
            ]),
        ]
    }
}

@MainActor
private enum AdminGalleryHooks {
    private static var installed = false

    static func install(on host: UIViewController) {
        guard !installed else { return }
        installed = true
        if let value = DebugLaunch.argument("rctl-gallery-scroll"), let offset = Double(value) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated {
                    guard let scrollView = host.view.subviews.compactMap({ $0 as? UIScrollView }).first else { return }
                    let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                    scrollView.setContentOffset(CGPoint(x: 0, y: min(CGFloat(offset), maxY)), animated: false)
                }
            }
        }
    }
}

@MainActor
private final class AdminToggleDemo: UIView {
    private let group = RCListGroupView()
    private let approvalRow = RCToggleRow(
        title: "Require approval",
        detail: "Hold new controllers until approved",
        glyph: .shieldCheck,
        tileTone: .accent,
        isOn: true
    )
    private let discoveryRow = RCToggleRow(
        title: "Allow guest tokens",
        glyph: .keyRound,
        tileTone: .neutral,
        isOn: false
    )
    private let syncingRow = RCToggleRow(
        content: .init(
            title: "Syncing policy",
            detail: "Applying change on relay",
            glyph: .server,
            tileTone: .success,
            isOn: true,
            isBusy: true
        )
    )
    private let disabledRow = RCToggleRow(
        content: .init(
            title: "Relay-only mode",
            detail: "Managed by relay administrator",
            glyph: .lock,
            tileTone: .neutral,
            isOn: false,
            isEnabled: false
        )
    )

    override init(frame: CGRect) {
        super.init(frame: frame)
        approvalRow.accessibilityHintText = "Toggles approval requirement for new controllers"
        group.setItems([
            .init(id: "approval", view: approvalRow),
            .init(id: "discovery", view: discoveryRow),
            .init(id: "syncing", view: syncingRow),
            .init(id: "disabled", view: disabledRow),
        ], animated: false)
        addSubview(group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        group.sizeThatFits(size)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        group.frame = bounds
    }
}

@MainActor
private final class AdminSearchFieldsDemo: UIView {
    private let emptyField = RCSearchField(placeholder: "Find a permission…")
    private let populatedField = RCSearchField(placeholder: "Filter activity…")
    private let disabledField = RCSearchField(placeholder: "Search disabled")

    override init(frame: CGRect) {
        super.init(frame: frame)
        populatedField.text = "terminal"
        disabledField.text = "camera"
        disabledField.isEnabled = false
        [emptyField, populatedField, disabledField].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let fieldHeight = emptyField.sizeThatFits(size).height
        return CGSize(width: size.width, height: fieldHeight * 3 + RCSpace.md * 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let fieldHeight = emptyField.sizeThatFits(bounds.size).height
        var y: CGFloat = 0
        for field in [emptyField, populatedField, disabledField] {
            field.frame = CGRect(x: 0, y: y, width: bounds.width, height: fieldHeight)
            y += fieldHeight + RCSpace.md
        }
    }
}

@MainActor
private final class AdminSectionDemo: UIView {
    private let section: RCSection
    private let addButton = RCIconButton(icon: .plus, variant: .ghost, diameter: 32, iconSize: 16, accessibilityLabel: "Add row")
    private weak var host: UIViewController?
    private var rowCount = 2

    init(host: UIViewController) {
        self.host = host
        section = RCSection(
            title: "Policy",
            subtitle: "2 rules",
            accessoryView: addButton,
            footnote: "Changes take effect on the next controller heartbeat."
        )
        super.init(frame: .zero)
        addSubview(section)
        addButton.onTap = { [weak self] in self?.cycleRows() }
        section.onHeightChange = { [weak host] _ in
            host?.view.setNeedsLayout()
            host?.view.layoutIfNeeded()
        }
        applyRows(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private func cycleRows() {
        rowCount = rowCount >= 3 ? 1 : rowCount + 1
        section.subtitle = "\(rowCount) \(rowCount == 1 ? "rule" : "rules")"
        applyRows(animated: true)
    }

    private func applyRows(animated: Bool) {
        let all: [RCListGroupView.Item] = [
            .init(id: "r1", view: RCToggleRow(title: "Auto-expire guest links", glyph: .history, isOn: true)),
            .init(id: "r2", view: RCListRow(content: .init(title: "Approved controllers", detail: "4 active", glyph: .users, tileTone: .neutral, trailing: .chevron))),
            .init(id: "r3", view: RCListRow(content: .init(title: "Audit retention", detail: "30 days", glyph: .activity, tileTone: .neutral, trailing: .chevron))),
        ]
        section.setItems(Array(all.prefix(rowCount)), animated: animated)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        section.sizeThatFits(size)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        section.frame = bounds
    }
}

private struct AdminActivityEntry: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let detail: String
    let time: String
    let glyph: RCIconGlyph
    let tone: RCIconTile.Tone

    @MainActor
    var rowContent: RCListRow.Content {
        RCListRow.Content(
            title: title,
            detail: detail,
            glyph: glyph,
            tileTone: tone,
            trailing: .captionAndChevron(time)
        )
    }
}

@MainActor
private final class AdminCollectionListDemo: UIView {
    private let list: RCCollectionList<AdminActivityEntry>
    private let framed: AdminFramedList
    private let footerToggle = RCButton(title: "Loading footer", variant: .secondary, size: .small)

    override init(frame: CGRect) {
        list = RCCollectionList<AdminActivityEntry> { $0.rowContent }
        framed = AdminFramedList(list)
        super.init(frame: frame)
        let samples: [AdminActivityEntry] = (0..<60).map { index in
            switch index % 4 {
            case 0:
                AdminActivityEntry(id: "ev-\(index)", title: "Session opened", detail: "Studio iPhone → Office iPad", time: "\(index + 1)m", glyph: .screenShare, tone: .success)
            case 1:
                AdminActivityEntry(id: "ev-\(index)", title: "Permissions updated", detail: "Added keyboard access", time: "\(index + 1)m", glyph: .shieldCheck, tone: .accent)
            case 2:
                AdminActivityEntry(id: "ev-\(index)", title: "Token issued", detail: "Guest link · 24 h", time: "\(index + 1)m", glyph: .keyRound, tone: .neutral)
            default:
                AdminActivityEntry(id: "ev-\(index)", title: "Controller revoked", detail: "Old iPhone", time: "\(index + 1)m", glyph: .logOut, tone: .danger)
            }
        }
        list.cardTopInset = RCSpace.sm
        list.cardBottomInset = RCSpace.sm
        list.onSelect = { _ in }
        list.apply(items: samples, animated: false)
        list.footerState = .loading
        _ = list.attachRefreshControl {
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        footerToggle.onTap = { [weak self] in
            guard let self else { return }
            let loading = self.list.footerState != .loading
            self.list.footerState = loading ? .loading : .end
            self.footerToggle.title = loading ? "End of list" : "Loading footer"
        }
        footerToggle.title = "End of list"
        addSubview(footerToggle)
        addSubview(framed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let buttonHeight = RCButton.Size.small.height
        footerToggle.frame = CGRect(x: 0, y: 0, width: footerToggle.sizeThatFits(.zero).width, height: buttonHeight)
        let top = buttonHeight + RCSpace.sm
        framed.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }
}

/// Subtle sunken container framing an embedded `RCCollectionList` inside the gallery.
@MainActor
private final class AdminFramedList: RCView {
    private let list: UIView

    init(_ list: UIView) {
        self.list = list
        super.init(frame: .zero)
        clipsToBounds = true
        applyCornerRadius(RCRadius.lg)
        addSubview(list)
    }

    override func updateAppearance() {
        withoutImplicitAnimations {
            layer.backgroundColor = RCColor.backgroundDeep.cgColor(for: self)
            layer.borderColor = RCColor.line.cgColor(for: self)
            layer.borderWidth = RCLayout.hairline
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        list.frame = bounds
    }
}

@MainActor
private enum AdminTraitPreview {
    static func make(host: UIViewController, category: UIContentSizeCategory, content: () -> UIView) -> UIView {
        let child = UIViewController()
        let container = AdminTraitContainer(content: content())
        child.view = container
        host.addChild(child)
        host.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: category), forChild: child)
        child.didMove(toParent: host)
        return container
    }
}

@MainActor
private final class AdminTraitContainer: UIView {
    private let content: UIView

    init(content: UIView) {
        self.content = content
        super.init(frame: .zero)
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: content.sizeThatFits(size).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        content.frame = bounds
    }
}
#endif
