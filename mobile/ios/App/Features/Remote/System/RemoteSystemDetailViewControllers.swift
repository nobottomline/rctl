import Combine
import RctlRealtime
import UIKit

// MARK: - Package Detail

@MainActor
final class RemoteSystemPackageDetailViewController: RCViewController, UIScrollViewDelegate {
    private let model: RemoteSystemModel
    private let package: DevicePackage
    private var meta: DevicePackageMeta?

    private let topBar = RCTopBar()
    private let scrollView = UIScrollView()
    private let contentView = UIView()
    private let largeTitle: RCLargeTitleView
    private let descriptionLabel = RCLabel(style: .subheadline, color: RCColor.textSecondary, lines: 0)

    private let detailsSection = RCSection(title: "Package")
    private let linksSection = RCSection(title: "Repository")
    private let actionsSection = RCSection(title: "Contents")
    private let filesRow = RCListRow(content: .init(title: "Installed files", detail: "Inspect dpkg file list", glyph: .fileText, tileTone: .neutral, trailing: .chevron))

    private let dangerHeader = RCSectionHeader(title: "Danger zone")
    private let removeButton = RCButton(title: "Remove Package", icon: .trash2, variant: .destructiveSoft, size: .large)
    private let removeFootnote = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)

    private var metaTask: Task<Void, Never>?
    private var removeTask: Task<Void, Never>?

    init(model: RemoteSystemModel, package: DevicePackage) {
        self.model = model
        self.package = package
        self.meta = model.packageMetaCache[package.id]
        let author = DeviceSystemValidation.cleanAuthor(package.author)
        let sub = [package.version, author].filter { !$0.isEmpty }.joined(separator: " · ")
        largeTitle = RCLargeTitleView(title: package.name, subtitle: sub.isEmpty ? package.id : sub)
        super.init(chrome: .stage)
    }

    deinit {
        metaTask?.cancel()
        removeTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        topBar.title = package.name
        topBar.showsBackButton = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }

        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(contentView)
        view.addSubview(scrollView)
        view.addSubview(topBar)

        filesRow.accessibilityIdentifier = "system-package-files"
        filesRow.onTap = { [weak self] in
            guard let self else { return }
            let controller = RemoteSystemPackageFilesViewController(model: self.model, package: self.package)
            self.navigationController?.pushViewController(controller, animated: !RCMotion.reduceMotion)
        }
        actionsSection.setItems([.init(id: "files", view: filesRow)], animated: false)

        removeButton.accessibilityIdentifier = "system-package-remove"
        removeButton.haptic = nil
        removeButton.onTap = { [weak self] in self?.confirmRemove() }

        [largeTitle, descriptionLabel, detailsSection, linksSection, actionsSection, dangerHeader, removeButton, removeFootnote]
            .forEach(contentView.addSubview)

        render()
        if meta == nil {
            metaTask = Task { [weak self] in
                guard let self else { return }
                let loaded = await self.model.loadPackageMeta(id: self.package.id)
                guard !Task.isCancelled, let loaded else { return }
                self.meta = loaded
                self.render()
            }
        }
    }

    private func render() {
        let desc = meta?.description ?? package.description
        descriptionLabel.text = desc
        descriptionLabel.isHidden = desc.isEmpty

        let author = DeviceSystemValidation.cleanAuthor(meta?.author ?? package.author)
        let maintainer = DeviceSystemValidation.cleanAuthor(meta?.maintainer)
        let section = meta?.section ?? package.section
        let version = meta?.version ?? package.version
        let sub = [version, author].filter { !$0.isEmpty }.joined(separator: " · ")
        largeTitle.subtitle = sub.isEmpty ? package.id : sub

        var detailItems: [RCListGroupView.Item] = []
        let idRow = RCKeyValueRow(label: "Identifier", value: package.id, valueIsMonospaced: true, isCopyable: true)
        idRow.onCopy = { _ in RCToast.show("Identifier copied", tone: .success, icon: .copy, duration: 1.8) }
        detailItems.append(.init(id: "id", view: idRow))
        if !version.isEmpty {
            detailItems.append(.init(id: "version", view: RCKeyValueRow(label: "Version", value: version, valueIsMonospaced: true)))
        }
        if !section.isEmpty {
            detailItems.append(.init(id: "section", view: RCKeyValueRow(label: "Section", value: section)))
        }
        let size = RemoteSystemPresentation.formatBytes(package.size)
        if !size.isEmpty {
            detailItems.append(.init(id: "size", view: RCKeyValueRow(label: "Installed size", value: size)))
        }
        if let installed = RemoteSystemPresentation.formatInstallDate(package.installed) {
            detailItems.append(.init(id: "installed", view: RCKeyValueRow(label: "Installed", value: installed)))
        }
        if !package.role.isEmpty {
            detailItems.append(.init(id: "role", view: RCKeyValueRow(label: "Role", value: package.role)))
        }
        if !maintainer.isEmpty && maintainer != author {
            detailItems.append(.init(id: "maintainer", view: RCKeyValueRow(label: "Maintainer", value: maintainer)))
        }
        detailsSection.setItems(detailItems, animated: false)

        let depiction = meta?.safeDepictionURL ?? package.safeDepictionURL
        let homepage = meta?.safeHomepageURL ?? package.safeHomepageURL
        var linkItems: [RCListGroupView.Item] = []
        if let depiction {
            let row = RCListRow(content: .init(
                title: "Depiction",
                detail: RemoteSystemPresentation.hostOf(depiction) ?? depiction.absoluteString,
                glyph: .externalLink,
                tileTone: .neutral,
                trailing: .chevron
            ))
            row.onTap = { UIApplication.shared.open(depiction) }
            linkItems.append(.init(id: "depiction", view: row))
        }
        if let homepage, homepage != depiction {
            let row = RCListRow(content: .init(
                title: "Homepage",
                detail: RemoteSystemPresentation.hostOf(homepage) ?? homepage.absoluteString,
                glyph: .globe,
                tileTone: .neutral,
                trailing: .chevron
            ))
            row.onTap = { UIApplication.shared.open(homepage) }
            linkItems.append(.init(id: "home", view: row))
        }
        linksSection.isHidden = linkItems.isEmpty
        if !linkItems.isEmpty {
            linksSection.setItems(linkItems, animated: false)
        }

        let destructiveAvail = model.availability(of: .systemDestructive)
        removeButton.isEnabled = destructiveAvail.isAvailable
        removeFootnote.text = destructiveAvail.block?.message
            ?? "Runs dpkg -r \(package.id) on \(model.deviceName). Changes take effect after a respring."

        view.setNeedsLayout()
    }

    private func confirmRemove() {
        guard model.availability(of: .systemDestructive).isAvailable else { return }
        RCHaptics.play(.warning)
        RCDialog.present(
            title: "Remove \(package.name)?",
            message: "Runs dpkg -r \(package.id) on \(model.deviceName). This cannot be undone from here and takes effect after a respring.",
            icon: .trash2,
            tone: .danger,
            actions: [
                RCDialogAction("Cancel", style: .cancel),
                RCDialogAction("Remove", style: .destructive) { [weak self] in
                    self?.performRemove()
                },
            ],
            from: self
        )
    }

    private func performRemove() {
        removeButton.isLoading = true
        removeTask?.cancel()
        removeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.removeButton.isLoading = false }
            do {
                let result = try await self.model.removePackage(id: self.package.id)
                guard !Task.isCancelled else { return }
                if result.ok {
                    RCHaptics.play(.success)
                    RCToast.show("Removed \(self.package.name)", message: "Respring to apply changes.", tone: .success, icon: .trash2, duration: 3)
                    self.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
                } else {
                    RCHaptics.play(.warning)
                    let msg = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    RCToast.show("Could not remove \(self.package.name)", message: msg.isEmpty ? "dpkg reported an error." : msg, tone: .error, icon: .circleAlert, duration: 5)
                }
            } catch is CancellationError {
                return
            } catch {
                RCHaptics.play(.warning)
                RCToast.show("Could not remove \(self.package.name)", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 4)
            }
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        let topHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: width, height: topHeight)
        scrollView.frame = view.bounds
        scrollView.contentInset = UIEdgeInsets(top: topHeight, left: 0, bottom: view.safeAreaInsets.bottom + RCSpace.xxl, right: 0)
        scrollView.scrollIndicatorInsets = scrollView.contentInset

        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let x = column.left
        let inner = max(0, width - column.left - column.right)
        let fit = CGSize(width: inner, height: .greatestFiniteMagnitude)
        var y: CGFloat = RCSpace.sm

        let titleH = ceil(largeTitle.sizeThatFits(fit).height)
        largeTitle.frame = CGRect(x: x, y: y, width: inner, height: titleH)
        y += titleH + RCSpace.md

        if !descriptionLabel.isHidden {
            let descH = ceil(descriptionLabel.sizeThatFits(fit).height)
            descriptionLabel.frame = CGRect(x: x, y: y, width: inner, height: descH)
            y += descH + RCSpace.xl
        } else {
            y += RCSpace.sm
        }

        for section in [detailsSection, linksSection, actionsSection] where !section.isHidden {
            let h = ceil(section.sizeThatFits(fit).height)
            section.frame = CGRect(x: x, y: y, width: inner, height: h)
            y += h + RCSpace.xxl
        }

        let dangerH = ceil(dangerHeader.sizeThatFits(fit).height)
        dangerHeader.frame = CGRect(x: x, y: y, width: inner, height: dangerH)
        y += dangerH + RCSpace.sm

        let btnH = ceil(removeButton.sizeThatFits(fit).height)
        removeButton.frame = CGRect(x: x, y: y, width: inner, height: btnH)
        y += btnH + RCSpace.sm

        let noteH = ceil(removeFootnote.sizeThatFits(CGSize(width: max(0, inner - 8), height: .greatestFiniteMagnitude)).height)
        removeFootnote.frame = CGRect(x: x + 4, y: y, width: max(0, inner - 8), height: noteH)
        y += noteH + RCSpace.lg

        contentView.frame = CGRect(x: 0, y: 0, width: width, height: y)
        scrollView.contentSize = CGSize(width: width, height: y)
    }
}

