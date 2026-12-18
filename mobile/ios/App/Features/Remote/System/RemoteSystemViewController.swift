import Combine
import RctlRealtime
import UIKit

/// System inspector and manager for direct LAN sessions: segmented Packages /
/// Tweaks / Dylibs with live search, filters, sorting, owner lookup, detail
/// screens, and confirmed destructive actions.
@MainActor
final class RemoteSystemViewController: RCViewController, UIScrollViewDelegate {
    private let model: RemoteSystemModel
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }

    private let topBar = RCTopBar()
    private let ownerLookupButton = RCIconButton(icon: .fileText, variant: .plain, diameter: 40, accessibilityLabel: "Find owning package")
    private let refreshButton = RCIconButton(icon: .refreshCw, variant: .plain, diameter: 40, accessibilityLabel: "Refresh")

    private let segmented = RCSegmentedControl(
        items: RemoteSystemTab.allCases.map { RCSegmentedControl.Item(title: $0.title) },
        selectedIndex: 0
    )
    private let searchField = RCSearchField(placeholder: RemoteSystemTab.packages.searchPlaceholder)
    private let filterButton = RCButton(title: "User", icon: .filter, variant: .secondary, size: .small)

    private let respringCallout = RCCallout(text: "Changes apply after a respring.", icon: .triangleAlert, tone: .accent)
    private let staleErrorCallout = RCCallout(text: "", icon: .circleAlert, tone: .danger)

    private lazy var list: RCCollectionList<RemoteSystemRow> = {
        let view = RCCollectionList<RemoteSystemRow> { row in
            Self.rowContent(for: row)
        }
        return view
    }()

    private var actionTask: Task<Void, Never>?

    init(model: RemoteSystemModel) {
        self.model = model
        super.init(chrome: .stage)
    }

    deinit {
        actionTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureTopBar()
        configureControls()
        configureList()
        renderer.observe(model)
        renderer.renderNow()
        model.loadTab(.packages)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || isBeingDismissed {
            actionTask?.cancel()
            actionTask = nil
            model.stop()
        }
    }

    // MARK: - Setup

    private func configureTopBar() {
        topBar.title = "System"
        topBar.showsBackButton = true
        topBar.showsTitleAtRest = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }
        ownerLookupButton.accessibilityIdentifier = "system-owner-lookup"
        ownerLookupButton.onTap = { [weak self] in self?.presentOwnerLookup() }
        refreshButton.accessibilityIdentifier = "system-refresh"
        refreshButton.onTap = { [weak self] in
            guard let self else { return }
            self.model.loadTab(self.model.selectedTab, force: true)
        }
        topBar.trailingViews = [ownerLookupButton, refreshButton]
    }

    private func configureControls() {
        segmented.accessibilityIdentifier = "system-tabs"
        segmented.onChange = { [weak self] index in
            guard let self, let tab = RemoteSystemTab(rawValue: index) else { return }
            self.model.selectedTab = tab
            self.model.searchQuery = ""
            self.searchField.text = ""
            self.model.loadTab(tab)
            self.render()
        }

        searchField.textField.accessibilityIdentifier = "system-search"
        searchField.onChange = { [weak self] text in
            guard let self else { return }
            self.model.searchQuery = text
            self.render()
        }

        filterButton.accessibilityIdentifier = "system-filter-menu"
        RCMenu.attach(to: filterButton) { [weak self] in
            self?.buildFilterMenu() ?? []
        }

        respringCallout.isHidden = true
        respringCallout.accessibilityIdentifier = "system-respring-banner"
        respringCallout.setAction(title: "Respring") { [weak self] in
            self?.confirmRespring()
        }

        staleErrorCallout.isHidden = true
        staleErrorCallout.setAction(title: "Retry") { [weak self] in
            guard let self else { return }
            self.model.loadTab(self.model.selectedTab, force: true)
        }

        [list, segmented, searchField, filterButton, respringCallout, staleErrorCallout, topBar].forEach(view.addSubview)
    }

    private func configureList() {
        list.scrollDelegate = self
        list.onSelect = { [weak self] row in
            self?.openDetail(for: row)
        }
        list.accessibilityActionsProvider = { [weak self] row in
            self?.accessibilityActions(for: row) ?? []
        }
        list.attachRefreshControl { [weak self] in
            await self?.model.refreshCurrentTab()
        }
    }

    // MARK: - Filter & Sort menu

    private func buildFilterMenu() -> [RCMenuSection] {
        switch model.selectedTab {
        case .packages:
            let filters = RemotePackageFilter.allCases.map { filter in
                RCMenuItem(filter.title, isChecked: model.packageFilter == filter) { [weak self] in
                    self?.model.packageFilter = filter
                    self?.render()
                }
            }
            let sorts = RemotePackageSort.allCases.map { sort in
                RCMenuItem(
                    sort.title,
                    isEnabled: model.packageFilter != .recent,
                    isChecked: (model.packageFilter == .recent ? .installed : model.packageSort) == sort
                ) { [weak self] in
                    self?.model.packageSort = sort
                    self?.render()
                }
            }
            return [
                RCMenuSection(title: "Filter", items: filters),
                RCMenuSection(title: "Sort by", items: sorts),
            ]
        case .tweaks:
            let filters = RemoteTweakFilter.allCases.map { filter in
                RCMenuItem(filter.title, isChecked: model.tweakFilter == filter) { [weak self] in
                    self?.model.tweakFilter = filter
                    self?.render()
                }
            }
            return [RCMenuSection(title: "Filter tweaks", items: filters)]
        case .dylibs:
            let filters = RemoteDylibFilter.allCases.map { filter in
                RCMenuItem(filter.title, isChecked: model.dylibFilter == filter) { [weak self] in
                    self?.model.dylibFilter = filter
                    self?.render()
                }
            }
            return [RCMenuSection(title: "Filter libraries", items: filters)]
        }
    }

    private var activeFilterTitle: String {
        switch model.selectedTab {
        case .packages:
            if model.packageFilter == .recent { return "Recent" }
            if model.packageSort == .name { return model.packageFilter.title }
            return "\(model.packageFilter.title) · \(model.packageSort == .size ? "Size" : "Date")"
        case .tweaks:
            return model.tweakFilter.title
        case .dylibs:
            return model.dylibFilter.title
        }
    }

    // MARK: - Render

    private func render() {
        let tab = model.selectedTab
        let systemAvailable = model.availability(of: .system).isAvailable

        ownerLookupButton.isEnabled = systemAvailable
        refreshButton.isEnabled = systemAvailable && !model.isBusy(tab)

        if segmented.selectedIndex != tab.rawValue {
            segmented.setSelectedIndex(tab.rawValue, animated: false)
        }
        let compactSegments = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        for item in RemoteSystemTab.allCases {
            let spoken: String
            let visible: String
            if let count = model.count(for: item) {
                spoken = "\(item.title) \(count)"
                visible = compactSegments ? item.title : spoken
            } else {
                spoken = item.title
                visible = item.title
            }
            segmented.setTitle(visible, forSegmentAt: item.rawValue, accessibilityLabel: spoken, animated: false)
        }

        searchField.placeholder = tab.searchPlaceholder
        filterButton.title = activeFilterTitle

        let showRespring = model.needsRespring && model.availability(of: .respring).isAvailable
        let bannerChanged = respringCallout.isHidden == showRespring
        respringCallout.isHidden = !showRespring

        let loaded = model.isLoaded(tab)
        let tabError = model.error(for: tab)
        let showStaleError = loaded && tabError != nil
        let staleChanged = staleErrorCallout.isHidden == showStaleError
        staleErrorCallout.isHidden = !showStaleError
        if let tabError, showStaleError {
            staleErrorCallout.text = "Could not refresh \(tab.title.lowercased()). \(tabError)"
        }

        if bannerChanged || staleChanged {
            view.setNeedsLayout()
        }

        if !loaded {
            if let tabError {
                let retry = RCButton(title: "Try Again", icon: .refreshCw, variant: .secondary, size: .medium)
                retry.onTap = { [weak self] in self?.model.loadTab(tab, force: true) }
                list.setEmptyState(
                    icon: .circleAlert,
                    title: "Could not load \(tab.title.lowercased())",
                    message: tabError,
                    actions: [retry]
                )
                list.apply(items: [], animated: false)
            } else {
                list.showSkeleton(rows: 8, animated: false)
            }
            return
        }

        let rows = model.visibleRows
        if rows.isEmpty {
            let trimmed = model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                list.setEmptyState(
                    icon: .search,
                    title: "No matches",
                    message: "Nothing in \(tab.title.lowercased()) matched \"\(trimmed)\"."
                )
            } else {
                list.setEmptyState(
                    icon: tab == .packages ? .package : (tab == .tweaks ? .puzzle : .library),
                    title: "Nothing here",
                    message: "No \(tab.title.lowercased()) matched the selected filter."
                )
            }
        }
        list.apply(items: rows, animated: true)
    }

    private static func rowContent(for row: RemoteSystemRow) -> RCListRow.Content {
        switch row {
        case let .package(pkg):
            let subtitleParts = [pkg.version, pkg.section].filter { !$0.isEmpty }
            let detail = subtitleParts.isEmpty ? pkg.id : subtitleParts.joined(separator: " · ")
            let size = RemoteSystemPresentation.formatBytes(pkg.size)
            return RCListRow.Content(
                title: pkg.name,
                detail: detail,
                glyph: .package,
                tileTone: pkg.isUserPackage ? .accent : .neutral,
                trailing: size.isEmpty ? .chevron : .captionAndChevron(size)
            )
        case let .tweak(tweak):
            let target = RemoteSystemPresentation.targetSummary(for: tweak)
            let trailing: RCListRow.Trailing
            if !tweak.present {
                trailing = .badgeAndChevron(text: "No dylib", tone: .neutral, busy: false)
            } else if !tweak.enabled {
                trailing = .badgeAndChevron(text: "Off", tone: .neutral, busy: false)
            } else {
                let size = RemoteSystemPresentation.formatBytes(tweak.size)
                trailing = size.isEmpty ? .chevron : .captionAndChevron(size)
            }
            return RCListRow.Content(
                title: tweak.name,
                detail: target,
                glyph: .puzzle,
                tileTone: tweak.enabled ? .accent : .muted,
                trailing: trailing,
                appearsEnabled: tweak.enabled
            )
        case let .dylib(dylib):
            let trailing: RCListRow.Trailing = dylib.injected
                ? .badgeAndChevron(text: "Injected", tone: .accent, busy: false)
                : {
                    let size = RemoteSystemPresentation.formatBytes(dylib.size)
                    return size.isEmpty ? .chevron : .captionAndChevron(size)
                }()
            return RCListRow.Content(
                title: dylib.name,
                detail: dylib.path,
                detailIsMonospaced: true,
                glyph: .library,
                tileTone: dylib.injected ? .accent : .neutral,
                trailing: trailing
            )
        }
    }

    private func accessibilityActions(for row: RemoteSystemRow) -> [UIAccessibilityCustomAction] {
        switch row {
        case let .package(pkg):
            return [
                UIAccessibilityCustomAction(name: "Copy identifier") { _ in
                    UIPasteboard.general.string = pkg.id
                    RCToast.show("Identifier copied", tone: .success, icon: .copy, duration: 1.8)
                    return true
                },
            ]
        case let .tweak(tweak):
            return [
                UIAccessibilityCustomAction(name: "Copy path") { _ in
                    UIPasteboard.general.string = tweak.path
                    RCToast.show("Path copied", tone: .success, icon: .copy, duration: 1.8)
                    return true
                },
            ]
        case let .dylib(dylib):
            return [
                UIAccessibilityCustomAction(name: "Copy path") { _ in
                    UIPasteboard.general.string = dylib.path
                    RCToast.show("Path copied", tone: .success, icon: .copy, duration: 1.8)
                    return true
                },
            ]
        }
    }

    // MARK: - Navigation & Actions

    private func openDetail(for row: RemoteSystemRow) {
        switch row {
        case let .package(pkg):
            let detail = RemoteSystemPackageDetailViewController(model: model, package: pkg)
            navigationController?.pushViewController(detail, animated: !RCMotion.reduceMotion)
        case let .tweak(tweak):
            let detail = RemoteSystemTweakDetailViewController(model: model, tweak: tweak)
            navigationController?.pushViewController(detail, animated: !RCMotion.reduceMotion)
        case let .dylib(dylib):
            let detail = RemoteSystemDylibDetailViewController(model: model, dylib: dylib)
            navigationController?.pushViewController(detail, animated: !RCMotion.reduceMotion)
        }
    }

    private func presentOwnerLookup() {
        let sheet = RemoteSystemOwnerLookupSheet(model: model) { [weak self] pkg in
            guard let self else { return }
            let detail = RemoteSystemPackageDetailViewController(model: self.model, package: pkg)
            self.navigationController?.pushViewController(detail, animated: !RCMotion.reduceMotion)
        }
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    private func confirmRespring() {
        guard model.availability(of: .respring).isAvailable else { return }
        RCHaptics.play(.warning)
        RCDialog.present(
            title: "Respring \(model.deviceName)?",
            message: "Restarts SpringBoard so tweak and package changes take effect. The remote session will disconnect briefly.",
            icon: .rotateCcw,
            tone: .danger,
            actions: [
                RCDialogAction("Cancel", style: .cancel),
                RCDialogAction("Later", style: .secondary) { [weak self] in
                    self?.model.dismissRespringPrompt()
                },
                RCDialogAction("Respring", style: .destructive) { [weak self] in
                    self?.performRespring()
                },
            ],
            from: self
        )
    }

    private func performRespring() {
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.model.respring()
                RCHaptics.play(.success)
                RCToast.show("Respringing \(self.model.deviceName)", tone: .info, icon: .rotateCcw, duration: 3)
            } catch is CancellationError {
                return
            } catch {
                RCHaptics.play(.warning)
                RCToast.show("Respring failed", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 4)
            }
        }
    }

    // MARK: - Layout & Scroll

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.track(scrollView)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            render()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        let topHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: width, height: topHeight)

        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let x = column.left
        let inner = max(0, width - column.left - column.right)
        var y = topHeight + RCSpace.sm

        let segH = ceil(segmented.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        segmented.frame = CGRect(x: x, y: y, width: inner, height: segH)
        y += segH + RCSpace.sm

        let isStacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let searchH = ceil(searchField.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        if isStacked {
            searchField.frame = CGRect(x: x, y: y, width: inner, height: searchH)
            y += searchH + RCSpace.sm
            let filterH = ceil(filterButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            filterButton.frame = CGRect(x: x, y: y, width: inner, height: filterH)
            y += filterH + RCSpace.sm
        } else {
            let filterSize = filterButton.sizeThatFits(CGSize(width: inner * 0.45, height: .greatestFiniteMagnitude))
            let filterW = min(ceil(filterSize.width), inner * 0.45)
            let filterH = max(searchH, ceil(filterSize.height))
            let searchW = max(0, inner - filterW - RCSpace.sm)
            searchField.frame = CGRect(x: x, y: y + (filterH - searchH) / 2, width: searchW, height: searchH)
            filterButton.frame = CGRect(x: x + searchW + RCSpace.sm, y: y, width: filterW, height: filterH)
            y += filterH + RCSpace.sm
        }

        if !respringCallout.isHidden {
            let h = ceil(respringCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            respringCallout.frame = CGRect(x: x, y: y, width: inner, height: h)
            y += h + RCSpace.sm
        }

        if !staleErrorCallout.isHidden {
            let h = ceil(staleErrorCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            staleErrorCallout.frame = CGRect(x: x, y: y, width: inner, height: h)
            y += h + RCSpace.sm
        }

        list.frame = CGRect(x: 0, y: y, width: width, height: max(0, view.bounds.height - y))
        list.collectionView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: view.safeAreaInsets.bottom + RCSpace.xl, right: 0)
    }
}
