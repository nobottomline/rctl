import RctlClient
import UIKit

/// Relay server updates and read-only device update targets.
///
/// Rides out transient disconnects while the relay restarts during an install
/// by keeping the last known status visible with a calm reconnecting notice
/// instead of replacing the screen with an error.
@MainActor
final class RelayAdminUpdatesViewController: AdminSectionViewController {
    /// Injectable external URL opener (defaults to Safari via `UIApplication`).
    var openExternalURL: @MainActor (URL) -> Void = { url in
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    // MARK: Relay server views

    private let relayHeader = RCSectionHeader(title: "Relay server")
    private let relaySkeleton = RCListGroupView.placeholder(rows: 4)
    private let relayStateCallout = RCCallout(text: "", icon: .server, tone: .neutral)

    private let relaySection = RCSection(title: "Relay server")
    private let phaseBadge = RCStatusBadge()
    private let reconnectingCallout = RCCallout(
        text: RelayAdminUpdatesViewState.reconnectingMessage,
        icon: .refreshCw,
        tone: .neutral
    )
    private let errorCallout = RCCallout(text: "", icon: .triangleAlert, tone: .danger)
    private let updateButton = RCButton(title: "Update relay", icon: .download, variant: .accent, size: .medium)
    private let checkButton = RCButton(title: "Check now", icon: .refreshCw, variant: .secondary, size: .medium)
    private let releaseNotesButton = RCButton(title: "Release notes", icon: .externalLink, variant: .ghost, size: .small)

    private let automaticSection = RCSection(title: "Automatic updates")
    private let automaticToggle = RCToggleRow(
        title: "Install relay updates automatically",
        detail: "Install verified releases manually",
        glyph: .download,
        tileTone: .accent,
        isOn: false
    )
    private let maintenanceHourRow = RCListRow(content: RCListRow.Content(
        title: "Maintenance hour (UTC)",
        detail: nil,
        glyph: .history,
        tileTone: .neutral,
        trailing: .captionAndChevron("03:00 UTC")
    ))

    // MARK: Device updates views

    private let deviceUpdatesSection = RCSection(
        title: "Device updates",
        footnote: RelayAdminUpdatesViewState.deviceUpdatesFootnote
    )

    // MARK: Reusable rows & state

    private var statusRowsByID: [String: RCKeyValueRow] = [:]
    private var deviceRowsByID: [String: RCKeyValueRow] = [:]
    private var viewState: RelayAdminUpdatesViewState?
    private var inlineActionError: String?
    /// Actions between the first tap and the relay's answer (confirmation
    /// and device-owner prompt included), shown busy like running mutations.
    private var confirming: Set<String> = [] {
        didSet { renderer.setNeedsRender() }
    }
    nonisolated(unsafe) private var actionTask: Task<Void, Never>?
    private var actionToken: UInt64 = 0
    private var currentReleaseNotesURL: URL?

    deinit {
        actionTask?.cancel()
    }

    init(environment: AppEnvironment, presentation: Presentation) {
        super.init(
            environment: environment,
            route: .relayAdminSection(.updates),
            section: .updates,
            title: RelayAdminSection.updates.title,
            presentation: presentation
        )
        configureViews()
    }

    override var observedStores: [any RelayAdminStoring] { [admin.updates, admin.overview] }

    override func contentPhase() -> AdminContentPhase {
        let updatesSettled = admin.updates.value != nil || admin.updates.state.failure != nil
        let overviewSettled = admin.overview.value != nil || admin.overview.state.failure != nil
        if !updatesSettled && !overviewSettled {
            return .loading
        }
        return .content
    }

    override func staleResourceDate() -> Date? {
        // Relay server reconnects use the dedicated calm reconnecting notice.
        nil
    }

    // MARK: Setup

    private func configureViews() {
        relaySection.group.separatorInset = RCKeyValueRow.insets.left
        relaySection.accessoryView = phaseBadge
        relaySection.onHeightChange = { [weak self] _ in
            self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0)
        }

        reconnectingCallout.isHidden = true
        reconnectingCallout.accessibilityIdentifier = "admin-updates-reconnecting"

        errorCallout.isHidden = true
        errorCallout.accessibilityIdentifier = "admin-updates-error"

        relayStateCallout.isHidden = true

        checkButton.accessibilityIdentifier = "admin-updates-check"
        checkButton.onTap = { [weak self] in
            self?.startAction { await $0.checkForUpdates() }
        }

        updateButton.accessibilityIdentifier = "admin-updates-install"
        updateButton.onTap = { [weak self] in
            self?.startAction { await $0.installRelayUpdate() }
        }

        releaseNotesButton.accessibilityIdentifier = "admin-updates-release-notes"
        releaseNotesButton.isHidden = true
        releaseNotesButton.onTap = { [weak self] in
            guard let self, let url = self.currentReleaseNotesURL else { return }
            self.openExternalURL(url)
        }

        automaticToggle.accessibilityIdentifier = "admin-updates-automatic-toggle"
        automaticToggle.onChange = { [weak self] enabled in
            guard let self else { return }
            guard self.actionTask == nil else {
                self.renderer.setNeedsRender()
                return
            }
            self.startAction { await $0.handleAutomaticToggle(enabled) }
        }

        maintenanceHourRow.accessibilityIdentifier = "admin-updates-maintenance-hour"
        maintenanceHourRow.accessibilityHintText = "Opens maintenance hour options"
        RCMenu.attach(to: maintenanceHourRow) { [weak self] in
            self?.maintenanceHourMenuSections() ?? []
        }

        automaticSection.onHeightChange = { [weak self] _ in
            self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0)
        }
        automaticSection.setItems([
            RCListGroupView.Item(id: "automatic", view: automaticToggle),
            RCListGroupView.Item(id: "hour", view: maintenanceHourRow),
        ], animated: false)