// MARK: - Tweak Detail

@MainActor
final class RemoteSystemTweakDetailViewController: RCViewController, UIScrollViewDelegate {
    private let model: RemoteSystemModel
    private var tweak: DeviceTweak
    private var ownerPackageID: String?
    private var ownerLookupDone = false

    private let topBar = RCTopBar()
    private let scrollView = UIScrollView()
    private let contentView = UIView()
    private let largeTitle: RCLargeTitleView

    private let detailsSection = RCSection(title: "Tweak")
    private let targetsSection = RCSection(title: "Injection filter")
    private let ownerSection = RCSection(title: "Package")
    private let ownerRow = RCListRow(content: .init(title: "Find owning package", detail: "Look up in dpkg file database", glyph: .package, tileTone: .neutral, trailing: .chevron))

    private let toggleButton = RCButton(title: "Disable Tweak", icon: .power, variant: .secondary, size: .large)
    private let toggleFootnote = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)

    private var actionTask: Task<Void, Never>?

    init(model: RemoteSystemModel, tweak: DeviceTweak) {
        self.model = model
        self.tweak = tweak
        largeTitle = RCLargeTitleView(title: tweak.name, subtitle: tweak.enabled ? "Enabled" : "Disabled")
        super.init(chrome: .stage)
    }

    deinit {
        actionTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        topBar.title = tweak.name
        topBar.showsBackButton = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }

        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(contentView)
        view.addSubview(scrollView)
        view.addSubview(topBar)

        ownerRow.accessibilityIdentifier = "system-tweak-owner"
        ownerRow.onTap = { [weak self] in self?.handleOwnerRowTap() }
        ownerSection.setItems([.init(id: "owner", view: ownerRow)], animated: false)

        toggleButton.accessibilityIdentifier = "system-tweak-toggle"
        toggleButton.haptic = nil
        toggleButton.onTap = { [weak self] in self?.confirmToggle() }

        [largeTitle, detailsSection, targetsSection, ownerSection, toggleButton, toggleFootnote]
            .forEach(contentView.addSubview)

        render()
    }

    private func render() {
        let statusText: String
        if !tweak.present {
            statusText = tweak.enabled ? "Enabled · No dylib" : "Disabled · No dylib"
        } else {
            statusText = tweak.enabled ? "Enabled" : "Disabled"
        }
        largeTitle.subtitle = statusText

        let pathRow = RCKeyValueRow(content: .init(
            label: "Path",
            value: tweak.path,
            valueIsMonospaced: true,
            isCopyable: true,
            wrapsValue: true
        ))
        pathRow.onCopy = { _ in RCToast.show("Path copied", tone: .success, icon: .copy, duration: 1.8) }
        var detailItems: [RCListGroupView.Item] = [
            .init(id: "status", view: RCKeyValueRow(label: "State", value: statusText, tone: tweak.enabled ? .success : .secondary)),
            .init(id: "path", view: pathRow),
        ]
        let size = RemoteSystemPresentation.formatBytes(tweak.size)
        if !size.isEmpty {
            detailItems.append(.init(id: "size", view: RCKeyValueRow(label: "Binary size", value: size)))
        }
        detailsSection.setItems(detailItems, animated: false)

        var targetItems: [RCListGroupView.Item] = []
        if !tweak.bundles.isEmpty {
            targetItems.append(.init(
                id: "bundles",
                view: RCKeyValueRow(content: .init(
                    label: "Bundles (\(tweak.bundles.count))",
                    value: tweak.bundles.joined(separator: "\n"),
                    valueIsMonospaced: true,
                    wrapsValue: true
                ))
            ))
        }
        if !tweak.executables.isEmpty {
            targetItems.append(.init(
                id: "execs",
                view: RCKeyValueRow(content: .init(
                    label: "Executables (\(tweak.executables.count))",
                    value: tweak.executables.joined(separator: "\n"),
                    valueIsMonospaced: true,
                    wrapsValue: true
                ))
            ))
        }
        if targetItems.isEmpty {
            targetItems.append(.init(
                id: "global",
                view: RCKeyValueRow(content: .init(
                    label: "Scope",
                    value: "No filter — loads into every process.",
                    wrapsValue: true
                ))
            ))
        }
        targetsSection.setItems(targetItems, animated: false)

        if ownerLookupDone {
            var content = ownerRow.content
            if let owner = ownerPackageID {
                content.title = owner
                content.detail = model.package(id: owner) != nil ? "Open package details" : "Copy package identifier"
                content.trailing = .chevron
            } else {
                content.title = "No owning package"
                content.detail = "Not tracked in dpkg file lists"
                content.trailing = .none
            }
            ownerRow.configure(content, animated: false)
        }

        let destructiveAvail = model.availability(of: .systemDestructive)
        toggleButton.title = tweak.enabled ? "Disable Tweak" : "Enable Tweak"
        toggleButton.variant = tweak.enabled ? .destructiveSoft : .accent
        toggleButton.isEnabled = destructiveAvail.isAvailable
        toggleFootnote.text = destructiveAvail.block?.message
            ?? "Renames the tweak library and plist on \(model.deviceName). Takes effect after a respring."

        view.setNeedsLayout()
    }

    private func confirmToggle() {
        guard model.availability(of: .systemDestructive).isAvailable else { return }
        let verb = tweak.enabled ? "Disable" : "Enable"
        RCHaptics.play(.warning)
        RCDialog.present(
            title: "\(verb) \(tweak.name)?",
            message: "Updates \(tweak.path) on \(model.deviceName). Changes take effect after a respring.",
            icon: .power,
            tone: tweak.enabled ? .danger : .accent,
            actions: [
                RCDialogAction("Cancel", style: .cancel),
                RCDialogAction(verb, style: tweak.enabled ? .destructive : .primary) { [weak self] in
                    self?.performToggle()
                },
            ],
            from: self
        )
    }

    private func performToggle() {
        toggleButton.isLoading = true
        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.toggleButton.isLoading = false }
            do {
                let result = try await self.model.toggleTweak(self.tweak)
                guard !Task.isCancelled else { return }
                let nextEnabled = result.enabled
                let basePath = self.tweak.path.hasSuffix(".disabled")
                    ? String(self.tweak.path.dropLast(".disabled".count))
                    : self.tweak.path
                let nextPath = nextEnabled ? basePath : basePath + ".disabled"
                self.tweak = self.model.tweak(path: nextPath) ?? DeviceTweak(
                    name: self.tweak.name,
                    path: nextPath,
                    bundles: self.tweak.bundles,
                    executables: self.tweak.executables,
                    size: self.tweak.size,
                    present: self.tweak.present,
                    enabled: nextEnabled
                )
                self.render()
                RCHaptics.play(.success)
                self.offerRespringPrompt()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                // Show what the device now reports, not what was asked for.
                if let current = self.model.currentTweak(for: self.tweak) {
                    self.tweak = current
                    self.render()
                }
                RCHaptics.play(.warning)
                RCToast.show("Could not update \(self.tweak.name)", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 4)
            }
        }
    }

    private func offerRespringPrompt() {
        guard model.availability(of: .respring).isAvailable else {
            RCToast.show("\(tweak.name) updated", message: "Respring on the device to apply changes.", tone: .success, icon: .power, duration: 3)
            return
        }
        RCDialog.present(
            title: "Respring to apply changes?",
            message: "\(tweak.name) is now \(tweak.enabled ? "enabled" : "disabled"). SpringBoard must restart on \(model.deviceName) for this to take effect.",
            icon: .rotateCcw,
            tone: .accent,
            actions: [
                RCDialogAction("Later", style: .cancel),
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

    private func handleOwnerRowTap() {
        if ownerLookupDone {
            guard let owner = ownerPackageID else { return }
            if let pkg = model.package(id: owner) {
                let detail = RemoteSystemPackageDetailViewController(model: model, package: pkg)
                navigationController?.pushViewController(detail, animated: !RCMotion.reduceMotion)
            } else {
                UIPasteboard.general.string = owner
                RCToast.show("Identifier copied", tone: .success, icon: .copy, duration: 1.8)
            }
            return
        }

        actionTask?.cancel()
        actionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let owner = try await self.model.lookupOwner(path: self.tweak.path)
                guard !Task.isCancelled else { return }
                self.ownerPackageID = owner
                self.ownerLookupDone = true
                if let owner, self.model.packages == nil {
                    await self.model.loadTabAsync(.packages, force: false)
                    _ = owner
                }
                self.render()
            } catch is CancellationError {
                return
            } catch {
                RCToast.show("Owner lookup failed", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 3)
            }
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        let topHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: width, height: topHeight)
        scrollView.frame = view.bounds
        scrollView.contentInset = UIEdgeInsets(top: topHeight, left: 0, bottom: view.safeAreaInsets.bottom + RCSpace.xxl, right: 0)
        scrollView.scrollIndicatorInsets = scrollView.contentInset

        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let x = column.left
        let inner = max(0, width - column.left - column.right)
        let fit = CGSize(width: inner, height: .greatestFiniteMagnitude)
        var y: CGFloat = RCSpace.sm

        let titleH = ceil(largeTitle.sizeThatFits(fit).height)
        largeTitle.frame = CGRect(x: x, y: y, width: inner, height: titleH)
        y += titleH + RCSpace.xl

        for section in [detailsSection, targetsSection, ownerSection] {
            let h = ceil(section.sizeThatFits(fit).height)
            section.frame = CGRect(x: x, y: y, width: inner, height: h)
            y += h + RCSpace.xxl
        }

        let btnH = ceil(toggleButton.sizeThatFits(fit).height)
        toggleButton.frame = CGRect(x: x, y: y, width: inner, height: btnH)
        y += btnH + RCSpace.sm

        let noteH = ceil(toggleFootnote.sizeThatFits(CGSize(width: max(0, inner - 8), height: .greatestFiniteMagnitude)).height)
        toggleFootnote.frame = CGRect(x: x + 4, y: y, width: max(0, inner - 8), height: noteH)
        y += noteH + RCSpace.lg

        contentView.frame = CGRect(x: 0, y: 0, width: width, height: y)
        scrollView.contentSize = CGSize(width: width, height: y)
    }
}

