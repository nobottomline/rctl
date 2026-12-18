import Combine
import RctlRealtime
import UIKit

/// Searchable list of applications installed on the controlled device, plus a
/// custom bundle-ID launcher. Pushed from Console → Installed apps.
@MainActor
final class RemoteConsoleAppsViewController: RCViewController, UIScrollViewDelegate {
    private let model: RemoteConsoleModel
    private let topBar = RCTopBar()
    private let customLaunchButton = RCIconButton(icon: .squareTerminal, variant: .plain, diameter: 40, accessibilityLabel: "Launch by bundle ID")
    private let refreshButton = RCIconButton(icon: .refreshCw, variant: .plain, diameter: 40, accessibilityLabel: "Refresh apps")
    private let searchField = RCSearchField(placeholder: "Search apps or bundle IDs")
    private let list = RCCollectionList<DeviceApp> { app in
        RCListRow.Content(
            title: app.name,
            detail: app.id,
            detailIsMonospaced: true,
            glyph: .appWindow,
            tileTone: .neutral,
            trailing: .none
        )
    }

    private var query = ""
    private var launchTask: Task<Void, Never>?
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }

    init(model: RemoteConsoleModel) {
        self.model = model
        super.init(chrome: .stage)
    }

    deinit {
        launchTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        topBar.title = "Applications"
        topBar.showsBackButton = true
        topBar.showsTitleAtRest = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion) }
        customLaunchButton.accessibilityIdentifier = "console-apps-custom-launch"
        customLaunchButton.onTap = { [weak self] in self?.presentCustomBundleSheet() }
        refreshButton.accessibilityIdentifier = "console-apps-refresh"
        refreshButton.onTap = { [weak self] in self?.model.refreshApps() }
        topBar.trailingViews = [customLaunchButton, refreshButton]

        searchField.textField.accessibilityIdentifier = "console-apps-search"
        searchField.onChange = { [weak self] text in
            guard let self else { return }
            self.query = text
            self.render()
        }
        searchField.onSubmit = { [weak self] text in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let matches = RemoteConsoleModel.filterApps(self.model.apps.value ?? [], query: trimmed)
            if matches.count == 1 {
                self.launch(bundleID: matches[0].id, displayName: matches[0].name)
            }
        }

        list.scrollDelegate = self
        list.onSelect = { [weak self] app in
            self?.launch(bundleID: app.id, displayName: app.name)
        }
        list.attachRefreshControl { [weak self] in
            guard let self else { return }
            self.model.refreshApps()
        }

        view.addSubview(list)
        view.addSubview(searchField)
        view.addSubview(topBar)

        renderer.observe(model)
        renderer.renderNow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if case .idle = model.apps {
            model.refreshApps()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        launchTask?.cancel()
        launchTask = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let topHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: topHeight)

        let column = RCLayout.columnInset(width: view.bounds.width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let inner = max(0, view.bounds.width - column.left - column.right)
        let searchHeight = searchField.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height
        searchField.frame = CGRect(x: column.left, y: topHeight + RCSpace.sm, width: inner, height: searchHeight)

        let listTop = searchField.frame.maxY + RCSpace.sm
        list.frame = CGRect(x: 0, y: listTop, width: view.bounds.width, height: max(0, view.bounds.height - listTop))
        list.collectionView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: view.safeAreaInsets.bottom + RCSpace.xl, right: 0)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.track(scrollView)
    }

    private func render() {
        let available = model.availability(of: .console).isAvailable
        customLaunchButton.isEnabled = available
        refreshButton.isEnabled = available

        switch model.apps {
        case .idle, .loading:
            list.showSkeleton(rows: 8, animated: false)
        case let .failed(message):
            let retry = RCButton(title: "Try Again", icon: .refreshCw, variant: .secondary, size: .medium)
            retry.onTap = { [weak self] in self?.model.refreshApps() }
            list.setEmptyState(icon: .circleAlert, title: "Could not load apps", message: message, actions: [retry])
            list.apply(items: [], animated: false)
        case let .loaded(allApps):
            let filtered = RemoteConsoleModel.filterApps(allApps, query: query)
            if filtered.isEmpty {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let launchDirect = RCButton(title: "Launch \"\(trimmed)\"", icon: .squareTerminal, variant: .secondary, size: .medium)
                    launchDirect.onTap = { [weak self] in
                        self?.launch(bundleID: trimmed, displayName: trimmed)
                    }
                    list.setEmptyState(
                        icon: .search,
                        title: "No matching apps",
                        message: "No installed app matched \"\(trimmed)\". You can still try launching it as a bundle identifier.",
                        actions: [launchDirect]
                    )
                } else {
                    list.setEmptyState(
                        icon: .appWindow,
                        title: "No apps reported",
                        message: "The device returned an empty application list."
                    )
                }
            }
            list.apply(items: filtered, animated: true)
        }
    }

    private func launch(bundleID: String, displayName: String) {
        guard model.availability(of: .console).isAvailable else { return }
        launchTask?.cancel()
        launchTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.model.launchApp(query: bundleID)
                guard !Task.isCancelled else { return }
                RCHaptics.play(.success)
                RCToast.show("Launched \(displayName)", tone: .success, icon: .appWindow, duration: 2)
            } catch is CancellationError {
                return
            } catch {
                RCHaptics.play(.warning)
                RCToast.show("Could not launch app", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 3.5)
            }
        }
    }

    private func presentCustomBundleSheet() {
        let sheet = RemoteConsolePromptSheet(config: .init(
            title: "Launch by bundle ID",
            subtitle: "Enter an app name or reverse-DNS bundle identifier.",
            fields: [
                .init(
                    label: "App or bundle identifier",
                    placeholder: "com.apple.Preferences",
                    isMonospaced: true,
                    autocapitalization: .none,
                    autocorrection: .no,
                    accessibilityIdentifier: "console-launch-bundle-field"
                ),
            ],
            submitTitle: "Launch",
            submitIcon: .play,
            validate: { values in
                do {
                    _ = try DeviceConsoleValidation.validateBundleID(values[0])
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            onSubmit: { [weak self] values, _ in
                guard let self else { return }
                try await self.model.launchApp(query: values[0])
                RCToast.show("Launch requested", message: values[0].trimmingCharacters(in: .whitespacesAndNewlines), tone: .success, icon: .appWindow, duration: 2)
            }
        ))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }
}
