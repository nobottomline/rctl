import Combine
import RctlRealtime
import UIKit

/// Native Console workspace: device info + brightness, on-demand diagnostics,
/// applications + open URL, text + JSON script, notifications + effects, and
/// confirmed respring. Each control follows its own capability, so a relay
/// grant with `screen.view` alone still shows device information.
@MainActor
final class RemoteConsoleViewController: RCViewController, UIScrollViewDelegate {
    private let model: RemoteConsoleModel
    private lazy var renderer = RenderScheduler { [weak self] in self?.render() }

    private let topBar = RCTopBar()
    private let refreshButton = RCIconButton(icon: .refreshCw, variant: .plain, diameter: 40, accessibilityLabel: "Refresh")
    private let scrollView = UIScrollView()
    private let contentView = UIView()
    private let largeTitle: RCLargeTitleView
    private var refreshControl: RCRefreshControl?

    // Device
    private let deviceSection = RCSection(title: "Device")
    private let brightnessRow = RemoteConsoleBrightnessRow()
    private let deviceRetryRow = RCListRow(content: .init(title: "Retry loading device info", glyph: .refreshCw, tileTone: .neutral, trailing: .none))
    private let identitySection = RCSection(title: "Identifiers")
    private var renderedDeviceInfo: DeviceInfo?
    private var renderedVolume: Double?
    private var renderedDeviceFailure: String?
    private var renderedDeviceLoading = false

    // Diagnostics
    private let diagnosticsRunButton = RCButton(title: "Run", variant: .secondary, size: .small)
    private let diagnosticsSection = RCSection(title: "Diagnostics")
    private var diagnosticCategorySections: [RCSection] = []
    private var renderedDiagnostics: RemoteConsoleLoadState<DeviceDiagnostics>?

    // Applications
    private let appsSection = RCSection(title: "Applications")
    private let browseAppsRow = RCListRow(content: .init(title: "Installed apps", detail: "Search and launch", glyph: .appWindow, tileTone: .accent, trailing: .chevron))
    private let openURLRow = RCListRow(content: .init(title: "Open URL", detail: "Open a web or app link on the device", glyph: .externalLink, tileTone: .neutral, trailing: .chevron))

    // Text & Automation
    private let inputSection = RCSection(title: "Text and automation")
    private let typeTextRow = RCListRow(content: .init(title: "Type text", detail: "Into the currently focused field", glyph: .type, tileTone: .neutral, trailing: .chevron))
    private let scriptRow = RCListRow(content: .init(title: "Run script", detail: "Execute a JSON action sequence", glyph: .fileCode, tileTone: .neutral, trailing: .chevron))

    // Notify & Effects
    private let notifySection = RCSection(title: "Notify and effects")
    private let alertRow = RCListRow(content: .init(title: "Alert", detail: "Title and message dialog", glyph: .messageSquare, tileTone: .neutral, trailing: .chevron))
    private let toastRow = RCListRow(content: .init(title: "Toast", detail: "Short status banner", glyph: .bell, tileTone: .neutral, trailing: .chevron))
    private let bannerRow = RCListRow(content: .init(title: "Banner", detail: "Full-screen text overlay", glyph: .megaphone, tileTone: .neutral, trailing: .chevron))
    private let speakRow = RCListRow(content: .init(title: "Speak", detail: "Read text aloud on the device", glyph: .volume2, tileTone: .neutral, trailing: .chevron))
    private let effectsRow = RemoteConsoleEffectsRow()

    // Danger zone
    private let dangerHeader = RCSectionHeader(title: "Danger zone")
    private let respringButton = RCButton(title: "Respring Device", icon: .rotateCcw, variant: .destructiveSoft, size: .large)
    private let respringFootnote = RCLabel(style: .footnote, color: RCColor.textTertiary, lines: 0)

    private var actionTasks: [UUID: Task<Void, Never>] = [:]

    init(model: RemoteConsoleModel) {
        self.model = model
        largeTitle = RCLargeTitleView(title: "Console", subtitle: model.deviceName)
        super.init(chrome: .stage)
    }