// MARK: - Dylib Detail

@MainActor
final class RemoteSystemDylibDetailViewController: RCViewController, UIScrollViewDelegate {
    private let model: RemoteSystemModel
    private let dylib: DeviceDylib
    private var ownerPackageID: String?
    private var ownerLookupDone = false

    private let topBar = RCTopBar()
    private let scrollView = UIScrollView()
    private let contentView = UIView()
    private let largeTitle: RCLargeTitleView

    private let detailsSection = RCSection(title: "Dynamic library")
    private let ownerSection = RCSection(title: "Package")
    private let ownerRow = RCListRow(content: .init(title: "Find owning package", detail: "Look up in dpkg file database", glyph: .package, tileTone: .neutral, trailing: .chevron))
    private var lookupTask: Task<Void, Never>?

    init(model: RemoteSystemModel, dylib: DeviceDylib) {
        self.model = model
        self.dylib = dylib
        largeTitle = RCLargeTitleView(title: dylib.name, subtitle: dylib.injected ? "Injected library" : "System library")
        super.init(chrome: .stage)
    }

    deinit {
        lookupTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        topBar.title = dylib.name
        topBar.showsBackButton = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }

        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(contentView)
        view.addSubview(scrollView)
        view.addSubview(topBar)

        let pathRow = RCKeyValueRow(content: .init(
            label: "Path",
            value: dylib.path,
            valueIsMonospaced: true,
            isCopyable: true,
            wrapsValue: true
        ))
        pathRow.onCopy = { _ in RCToast.show("Path copied", tone: .success, icon: .copy, duration: 1.8) }
        var items: [RCListGroupView.Item] = [
            .init(id: "origin", view: RCKeyValueRow(label: "Origin", value: dylib.injected ? "Injected" : "System", tone: dylib.injected ? .accent : .secondary)),
            .init(id: "process", view: RCKeyValueRow(label: "Process", value: model.dylibList?.process ?? "rctld", valueIsMonospaced: true)),
            .init(id: "path", view: pathRow),
        ]
        let size = RemoteSystemPresentation.formatBytes(dylib.size)
        if !size.isEmpty {
            items.append(.init(id: "size", view: RCKeyValueRow(label: "File size", value: size)))
        }
        detailsSection.setItems(items, animated: false)