        deviceUpdatesSection.group.separatorInset = RCKeyValueRow.insets.left
        deviceUpdatesSection.onHeightChange = { [weak self] _ in
            self?.setNeedsContentLayout(animated: UIView.inheritedAnimationDuration > 0)
        }

        [
            relayHeader,
            relaySkeleton,
            relayStateCallout,
            relaySection,
            reconnectingCallout,
            errorCallout,
            updateButton,
            checkButton,
            releaseNotesButton,
            automaticSection,
            deviceUpdatesSection,
        ].forEach(contentView.addSubview)
    }

    // MARK: Render

    override func renderContent(animated: Bool) {
        let next = RelayAdminUpdatesViewState(
            updatesResource: admin.updates.state,
            pendingMutations: admin.updates.pendingMutations.union(confirming),
            inlineActionError: inlineActionError,
            overviewResource: admin.overview.state,
            now: Date()
        )
        guard next != viewState else { return }
        viewState = next

        applyRelayServerState(next.relayServer, animated: animated)
        applyDeviceUpdatesState(next.deviceUpdates, animated: animated)
    }

    private func applyRelayServerState(_ state: RelayAdminUpdatesViewState.RelayServerState, animated: Bool) {
        switch state {
        case .loading:
            relayHeader.isHidden = false
            relaySkeleton.isHidden = false
            relayStateCallout.isHidden = true
            setLoadedRelayViewsHidden(true)

        case let .notManaged(message):
            relayHeader.isHidden = false
            relaySkeleton.isHidden = true
            relayStateCallout.isHidden = false
            relayStateCallout.icon = .server
            relayStateCallout.tone = .neutral
            relayStateCallout.text = message
            relayStateCallout.accessibilityIdentifier = "admin-updates-not-managed"
            relayStateCallout.setAction(title: nil, handler: nil)
            setLoadedRelayViewsHidden(true)

        case let .unavailable(message):
            relayHeader.isHidden = false
            relaySkeleton.isHidden = true
            relayStateCallout.isHidden = false
            relayStateCallout.icon = .refreshCw
            relayStateCallout.tone = .neutral
            relayStateCallout.text = message
            relayStateCallout.accessibilityIdentifier = "admin-updates-unavailable"
            relayStateCallout.setAction(title: "Try again") { [weak self] in
                guard let self else { return }
                Task { await self.refreshContent() }
            }
            setLoadedRelayViewsHidden(true)

        case let .loaded(loaded):
            relayHeader.isHidden = true
            relaySkeleton.isHidden = true
            relayStateCallout.isHidden = true
            setLoadedRelayViewsHidden(false)

            phaseBadge.configure(
                text: loaded.phaseText,
                tone: Self.badgeTone(for: loaded.phaseTone),
                busy: loaded.isPhaseBusy,
                animated: animated
            )
            phaseBadge.accessibilityIdentifier = "admin-updates-phase-badge"

            var items: [RCListGroupView.Item] = [
                statusItem(id: "installed", label: "Installed", value: loaded.installed, monospaced: true, tone: .primary, animated: animated),
                statusItem(
                    id: "latest",
                    label: "Latest verified",
                    value: loaded.latestVerified,
                    monospaced: loaded.latestIsMonospaced,
                    tone: loaded.hasAvailableUpdate ? .accent : .primary,
                    animated: animated
                ),
                statusItem(
                    id: "status",
                    label: "Status",
                    value: loaded.phaseText,
                    monospaced: false,
                    tone: Self.keyValueTone(for: loaded.phaseTone),
                    animated: animated
                ),
            ]
            if let lastUpdate = loaded.lastUpdateText {
                let value = lastUpdate.replacingOccurrences(of: "Last update: ", with: "")
                let item = statusItem(
                    id: "last-update",
                    label: "Last update",
                    value: value,
                    monospaced: false,
                    tone: .secondary,
                    identifier: "admin-updates-last-update",
                    animated: animated
                )
                items.append(item)
            }
            if let lastChecked = loaded.lastCheckedText {
                items.append(statusItem(
                    id: "last-checked",
                    label: "Last checked",
                    value: lastChecked,
                    monospaced: false,
                    tone: .secondary,
                    animated: animated
                ))
            }
            relaySection.setItems(items, animated: animated)

            reconnectingCallout.isHidden = !loaded.isReconnecting
            if let note = loaded.reconnectingNote {
                reconnectingCallout.text = note
            }

            if let errorMessage = loaded.errorMessage {
                errorCallout.text = errorMessage
                errorCallout.isHidden = false
            } else {
                errorCallout.isHidden = true
            }

            checkButton.isEnabled = loaded.canCheckNow
            checkButton.isLoading = loaded.isChecking

            updateButton.isEnabled = loaded.canInstallUpdate
            updateButton.isLoading = loaded.isInstalling

            currentReleaseNotesURL = loaded.releaseNotesURL
            releaseNotesButton.isHidden = loaded.releaseNotesURL == nil

            automaticToggle.configure(
                RCToggleRow.Content(
                    title: "Install relay updates automatically",
                    detail: loaded.automaticDetail,
                    glyph: .download,
                    tileTone: .accent,
                    isOn: loaded.automaticUpdatesEnabled,
                    isEnabled: loaded.canEditPolicy,
                    isBusy: loaded.isUpdatingPolicy
                ),
                animated: animated
            )

            let hourContent = RCListRow.Content(
                title: "Maintenance hour (UTC)",
                detail: loaded.maintenanceHourLocalHelper,
                glyph: .history,
                tileTone: .neutral,
                trailing: .captionAndChevron(loaded.maintenanceHourUTCText),
                appearsEnabled: loaded.canEditPolicy
            )
            if maintenanceHourRow.content != hourContent {
                maintenanceHourRow.configure(hourContent, animated: animated)
            }
            maintenanceHourRow.isEnabled = loaded.canEditPolicy
        }
    }

    private func setLoadedRelayViewsHidden(_ hidden: Bool) {
        relaySection.isHidden = hidden
        updateButton.isHidden = hidden
        checkButton.isHidden = hidden
        automaticSection.isHidden = hidden
        if hidden {
            reconnectingCallout.isHidden = true
            errorCallout.isHidden = true
            releaseNotesButton.isHidden = true
        }
    }

    private func applyDeviceUpdatesState(_ state: RelayAdminUpdatesViewState.DeviceUpdatesState, animated: Bool) {
        switch state {
        case .loading:
            if !deviceUpdatesSection.group.isTargetPlaceholder {
                deviceUpdatesSection.showPlaceholder(rows: 2, animated: false)
            }
        case .unavailable:
            let item = deviceItem(id: "status", label: "Status", value: "Unavailable", monospaced: false, tone: .secondary, animated: animated)
            deviceUpdatesSection.setItems([item], animated: animated)
        case let .loaded(rootful, rootless):
            let items = [
                deviceItem(
                    id: "rootful",
                    label: "Rootful target",
                    value: rootful.value,
                    monospaced: rootful.isMonospaced,
                    tone: rootful.isConfigured ? .primary : .secondary,
                    animated: animated
                ),
                deviceItem(
                    id: "rootless",
                    label: "Rootless target",
                    value: rootless.value,
                    monospaced: rootless.isMonospaced,
                    tone: rootless.isConfigured ? .primary : .secondary,
                    animated: animated
                ),
            ]
            deviceUpdatesSection.setItems(items, animated: animated)
        }
    }

    private func statusItem(
        id: String,
        label: String,
        value: String,
        monospaced: Bool,
        tone: RCKeyValueRow.Tone,
        identifier: String? = nil,
        animated: Bool
    ) -> RCListGroupView.Item {
        let content = RCKeyValueRow.Content(label: label, value: value, valueIsMonospaced: monospaced, tone: tone)
        let row: RCKeyValueRow
        if let existing = statusRowsByID[id] {
            row = existing
            row.configure(content, animated: animated)
        } else {
            row = RCKeyValueRow(content: content)
            row.accessibilityIdentifier = identifier ?? "admin-updates-row-\(id)"
            statusRowsByID[id] = row
        }
        return RCListGroupView.Item(id: id, view: row)
    }

    private func deviceItem(
        id: String,
        label: String,
        value: String,
        monospaced: Bool,
        tone: RCKeyValueRow.Tone,
        animated: Bool
    ) -> RCListGroupView.Item {
        let content = RCKeyValueRow.Content(label: label, value: value, valueIsMonospaced: monospaced, tone: tone)
        let row: RCKeyValueRow
        if let existing = deviceRowsByID[id] {
            row = existing
            row.configure(content, animated: animated)
        } else {
            row = RCKeyValueRow(content: content)
            row.accessibilityIdentifier = "admin-updates-device-\(id)"
            deviceRowsByID[id] = row
        }
        return RCListGroupView.Item(id: id, view: row)
    }

    private static func badgeTone(for tone: RelayAdminTone) -> RCStatusBadge.Tone {
        switch tone {
        case .positive: .success
        case .danger: .danger
        case .signal: .accent
        case .muted: .neutral
        }
    }

    private static func keyValueTone(for tone: RelayAdminTone) -> RCKeyValueRow.Tone {
        switch tone {
        case .positive: .success
        case .danger: .danger
        case .signal: .accent
        case .muted: .secondary
        }
    }

    // MARK: Layout

    override func contentHeight(forWidth width: CGFloat) -> CGFloat {
        layoutRelayUpdates(width: width, applyFrames: false)
    }

    override func layoutContent(width: CGFloat) {
        _ = layoutRelayUpdates(width: width, applyFrames: true)
    }

    @discardableResult
    private func layoutRelayUpdates(width: CGFloat, applyFrames: Bool) -> CGFloat {
        let fit = CGSize(width: width, height: .greatestFiniteMagnitude)
        var y: CGFloat = 0

        if !relayHeader.isHidden {
            let headerHeight = ceil(relayHeader.sizeThatFits(fit).height)
            if applyFrames {
                relayHeader.frame = CGRect(x: 0, y: y, width: width, height: headerHeight)
            }
            y += headerHeight + RCSpace.sm
        }

        if !relaySkeleton.isHidden {
            let skeletonHeight = ceil(relaySkeleton.sizeThatFits(fit).height)
            if applyFrames {
                relaySkeleton.frame = CGRect(x: 0, y: y, width: width, height: skeletonHeight)
            }
            y += skeletonHeight + RCSpace.xxl
        }

        if !relayStateCallout.isHidden {
            let calloutHeight = ceil(relayStateCallout.sizeThatFits(fit).height)
            if applyFrames {
                relayStateCallout.frame = CGRect(x: 0, y: y, width: width, height: calloutHeight)
            }
            y += calloutHeight + RCSpace.xxl
        }

        if !relaySection.isHidden {
            let sectionHeight = ceil(relaySection.sizeThatFits(fit).height)
            if applyFrames {
                relaySection.frame = CGRect(x: 0, y: y, width: width, height: sectionHeight)
                relaySection.layoutIfNeeded()
            }
            y += sectionHeight + RCSpace.md

            if !reconnectingCallout.isHidden {
                let height = ceil(reconnectingCallout.sizeThatFits(fit).height)
                if applyFrames {
                    reconnectingCallout.frame = CGRect(x: 0, y: y, width: width, height: height)
                }
                y += height + RCSpace.md
            }

            if !errorCallout.isHidden {
                let height = ceil(errorCallout.sizeThatFits(fit).height)
                if applyFrames {
                    errorCallout.frame = CGRect(x: 0, y: y, width: width, height: height)
                }
                y += height + RCSpace.md
            }

            let gap = RCSpace.sm + 2
            let halfWidth = floor((width - gap) / 2)
            let updateNatural = updateButton.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
            let checkNatural = checkButton.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
            let stackedButtons = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
                || updateNatural.width > halfWidth
                || checkNatural.width > halfWidth
            if stackedButtons {
                let updateHeight = max(RCButton.Size.medium.height, ceil(updateButton.sizeThatFits(fit).height))
                if applyFrames {
                    updateButton.frame = CGRect(x: 0, y: y, width: width, height: updateHeight)
                }
                y += updateHeight + gap
                let checkHeight = max(RCButton.Size.medium.height, ceil(checkButton.sizeThatFits(fit).height))
                if applyFrames {
                    checkButton.frame = CGRect(x: 0, y: y, width: width, height: checkHeight)
                }
                y += checkHeight
            } else {
                let rowHeight = max(RCButton.Size.medium.height, ceil(max(updateNatural.height, checkNatural.height)))
                if applyFrames {
                    updateButton.frame = CGRect(x: 0, y: y, width: halfWidth, height: rowHeight)
                    checkButton.frame = CGRect(x: halfWidth + gap, y: y, width: width - halfWidth - gap, height: rowHeight)
                }
                y += rowHeight
            }

            if !releaseNotesButton.isHidden {
                y += RCSpace.sm
                let notesSize = releaseNotesButton.sizeThatFits(fit)
                let notesHeight = max(RCButton.Size.small.height, ceil(notesSize.height))
                if applyFrames {
                    releaseNotesButton.frame = CGRect(x: 0, y: y, width: min(width, ceil(notesSize.width)), height: notesHeight)
                }
                y += notesHeight
            }

            y += RCSpace.xxl

            let autoHeight = ceil(automaticSection.sizeThatFits(fit).height)
            if applyFrames {
                automaticSection.frame = CGRect(x: 0, y: y, width: width, height: autoHeight)
                automaticSection.layoutIfNeeded()
            }
            y += autoHeight + RCSpace.xxl
        }

        let deviceHeight = ceil(deviceUpdatesSection.sizeThatFits(fit).height)
        if applyFrames {
            deviceUpdatesSection.frame = CGRect(x: 0, y: y, width: width, height: deviceHeight)
            deviceUpdatesSection.layoutIfNeeded()
        }
        y += deviceHeight

        return ceil(y)
    }

    // MARK: Actions

    override func refreshContent() async {
        inlineActionError = nil
        await super.refreshContent()
    }

    /// One action at a time: a second tap while a confirmation, prompt or
    /// request runs does nothing. The task is cancelled when the screen goes
    /// away, which also dismisses a device-owner prompt.
    private func startAction(_ body: @escaping @MainActor (RelayAdminUpdatesViewController) async -> Void) {
        guard actionTask == nil else { return }
        actionToken &+= 1
        let token = actionToken
        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await body(self)
            if self.actionToken == token {
                self.actionTask = nil
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Leaving covers being popped, administration closing, and the hub
        // detaching this screen from its column (another area chosen).
        if navigationController == nil || isMovingFromParent {
            actionToken &+= 1
            actionTask?.cancel()
            actionTask = nil
        }
    }

    private func checkForUpdates() async {
        guard let relay = admin.context else { return }
        inlineActionError = nil
        renderer.setNeedsRender()
        do {
            let admin = admin
            _ = try await admin.run(on: relay) { try await admin.updates.check() }
            RCHaptics.play(.success)
        } catch {
            presentActionError(error)
        }
    }

    private func installRelayUpdate() async {
        guard case let .loaded(loaded) = viewState?.relayServer,
              loaded.canInstallUpdate,
              let version = loaded.installTargetVersion,
              let relay = admin.context else { return }
        confirming.insert("install")
        defer { confirming.remove("install") }
        guard await confirm(RelayAdminUpdatesViewState.installConfirmation(version: version)), !Task.isCancelled else { return }
        guard await confirmDeviceOwner(reason: RelayAdminUpdatesViewState.installOwnerReason(version: version)), !Task.isCancelled else { return }

        inlineActionError = nil
        renderer.setNeedsRender()
        do {
            let admin = admin
            _ = try await admin.run(on: relay) { try await admin.updates.install(version: version) }
            RCHaptics.play(.success)
            showToast(AdminToast(title: "Updating relay to \(version)", tone: .info))
        } catch {
            presentActionError(error)
        }
    }

    private func handleAutomaticToggle(_ requestedEnabled: Bool) async {
        guard case let .loaded(loaded) = viewState?.relayServer, loaded.canEditPolicy, let relay = admin.context else {
            renderer.setNeedsRender()
            return
        }
        // Revert visual switch immediately: no optimistic updates until the relay confirms.
        automaticToggle.setOn(loaded.automaticUpdatesEnabled, animated: true)
        confirming.insert("policy")
        defer { confirming.remove("policy") }

        if requestedEnabled {
            guard await confirm(RelayAdminUpdatesViewState.enableAutomaticConfirmation), !Task.isCancelled else { return }
            guard await confirmDeviceOwner(reason: RelayAdminUpdatesViewState.enableAutomaticOwnerReason), !Task.isCancelled else { return }
        }

        inlineActionError = nil
        renderer.setNeedsRender()
        do {
            let admin = admin
            _ = try await admin.run(on: relay) { try await admin.updates.setPolicy(automatic: requestedEnabled, hourUTC: loaded.maintenanceHourUTC) }
            RCHaptics.play(.success)
            showToast(AdminToast(
                title: requestedEnabled ? "Automatic relay updates enabled" : "Automatic relay updates turned off",
                tone: .success
            ))
        } catch {
            presentActionError(error)
        }
    }

    private func maintenanceHourMenuSections() -> [RCMenuSection] {
        guard case let .loaded(loaded) = viewState?.relayServer, loaded.canEditPolicy else { return [] }
        let options = RelayAdminUpdatesViewState.hourMenuOptions(selectedHourUTC: loaded.maintenanceHourUTC)
        return [RCMenuSection(title: "Maintenance hour (UTC)", items: options.map { option in
            RCMenuItem(
                option.title,
                subtitle: option.localSubtitle,
                isChecked: option.isSelected
            ) { [weak self] in
                self?.startAction { await $0.selectMaintenanceHour(option.hourUTC) }
            }
        })]
    }

    private func selectMaintenanceHour(_ hourUTC: Int) async {
        guard case let .loaded(loaded) = viewState?.relayServer,
              loaded.canEditPolicy,
              hourUTC != loaded.maintenanceHourUTC,
              let relay = admin.context else { return }
        confirming.insert("policy")
        defer { confirming.remove("policy") }
        // With automatic updates on, a new hour can start an install within
        // the minute, so it is the same decision as turning them on.
        if loaded.automaticUpdatesEnabled {
            let reason = RelayAdminUpdatesViewState.maintenanceHourOwnerReason(hourUTC: hourUTC)
            guard await confirmDeviceOwner(reason: reason), !Task.isCancelled else { return }
        }
        inlineActionError = nil
        renderer.setNeedsRender()
        do {
            let admin = admin
            _ = try await admin.run(on: relay) { try await admin.updates.setPolicy(automatic: loaded.automaticUpdatesEnabled, hourUTC: hourUTC) }
            RCHaptics.play(.success)
            showToast(AdminToast(
                title: "Maintenance hour set to \(RelayAdminUpdatesViewState.utcHourLabel(hourUTC))",
                tone: .success
            ))
        } catch {
            presentActionError(error)
        }
    }

    private func presentActionError(_ error: Error) {
        let failure = RelayAdminFailure(error)
        guard !failure.isSilent else { return }
        inlineActionError = failure.message
        RCHaptics.play(.error)
        renderer.renderNow()
        if !errorCallout.isHidden {
            errorCallout.shake(playsHaptic: false)
        }
    }
}