    deinit {
        actionTasks.values.forEach { $0.cancel() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureTopBar()
        configureScrollView()
        configureSections()
        renderer.observe(model)
        renderer.renderNow()
        model.loadInitial()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || isBeingDismissed {
            actionTasks.values.forEach { $0.cancel() }
            actionTasks.removeAll()
            model.stop()
        }
    }

    // MARK: - Setup

    private func configureTopBar() {
        topBar.title = "Console"
        topBar.showsBackButton = true
        topBar.contentColumnWidth = RCLayout.maxContentWidth
        topBar.onBack = { [weak self] in
            self?.navigationController?.popViewController(animated: !RCMotion.reduceMotion)
        }
        refreshButton.accessibilityIdentifier = "console-refresh"
        refreshButton.onTap = { [weak self] in
            guard let self else { return }
            self.runTracked { await self.model.refreshAll() }
        }
        topBar.trailingViews = [refreshButton]
    }

    private func configureScrollView() {
        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(contentView)
        view.addSubview(scrollView)
        view.addSubview(topBar)

        refreshControl = RCRefreshControl(scrollView: scrollView) { [weak self] in
            await self?.model.refreshAll()
        }
    }

    private func configureSections() {
        contentView.addSubview(largeTitle)

        // Device
        deviceSection.onHeightChange = { [weak self] _ in self?.view.setNeedsLayout() }
        brightnessRow.onChange = { [weak self] value in self?.model.setBrightness(value) }
        deviceRetryRow.onTap = { [weak self] in self?.model.refreshDeviceInfo() }
        identitySection.isHidden = true
        identitySection.onHeightChange = { [weak self] _ in self?.view.setNeedsLayout() }

        // Diagnostics
        diagnosticsRunButton.accessibilityIdentifier = "console-diagnostics-run"
        diagnosticsRunButton.onTap = { [weak self] in self?.model.runDiagnostics() }
        diagnosticsSection.accessoryView = diagnosticsRunButton
        diagnosticsSection.onHeightChange = { [weak self] _ in self?.view.setNeedsLayout() }

        // Applications
        browseAppsRow.accessibilityIdentifier = "console-browse-apps"
        browseAppsRow.onTap = { [weak self] in self?.openAppsList() }
        openURLRow.accessibilityIdentifier = "console-open-url"
        openURLRow.onTap = { [weak self] in self?.presentOpenURLSheet() }
        appsSection.setItems([
            .init(id: "apps", view: browseAppsRow),
            .init(id: "url", view: openURLRow),
        ], animated: false)
        appsSection.onHeightChange = { [weak self] _ in self?.view.setNeedsLayout() }

        // Text & automation
        typeTextRow.accessibilityIdentifier = "console-type-text"
        typeTextRow.onTap = { [weak self] in self?.presentTypeTextSheet() }
        scriptRow.accessibilityIdentifier = "console-run-script"
        scriptRow.onTap = { [weak self] in self?.presentScriptSheet() }
        inputSection.setItems([
            .init(id: "type", view: typeTextRow),
            .init(id: "script", view: scriptRow),
        ], animated: false)
        inputSection.onHeightChange = { [weak self] _ in self?.view.setNeedsLayout() }

        // Notify & effects
        alertRow.accessibilityIdentifier = "console-alert"
        alertRow.onTap = { [weak self] in self?.presentAlertSheet() }
        toastRow.accessibilityIdentifier = "console-toast"
        toastRow.onTap = { [weak self] in self?.presentToastSheet() }
        bannerRow.accessibilityIdentifier = "console-banner"
        bannerRow.onTap = { [weak self] in self?.presentBannerSheet() }
        speakRow.accessibilityIdentifier = "console-speak"
        speakRow.onTap = { [weak self] in self?.presentSpeakSheet() }
        effectsRow.onSound = { [weak self] in self?.triggerSound() }
        effectsRow.onFlash = { [weak self] in self?.triggerFlash() }
        effectsRow.onSpook = { [weak self] in self?.presentSpookSheet() }
        notifySection.setItems([
            .init(id: "alert", view: alertRow),
            .init(id: "toast", view: toastRow),
            .init(id: "banner", view: bannerRow),
            .init(id: "speak", view: speakRow),
            .init(id: "effects", view: effectsRow),
        ], animated: false)
        notifySection.onHeightChange = { [weak self] _ in self?.view.setNeedsLayout() }

        // Danger zone
        respringButton.accessibilityIdentifier = "console-respring"
        respringButton.haptic = nil
        respringButton.onTap = { [weak self] in self?.confirmRespring() }

        [
            deviceSection, identitySection, diagnosticsSection, appsSection,
            inputSection, notifySection, dangerHeader, respringButton, respringFootnote,
        ].forEach(contentView.addSubview)
    }

    // MARK: - Render

    private func render() {
        let consoleAvailable = model.availability(of: .console).isAvailable
        let infoAvailable = model.availability(of: .deviceInfo).isAvailable
        let brightnessAvailable = model.availability(of: .brightness).isAvailable
        let automationAvailable = model.availability(of: .automation).isAvailable
        let respringAvail = model.availability(of: .respring)

        refreshButton.isEnabled = (infoAvailable || consoleAvailable) && !model.isRefreshing
        diagnosticsRunButton.isEnabled = infoAvailable && !model.diagnostics.isLoading
        brightnessRow.setEnabled(brightnessAvailable)
        brightnessRow.setValue(model.brightness)

        browseAppsRow.isEnabled = consoleAvailable
        openURLRow.isEnabled = consoleAvailable
        typeTextRow.isEnabled = consoleAvailable
        scriptRow.isEnabled = automationAvailable
        alertRow.isEnabled = consoleAvailable
        toastRow.isEnabled = consoleAvailable
        bannerRow.isEnabled = consoleAvailable
        speakRow.isEnabled = consoleAvailable
        effectsRow.setEnabled(consoleAvailable)

        // Apps count badge
        var browseContent = browseAppsRow.content
        browseContent.appearsEnabled = consoleAvailable
        if let list = model.apps.value {
            browseContent.trailing = .captionAndChevron("\(list.count)")
        } else if model.apps.isLoading {
            browseContent.trailing = .captionAndChevron("…")
        } else {
            browseContent.trailing = .chevron
        }
        browseAppsRow.configure(browseContent, animated: false)

        var scriptContent = scriptRow.content
        scriptContent.appearsEnabled = automationAvailable
        // Scripts never travel over the relay; say so where the row is.
        scriptContent.detail = model.availability(of: .automation).block?.shortLabel ?? "Execute a JSON action sequence"
        scriptRow.configure(scriptContent, animated: false)

        respringButton.isEnabled = respringAvail.isAvailable
        if let block = respringAvail.block {
            respringFootnote.text = block.message
            respringFootnote.isHidden = false
        } else {
            respringFootnote.text = "Restarts SpringBoard. The remote connection interrupts briefly."
            respringFootnote.isHidden = false
        }

        renderDeviceInfo()
        renderDiagnostics()
        view.setNeedsLayout()
    }

    private func renderDeviceInfo() {
        switch model.deviceInfo {
        case .idle, .loading:
            guard !renderedDeviceLoading || renderedDeviceInfo != nil || renderedDeviceFailure != nil else { return }
            renderedDeviceLoading = true
            renderedDeviceInfo = nil
            renderedDeviceFailure = nil
            deviceSection.showPlaceholder(rows: 5, animated: false)
            identitySection.isHidden = true
        case let .failed(message):
            guard renderedDeviceFailure != message else { return }
            renderedDeviceLoading = false
            renderedDeviceInfo = nil
            renderedDeviceFailure = message
            var retryContent = deviceRetryRow.content
            retryContent.detail = message
            deviceRetryRow.configure(retryContent, animated: false)
            deviceSection.setItems([
                .init(id: "retry", view: deviceRetryRow),
                .init(id: "brightness", view: brightnessRow),
            ], animated: false)
            identitySection.isHidden = true
        case let .loaded(info):
            guard renderedDeviceInfo != info || renderedVolume != model.volume else { return }
            renderedDeviceLoading = false
            renderedDeviceFailure = nil
            renderedDeviceInfo = info
            renderedVolume = model.volume

            var items: [RCListGroupView.Item] = []
            func appendFact(_ id: String, label: String, value: String?, mono: Bool = false) {
                guard let value, !value.isEmpty else { return }
                let row = RCKeyValueRow(label: label, value: value, valueIsMonospaced: mono)
                items.append(.init(id: id, view: row))
            }

            appendFact("name", label: "Name", value: info.name)
            appendFact("model", label: "Model", value: info.model)
            appendFact("modelID", label: "Model ID", value: info.modelID, mono: true)
            if let ios = info.ios {
                let version = info.build.map { "\(ios) (\($0))" } ?? ios
                appendFact("ios", label: "iOS", value: version)
            }
            if let battery = info.battery {
                let text = info.batteryState.map { "\(battery) · \($0)" } ?? battery
                appendFact("battery", label: "Battery", value: text)
            }
            appendFact("storage", label: "Storage", value: info.storage)
            appendFact("memory", label: "Memory", value: info.memory)
            appendFact("cpu", label: "CPU", value: info.cpu)
            if let volume = model.volume {
                appendFact("volume", label: "Volume", value: "\(Int((volume * 100).rounded()))%")
            }
            appendFact("uptime", label: "Uptime", value: info.uptime)
            items.append(.init(id: "brightness", view: brightnessRow))
            deviceSection.setItems(items, animated: false)

            var idItems: [RCListGroupView.Item] = []
            for (id, label, value) in [("udid", "UDID", info.udid), ("serial", "Serial", info.serial), ("imei", "IMEI", info.imei)] {
                guard let value, !value.isEmpty else { continue }
                let row = RCKeyValueRow(label: label, value: value, valueIsMonospaced: true, isCopyable: true)
                row.onCopy = { _ in
                    RCToast.show("\(label) copied", tone: .success, icon: .copy, duration: 1.8)
                }
                idItems.append(.init(id: id, view: row))
            }
            identitySection.isHidden = idItems.isEmpty
            if !idItems.isEmpty {
                identitySection.setItems(idItems, animated: false)
            }
        }
    }

    private func renderDiagnostics() {
        guard renderedDiagnostics != model.diagnostics else { return }
        renderedDiagnostics = model.diagnostics

        diagnosticCategorySections.forEach { $0.removeFromSuperview() }
        diagnosticCategorySections.removeAll()

        switch model.diagnostics {
        case .idle:
            diagnosticsRunButton.title = "Run"
            diagnosticsRunButton.isLoading = false
            diagnosticsSection.isHidden = false
            let hint = RemoteConsoleNoteRow(text: "Jailbreak, performance, storage and network status, gathered on demand.")
            diagnosticsSection.setItems([.init(id: "idle", view: hint)], animated: false)
        case .loading:
            diagnosticsRunButton.title = "Refresh"
            diagnosticsRunButton.isLoading = true
            diagnosticsSection.isHidden = false
            diagnosticsSection.showPlaceholder(rows: 4, animated: false)
        case let .failed(message):
            diagnosticsRunButton.title = "Retry"
            diagnosticsRunButton.isLoading = false
            diagnosticsSection.isHidden = false
            let note = RemoteConsoleNoteRow(text: "Could not read diagnostics. \(message)", isError: true)
            diagnosticsSection.setItems([.init(id: "err", view: note)], animated: false)
        case let .loaded(result):
            diagnosticsRunButton.title = "Refresh"
            diagnosticsRunButton.isLoading = false
            if result.categories.isEmpty {
                diagnosticsSection.isHidden = false
                let note = RemoteConsoleNoteRow(text: "The device reported no diagnostic categories.")
                diagnosticsSection.setItems([.init(id: "empty", view: note)], animated: false)
            } else {
                // First category stays inside `diagnosticsSection` so the header Refresh button stays anchored.
                let first = result.categories[0]
                diagnosticsSection.isHidden = false
                diagnosticsSection.subtitle = first.title
                diagnosticsSection.setItems(Self.diagnosticRows(for: first), animated: false)
                for category in result.categories.dropFirst() {
                    let section = RCSection(title: category.title)
                    section.setItems(Self.diagnosticRows(for: category), animated: false)
                    section.onHeightChange = { [weak self] _ in self?.view.setNeedsLayout() }
                    contentView.addSubview(section)
                    diagnosticCategorySections.append(section)
                }
            }
        }
    }

    private static func diagnosticRows(for category: DeviceDiagnostics.Category) -> [RCListGroupView.Item] {
        category.fields.map { field in
            let row = RCKeyValueRow(label: field.label, value: field.value, valueIsMonospaced: true, isCopyable: true)
            row.onCopy = { _ in
                RCToast.show("\(field.label) copied", tone: .success, icon: .copy, duration: 1.8)
            }
            return RCListGroupView.Item(id: field.id, view: row)
        }
    }

    // MARK: - Actions

    private func runTracked(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        let task = Task { [weak self] in
            await work()
            self?.actionTasks.removeValue(forKey: id)
        }
        actionTasks[id] = task
    }

    private func openAppsList() {
        let controller = RemoteConsoleAppsViewController(model: model)
        navigationController?.pushViewController(controller, animated: !RCMotion.reduceMotion)
    }

    private func presentOpenURLSheet() {
        let sheet = RemoteConsolePromptSheet(config: .init(
            title: "Open URL",
            subtitle: "Opens a web address or app link on \(model.deviceName).",
            fields: [
                .init(
                    label: "URL",
                    placeholder: "https://example.com",
                    isMonospaced: true,
                    keyboardType: .URL,
                    autocapitalization: .none,
                    autocorrection: .no,
                    accessibilityIdentifier: "console-open-url-field"
                ),
            ],
            submitTitle: "Open",
            submitIcon: .externalLink,
            validate: { values in
                do {
                    _ = try DeviceConsoleValidation.validateOpenURL(values[0])
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            onSubmit: { [weak self] values, _ in
                guard let self else { return }
                try await self.model.openURL(values[0])
                RCToast.show("Opened URL on device", tone: .success, icon: .externalLink, duration: 2)
            }
        ))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    private func presentTypeTextSheet() {
        let sheet = RemoteConsolePromptSheet(config: .init(
            title: "Type text",
            subtitle: "Types ASCII characters into the focused field on \(model.deviceName).",
            fields: [
                .init(
                    label: "Text",
                    placeholder: "Text to type",
                    autocapitalization: .none,
                    autocorrection: .no,
                    accessibilityIdentifier: "console-type-text-field"
                ),
            ],
            submitTitle: "Type",
            submitIcon: .type,
            validate: { values in
                values[0].isEmpty ? "Enter text to type." : nil
            },
            onSubmit: { [weak self] values, _ in
                guard let self else { return }
                try await self.model.typeText(values[0])
                RCToast.show("Sent text to device", tone: .success, icon: .type, duration: 2)
            }
        ))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    private func presentScriptSheet() {
        let sheet = RemoteConsoleScriptSheet { [weak self] json in
            guard let self else { return }
            try await self.model.runScript(json)
            RCToast.show("Script sent to device", tone: .success, icon: .fileCode, duration: 2)
        }
        RCSheet.present(sheet, from: self, detents: [.fitting, .large])
    }

    private func presentAlertSheet() {
        let sheet = RemoteConsolePromptSheet(config: .init(
            title: "Show alert",
            subtitle: "Displays a native alert dialog on \(model.deviceName).",
            fields: [
                .init(label: "Title", placeholder: "Optional title", accessibilityIdentifier: "console-alert-title-field"),
                .init(label: "Message", placeholder: "Alert message", accessibilityIdentifier: "console-alert-message-field"),
            ],
            submitTitle: "Show Alert",
            submitIcon: .messageSquare,
            validate: { values in
                let hasTitle = !values[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let hasMessage = !values[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return (hasTitle || hasMessage) ? nil : "Enter a title or a message."
            },
            onSubmit: { [weak self] values, _ in
                guard let self else { return }
                try await self.model.showAlert(title: values[0], message: values[1])
                RCToast.show("Alert shown on device", tone: .success, icon: .messageSquare, duration: 2)
            }
        ))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    private func presentToastSheet() {
        let sheet = RemoteConsolePromptSheet(config: .init(
            title: "Show toast",
            subtitle: "Shows a brief notification pill on \(model.deviceName).",
            fields: [
                .init(label: "Message", placeholder: "Toast message", accessibilityIdentifier: "console-toast-field"),
            ],
            submitTitle: "Show Toast",
            submitIcon: .bell,
            validate: { values in
                values[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a message." : nil
            },
            onSubmit: { [weak self] values, _ in
                guard let self else { return }
                try await self.model.showToast(values[0])
                RCToast.show("Toast shown on device", tone: .success, icon: .bell, duration: 2)
            }
        ))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    private func presentBannerSheet() {
        let durations: [Double] = [2, 4, 8]
        let sheet = RemoteConsolePromptSheet(config: .init(
            title: "Show banner",
            subtitle: "Displays large full-screen text on \(model.deviceName).",
            fields: [
                .init(label: "Banner text", placeholder: "Message to display", accessibilityIdentifier: "console-banner-field"),
            ],
            segmented: .init(label: "Duration", titles: ["2 s", "4 s", "8 s"], initialIndex: 1),
            submitTitle: "Show Banner",
            submitIcon: .megaphone,
            validate: { values in
                values[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter banner text." : nil
            },
            onSubmit: { [weak self] values, segIndex in
                guard let self else { return }
                let secs = durations.indices.contains(segIndex) ? durations[segIndex] : 4
                try await self.model.showBanner(values[0], seconds: secs)
                RCToast.show("Banner shown on device", tone: .success, icon: .megaphone, duration: 2)
            }
        ))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    private func presentSpeakSheet() {
        let sheet = RemoteConsolePromptSheet(config: .init(
            title: "Speak text",
            subtitle: "Uses speech synthesis on \(model.deviceName).",
            fields: [
                .init(label: "Text to speak", placeholder: "Hello from rctl", accessibilityIdentifier: "console-speak-field"),
            ],
            segmented: .init(label: "Voice", titles: ["Normal", "Low / slow"], initialIndex: 0),
            submitTitle: "Speak",
            submitIcon: .volume2,
            validate: { values in
                values[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter text to speak." : nil
            },
            onSubmit: { [weak self] values, segIndex in
                guard let self else { return }
                try await self.model.speak(values[0], creepy: segIndex == 1)
                RCToast.show("Speaking on device", tone: .success, icon: .volume2, duration: 2)
            }
        ))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    private func presentSpookSheet() {
        let sheet = RemoteConsolePromptSheet(config: .init(
            title: "Spook combo",
            subtitle: "Combines full-screen banner, red screen flash, and low voice.",
            fields: [
                .init(label: "Text", placeholder: "I SEE YOU", initialText: "I SEE YOU", accessibilityIdentifier: "console-spook-field"),
            ],
            submitTitle: "Run Effect",
            submitIcon: .zap,
            onSubmit: { [weak self] values, _ in
                guard let self else { return }
                try await self.model.spook(values[0])
                RCToast.show("Effect triggered", tone: .info, icon: .zap, duration: 2)
            }
        ))
        RCSheet.present(sheet, from: self, detents: [.fitting])
    }

    private func triggerSound() {
        runTracked { [weak self] in
            guard let self else { return }
            do {
                try await self.model.playSound(id: 1304)
                RCHaptics.play(.success)
                RCToast.show("Played alert sound", tone: .success, icon: .volume2, duration: 1.8)
            } catch is CancellationError {
                return
            } catch {
                RCHaptics.play(.warning)
                RCToast.show("Sound failed", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 3)
            }
        }
    }

    private func triggerFlash() {
        runTracked { [weak self] in
            guard let self else { return }
            do {
                try await self.model.flashScreen(times: 8, hexColor: "ff0000")
                RCHaptics.play(.success)
                RCToast.show("Flashed screen", tone: .success, icon: .zap, duration: 1.8)
            } catch is CancellationError {
                return
            } catch {
                RCHaptics.play(.warning)
                RCToast.show("Flash failed", message: error.localizedDescription, tone: .error, icon: .circleAlert, duration: 3)
            }
        }
    }

    private func confirmRespring() {
        guard model.availability(of: .respring).isAvailable else { return }
        RCHaptics.play(.warning)
        RCDialog.present(
            title: "Respring \(model.deviceName)?",
            message: "Restarts SpringBoard on \(model.deviceName). Active apps will close and the remote screen will disconnect briefly.",
            icon: .rotateCcw,
            tone: .danger,
            actions: [
                RCDialogAction("Cancel", style: .cancel),
                RCDialogAction("Respring", style: .destructive) { [weak self] in
                    self?.performRespring()
                },
            ],
            from: self
        )
    }

    private func performRespring() {
        respringButton.isLoading = true
        runTracked { [weak self] in
            guard let self else { return }
            defer { self.respringButton.isLoading = false }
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
        refreshControl?.scrollViewDidScroll()
        topBar.setScrollProgress(largeTitle.collapseProgress(in: scrollView, topBarHeight: topBar.bounds.height))
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        refreshControl?.scrollViewWillEndDragging()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let topHeight = topBar.preferredHeight(safeAreaTop: view.safeAreaInsets.top)
        topBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: topHeight)
        scrollView.frame = view.bounds
        scrollView.contentInset = UIEdgeInsets(top: topHeight, left: 0, bottom: view.safeAreaInsets.bottom + RCSpace.xxl, right: 0)
        scrollView.scrollIndicatorInsets = scrollView.contentInset

        let width = view.bounds.width
        let column = RCLayout.columnInset(width: width, safeArea: view.safeAreaInsets, maxWidth: RCLayout.maxContentWidth)
        let x = column.left
        let inner = max(0, width - column.left - column.right)
        let fit = CGSize(width: inner, height: .greatestFiniteMagnitude)

        var y: CGFloat = RCSpace.sm
        let titleH = ceil(largeTitle.sizeThatFits(fit).height)
        largeTitle.frame = CGRect(x: x, y: y, width: inner, height: titleH)
        y += titleH + RCSpace.xl

        let orderedSections: [UIView] = [deviceSection, identitySection, diagnosticsSection]
            + diagnosticCategorySections
            + [appsSection, inputSection, notifySection]

        for section in orderedSections where !section.isHidden {
            let h = ceil(section.sizeThatFits(fit).height)
            section.frame = CGRect(x: x, y: y, width: inner, height: h)
            y += h + RCSpace.xxl
        }

        let dangerH = ceil(dangerHeader.sizeThatFits(fit).height)
        dangerHeader.frame = CGRect(x: x, y: y, width: inner, height: dangerH)
        y += dangerH + RCSpace.sm

        let respringH = ceil(respringButton.sizeThatFits(fit).height)
        respringButton.frame = CGRect(x: x, y: y, width: inner, height: respringH)
        y += respringH + RCSpace.sm

        if !respringFootnote.isHidden {
            let noteH = ceil(respringFootnote.sizeThatFits(CGSize(width: max(0, inner - 8), height: .greatestFiniteMagnitude)).height)
            respringFootnote.frame = CGRect(x: x + 4, y: y, width: max(0, inner - 8), height: noteH)
            y += noteH + RCSpace.lg
        }

        contentView.frame = CGRect(x: 0, y: 0, width: width, height: y)
        scrollView.contentSize = CGSize(width: width, height: y)
    }
}

// MARK: - Inline Rows

@MainActor
private final class RemoteConsoleBrightnessRow: RCView, RCListGroupRow {
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?
    var onChange: ((Double) -> Void)?

    private let iconView = RCIconView(.sunDim, pointSize: 18)
    private let titleLabel = RCLabel("Brightness", style: .subheadline, color: RCColor.textSecondary)
    private let valueLabel = RCLabel("50%", style: .mono, color: RCColor.text)
    private let slider = UISlider()
    private var isTracking = false

    override func setUp() {
        valueLabel.usesMonospacedDigits = true
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.value = 0.5
        slider.accessibilityLabel = "Screen brightness"
        slider.accessibilityIdentifier = "console-brightness-slider"
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
        slider.addTarget(self, action: #selector(sliderTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        [iconView, titleLabel, valueLabel, slider].forEach(addSubview)
    }

    override func updateAppearance() {
        iconView.tintColor = RCColor.textSecondary
        slider.minimumTrackTintColor = RCColor.accent
        slider.maximumTrackTintColor = RCColor.lineStrong
    }

    func setValue(_ value: Double) {
        guard !isTracking else { return }
        let clamped = Float(min(max(value, 0), 1))
        if abs(slider.value - clamped) > 0.005 {
            slider.value = clamped
        }
        valueLabel.text = "\(Int((Double(clamped) * 100).rounded()))%"
    }

    func setEnabled(_ enabled: Bool) {
        slider.isEnabled = enabled
        alpha = enabled ? 1 : 0.45
    }

    @objc private func sliderTouchDown() { isTracking = true }
    @objc private func sliderTouchUp() { isTracking = false }

    @objc private func sliderChanged() {
        let value = Double(slider.value)
        valueLabel.text = "\(Int((value * 100).rounded()))%"
        onChange?(value)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let headerLine = max(
            RCTypography.lineHeight(.subheadline, compatibleWith: traitCollection),
            RCTypography.lineHeight(.mono, compatibleWith: traitCollection)
        )
        return CGSize(width: size.width, height: ceil(12 + headerLine + 8 + 34 + 10))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset: CGFloat = 14
        let inner = max(0, bounds.width - inset * 2)
        let headerLine = max(
            RCTypography.lineHeight(.subheadline, compatibleWith: traitCollection),
            RCTypography.lineHeight(.mono, compatibleWith: traitCollection)
        )
        let top: CGFloat = 12
        iconView.frame = CGRect(x: inset, y: top + (headerLine - 18) / 2, width: 18, height: 18)
        let valueSize = valueLabel.sizeThatFits(CGSize(width: inner, height: headerLine))
        valueLabel.frame = CGRect(x: bounds.width - inset - ceil(valueSize.width), y: top, width: ceil(valueSize.width), height: headerLine)
        let titleX = inset + 18 + 8
        titleLabel.frame = CGRect(x: titleX, y: top, width: max(0, valueLabel.frame.minX - 8 - titleX), height: headerLine)
        slider.frame = CGRect(x: inset, y: top + headerLine + 8, width: inner, height: 34)
    }
}

/// Compact Effects row: Sound, Flash, and a less prominent More menu holding Spook.
@MainActor
private final class RemoteConsoleEffectsRow: RCView, RCListGroupRow {
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?
    var onSound: (() -> Void)?
    var onFlash: (() -> Void)?
    var onSpook: (() -> Void)?

    private let titleLabel = RCLabel("Quick effects", style: .subheadline, color: RCColor.textSecondary)
    private let soundButton = RCButton(title: "Sound", icon: .volume2, variant: .secondary, size: .small)
    private let flashButton = RCButton(title: "Flash", icon: .zap, variant: .secondary, size: .small)
    private let moreButton = RCIconButton(icon: .ellipsis, variant: .plain, diameter: 36, iconSize: 16, accessibilityLabel: "More effects")

    override func setUp() {
        soundButton.accessibilityIdentifier = "console-fx-sound"
        soundButton.onTap = { [weak self] in self?.onSound?() }
        flashButton.accessibilityIdentifier = "console-fx-flash"
        flashButton.onTap = { [weak self] in self?.onFlash?() }
        moreButton.accessibilityIdentifier = "console-fx-more"
        RCMenu.attach(to: moreButton) { [weak self] in
            [RCMenuSection(title: "Novelty effects", items: [
                RCMenuItem("Spook…", subtitle: "Banner, flash and low voice", icon: .zap) { [weak self] in
                    self?.onSpook?()
                },
            ])]
        }
        [titleLabel, soundButton, flashButton, moreButton].forEach(addSubview)
    }

    func setEnabled(_ enabled: Bool) {
        soundButton.isEnabled = enabled
        flashButton.isEnabled = enabled
        moreButton.isEnabled = enabled
        alpha = enabled ? 1 : 0.45
    }

    private var isStacked: Bool {
        traitCollection.preferredContentSizeCategory.isAccessibilityCategory
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inset: CGFloat = 14
        let inner = max(0, size.width - inset * 2)
        let titleH = ceil(titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        if isStacked {
            let sH = ceil(soundButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            let fH = ceil(flashButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            return CGSize(width: size.width, height: ceil(12 + titleH + 10 + sH + 8 + fH + 12))
        }
        let btnH = max(
            ceil(soundButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height),
            ceil(flashButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height),
            36
        )
        return CGSize(width: size.width, height: ceil(12 + titleH + 10 + btnH + 12))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset: CGFloat = 14
        let inner = max(0, bounds.width - inset * 2)
        let titleH = ceil(titleLabel.sizeThatFits(CGSize(width: max(0, inner - 44), height: .greatestFiniteMagnitude)).height)
        titleLabel.frame = CGRect(x: inset, y: 12, width: max(0, inner - 44), height: titleH)

        if isStacked {
            moreButton.frame = CGRect(x: bounds.width - inset - 36, y: 8, width: 36, height: 36)
            var y = max(titleLabel.frame.maxY, moreButton.frame.maxY) + 8
            let sH = ceil(soundButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            soundButton.frame = CGRect(x: inset, y: y, width: inner, height: sH)
            y += sH + 8
            let fH = ceil(flashButton.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
            flashButton.frame = CGRect(x: inset, y: y, width: inner, height: fH)
        } else {
            let y = titleLabel.frame.maxY + 10
            let gap: CGFloat = 8
            let moreSide: CGFloat = 36
            let buttonWidth = max(0, (inner - moreSide - gap * 2) / 2)
            let btnH = max(
                ceil(soundButton.sizeThatFits(CGSize(width: buttonWidth, height: .greatestFiniteMagnitude)).height),
                ceil(flashButton.sizeThatFits(CGSize(width: buttonWidth, height: .greatestFiniteMagnitude)).height),
                moreSide
            )
            soundButton.frame = CGRect(x: inset, y: y, width: buttonWidth, height: btnH)
            flashButton.frame = CGRect(x: soundButton.frame.maxX + gap, y: y, width: buttonWidth, height: btnH)
            moreButton.frame = CGRect(x: bounds.width - inset - moreSide, y: y + (btnH - moreSide) / 2, width: moreSide, height: moreSide)
        }
    }
}

@MainActor
private final class RemoteConsoleNoteRow: RCView, RCListGroupRow {
    var groupHighlightHandler: ((UIView, Bool) -> Void)?
    var groupSizeHandler: ((UIView, Bool) -> Void)?

    private let label: RCLabel

    init(text: String, isError: Bool = false) {
        label = RCLabel(text, style: .footnote, color: isError ? RCColor.dangerText : RCColor.textSecondary, lines: 0)
        super.init(frame: .zero)
        addSubview(label)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = max(0, size.width - 28)
        let h = ceil(label.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        return CGSize(width: size.width, height: max(44, h + 24))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inner = max(0, bounds.width - 28)
        let h = ceil(label.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        label.frame = CGRect(x: 14, y: (bounds.height - h) / 2, width: inner, height: h)
    }
}