        ownerRow.accessibilityIdentifier = "system-dylib-owner"
        ownerRow.onTap = { [weak self] in self?.handleOwnerTap() }
        ownerSection.setItems([.init(id: "owner", view: ownerRow)], animated: false)

        [largeTitle, detailsSection, ownerSection].forEach(contentView.addSubview)
    }

    private func handleOwnerTap() {
        if ownerLookupDone {
            guard let owner = ownerPackageID else { return }
            if let pkg = model.package(id: owner) {
                let detail = RemoteSystemPackageDetailViewController(model: model, package: pkg)
                navigationController?.pushViewController(detail, animated: !RCMotion.reduceMotion)
            } else {
                UIPasteboard.general.string = owner
                RCToast.show("Identifier copied", tone: .success, icon: .copy, duration: 1.8)
            }
            return
        }
        lookupTask?.cancel()
        lookupTask = Task { [weak self] in
            guard let self else { return }
            do {
                let owner = try await self.model.lookupOwner(path: self.dylib.path)
                guard !Task.isCancelled else { return }
                self.ownerPackageID = owner
                self.ownerLookupDone = true
                if owner != nil, self.model.packages == nil {
                    await self.model.loadTabAsync(.packages, force: false)
                }
                var content = self.ownerRow.content
                if let owner {
                    content.title = owner
                    content.detail = self.model.package(id: owner) != nil ? "Open package details" : "Copy package identifier"
                    content.trailing = .chevron
                } else {
                    content.title = "No owning package"
                    content.detail = "Not tracked in dpkg file lists"
                    content.trailing = .none
                }
                self.ownerRow.configure(content, animated: false)
            } catch is CancellationError {
                return
            } catch {
                RCToast.show("Owner lookup failed", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 3)
            }
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        let topHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: width, height: topHeight)
        scrollView.frame = view.bounds
        scrollView.contentInset = UIEdgeInsets(top: topHeight, left: 0, bottom: view.safeAreaInsets.bottom + RCSpace.xxl, right: 0)
        scrollView.scrollIndicatorInsets = scrollView.contentInset

        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let x = column.left
        let inner = max(0, width - column.left - column.right)
        let fit = CGSize(width: inner, height: .greatestFiniteMagnitude)
        var y: CGFloat = RCSpace.sm

        let titleH = ceil(largeTitle.sizeThatFits(fit).height)
        largeTitle.frame = CGRect(x: x, y: y, width: inner, height: titleH)
        y += titleH + RCSpace.xl

        for section in [detailsSection, ownerSection] {
            let h = ceil(section.sizeThatFits(fit).height)
            section.frame = CGRect(x: x, y: y, width: inner, height: h)
            y += h + RCSpace.xxl
        }

        contentView.frame = CGRect(x: 0, y: 0, width: width, height: y)
        scrollView.contentSize = CGSize(width: width, height: y)
    }
}

// MARK: - Package Files List

private struct PackageFileItem: Identifiable, Hashable, Sendable {
    var id: String { path }
    let path: String
}

@MainActor
final class RemoteSystemPackageFilesViewController: RCViewController, UIScrollViewDelegate {
    private let model: RemoteSystemModel
    private let package: DevicePackage

    private let topBar = RCTopBar()
    private let searchField = RCSearchField(placeholder: "Filter files")
    private let list = RCCollectionList<PackageFileItem> { item in
        let name = (item.path as NSString).lastPathComponent
        return RCListRow.Content(
            title: name.isEmpty ? item.path : name,
            detail: item.path,
            detailIsMonospaced: true,
            glyph: .fileText,
            tileTone: .neutral,
            trailing: .none
        )
    }

    private var allFiles: [PackageFileItem]?
    private var loadError: String?
    private var query = ""
    private var loadTask: Task<Void, Never>?

    init(model: RemoteSystemModel, package: DevicePackage) {
        self.model = model
        self.package = package
        super.init(chrome: .stage)
    }

    deinit {
        loadTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        topBar.title = "Installed files"
        topBar.showsBackButton = true
        topBar.showsTitleAtRest = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }

        searchField.textField.accessibilityIdentifier = "system-files-search"
        searchField.onChange = { [weak self] text in
            guard let self else { return }
            self.query = text
            self.render()
        }

        list.scrollDelegate = self
        list.onSelect = { item in
            UIPasteboard.general.string = item.path
            RCHaptics.play(.success)
            RCToast.show("Path copied", message: item.path, tone: .success, icon: .copy, duration: 2)
        }

        [list, searchField, topBar].forEach(view.addSubview)
        load()
    }

    private func load() {
        loadError = nil
        allFiles = nil
        render()
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let paths = try await self.model.loadPackageFiles(id: self.package.id)
                guard !Task.isCancelled else { return }
                self.allFiles = paths.map(PackageFileItem.init(path:))
                self.topBar.title = "Files (\(paths.count))"
                self.render()
            } catch is CancellationError {
                return
            } catch {
                self.loadError = error.localizedDescription
                self.render()
            }
        }
    }

    private func render() {
        guard let allFiles else {
            if let loadError {
                let retry = RCButton(title: "Try Again", icon: .refreshCw, variant: .secondary, size: .medium)
                retry.onTap = { [weak self] in self?.load() }
                list.setEmptyState(icon: .circleAlert, title: "Could not load files", message: loadError, actions: [retry])
                list.apply(items: [], animated: false)
            } else {
                list.showSkeleton(rows: 8, animated: false)
            }
            return
        }

        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = needle.isEmpty ? allFiles : allFiles.filter { $0.path.lowercased().contains(needle) }
        if filtered.isEmpty {
            list.setEmptyState(
                icon: needle.isEmpty ? .fileText : .search,
                title: needle.isEmpty ? "No files listed" : "No matching files",
                message: needle.isEmpty
                    ? "dpkg did not report any installed files for \(package.id)."
                    : "No file path matched \"\(query.trimmingCharacters(in: .whitespacesAndNewlines))\"."
            )
        }
        list.apply(items: filtered, animated: true)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        topBar.track(scrollView)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        let topHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: width, height: topHeight)

        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let inner = max(0, width - column.left - column.right)
        let searchH = ceil(searchField.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        searchField.frame = CGRect(x: column.left, y: topHeight + RCSpace.sm, width: inner, height: searchH)

        let listTop = searchField.frame.maxY + RCSpace.sm
        list.frame = CGRect(x: 0, y: listTop, width: width, height: max(0, view.bounds.height - listTop))
        list.collectionView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: view.safeAreaInsets.bottom + RCSpace.xl, right: 0)
    }
}

// MARK: - Path Owner Lookup Sheet

@MainActor
final class RemoteSystemOwnerLookupSheet: UIViewController, RCSheetScrollable {
    private let model: RemoteSystemModel
    private let onOpenPackage: (DevicePackage) -> Void

    private let scrollView = UIScrollView()
    private let content = UIView()
    private let titleLabel = RCLabel("Find owning package", style: .title2)
    private let subtitleLabel = RCLabel("Check which installed dpkg package owns a file on the device.", style: .subheadline, color: RCColor.textSecondary, lines: 0)
    private let closeButton = RCIconButton(icon: .x, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "Close")
    private let pathField = RCTextField(label: "Device file path", placeholder: "/usr/libexec/rctld")
    private let lookupButton = RCButton(title: "Look Up", icon: .search, variant: .accent, size: .large)
    private let resultCallout = RCCallout(text: "", icon: .package, tone: .neutral)
    private var lookupTask: Task<Void, Never>?

    var sheetScrollView: UIScrollView? { scrollView }

    init(model: RemoteSystemModel, onOpenPackage: @escaping (DevicePackage) -> Void) {
        self.model = model
        self.onOpenPackage = onOpenPackage
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        lookupTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(content)
        view.addSubview(scrollView)

        titleLabel.accessibilityTraits = .header
        closeButton.onTap = { [weak self] in
            self?.lookupTask?.cancel()
            self?.view.endEditing(true)
            if let self { RCSheet.dismiss(self) }
        }

        pathField.isMonospaced = true
        pathField.textField.autocorrectionType = .no
        pathField.textField.autocapitalizationType = .none
        pathField.textField.returnKeyType = .search
        pathField.textField.accessibilityIdentifier = "system-owner-path-field"
        pathField.onReturn = { [weak self] in
            self?.runLookup()
            return true
        }

        lookupButton.accessibilityIdentifier = "system-owner-submit"
        lookupButton.onTap = { [weak self] in self?.runLookup() }

        resultCallout.isHidden = true
        resultCallout.accessibilityIdentifier = "system-owner-result"

        [titleLabel, subtitleLabel, closeButton, pathField, lookupButton, resultCallout].forEach(content.addSubview)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        lookupTask?.cancel()
        lookupTask = nil
    }

    private func runLookup() {
        guard !lookupButton.isLoading else { return }
        let raw = pathField.text
        do {
            _ = try DeviceSystemValidation.validateDevicePath(raw)
        } catch {
            resultCallout.tone = .danger
            resultCallout.icon = .circleAlert
            resultCallout.text = error.localizedDescription
            resultCallout.setAction(title: nil, handler: nil)
            resultCallout.isHidden = false
            view.setNeedsLayout()
            view.layoutIfNeeded()
            resultCallout.shake()
            return
        }

        view.endEditing(true)
        lookupButton.isLoading = true
        lookupTask?.cancel()
        lookupTask = Task { [weak self] in
            guard let self else { return }
            defer { self.lookupButton.isLoading = false }
            do {
                let owner = try await self.model.lookupOwner(path: raw)
                guard !Task.isCancelled else { return }
                if let owner {
                    if self.model.packages == nil {
                        await self.model.loadTabAsync(.packages, force: false)
                    }
                    self.resultCallout.tone = .success
                    self.resultCallout.icon = .package
                    self.resultCallout.text = "Owned by \(owner)"
                    if let pkg = self.model.package(id: owner) {
                        self.resultCallout.setAction(title: "Open") { [weak self] in
                            guard let self else { return }
                            let open = self.onOpenPackage
                            RCSheet.dismiss(self)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                                MainActor.assumeIsolated { open(pkg) }
                            }
                        }
                    } else {
                        self.resultCallout.setAction(title: "Copy") {
                            UIPasteboard.general.string = owner
                            RCToast.show("Identifier copied", tone: .success, icon: .copy, duration: 1.8)
                        }
                    }
                } else {
                    self.resultCallout.tone = .neutral
                    self.resultCallout.icon = .info
                    self.resultCallout.text = "No installed package owns this path."
                    self.resultCallout.setAction(title: nil, handler: nil)
                }
                self.resultCallout.isHidden = false
                self.view.setNeedsLayout()
            } catch is CancellationError {
                return
            } catch {
                self.resultCallout.tone = .danger
                self.resultCallout.icon = .circleAlert
                self.resultCallout.text = error.localizedDescription
                self.resultCallout.setAction(title: nil, handler: nil)
                self.resultCallout.isHidden = false
                self.view.setNeedsLayout()
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let width = view.bounds.width
        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxFormWidth)
        let x = column.left
        let inner = max(0, width - column.left - column.right)
        var y: CGFloat = 24

        let titleH = ceil(titleLabel.sizeThatFits(CGSize(width: max(0, inner - 44), height: .greatestFiniteMagnitude)).height)
        closeButton.frame = CGRect(x: x + inner - 36, y: y - 2, width: 36, height: 36)
        titleLabel.frame = CGRect(x: x, y: y, width: max(0, inner - 44), height: titleH)
        y += titleH + 4

        let subH = ceil(subtitleLabel.sizeThatFits(CGSize(width: max(0, inner - 44), height: .greatestFiniteMagnitude)).height)
        subtitleLabel.frame = CGRect(x: x, y: y, width: max(0, inner - 44), height: subH)
        y += subH + 16

        let fieldH = ceil(pathField.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        pathField.frame = CGRect(x: x, y: y, width: inner, height: fieldH)
        y += fieldH + 14

        let btnH = ceil(lookupButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        lookupButton.frame = CGRect(x: x, y: y, width: inner, height: btnH)
        y += btnH + 14

        if !resultCallout.isHidden {
            let resH = ceil(resultCallout.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            resultCallout.frame = CGRect(x: x, y: y, width: inner, height: resH)
            y += resH + 14
        }

        y += 8
        content.frame = CGRect(x: 0, y: 0, width: width, height: y)
        scrollView.contentSize = CGSize(width: width, height: y + view.safeAreaInsets.bottom)
        let preferred = CGSize(width: width, height: y)
        if abs(preferredContentSize.height - preferred.height) > 0.5 {
            preferredContentSize = preferred
            RCSheet.contentSizeDidChange(for: self)
        }
    }
}
