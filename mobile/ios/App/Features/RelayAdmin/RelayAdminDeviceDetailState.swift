import Foundation
import RctlClient

/// One labelled value on a device screen.
struct RelayAdminDeviceFact: Equatable, Sendable {
    var label: String
    var value: String
    var isMonospaced = false
    var tone: RelayAdminDeviceTone?
    var isCopyable = false
}

/// What the device detail shows, built from the relay record, the relay
/// status and the device's own live reads. UIKit-free and unit-tested.
struct RelayAdminDeviceDetailState: Equatable {
    /// The Live section: facts when the device can answer, otherwise why not.
    enum Live: Equatable {
        case notApproved
        case revoked
        case offline
        case loading
        /// The device did not answer and there is nothing to show.
        case failed(message: String, hint: String?)
        /// `staleSince` is set when the latest read failed and these are older values.
        case loaded([RelayAdminDeviceFact], staleSince: Date?)

        var message: String? {
            switch self {
            case .notApproved: "Approve the device to read live info."
            case .revoked: "Revoked devices no longer connect, so live info is unavailable."
            case .offline: "Device is offline — live info unavailable."
            case let .failed(message, _): "Couldn’t reach the device. \(message)"
            case .loading, .loaded: nil
            }
        }
    }

    let name: String
    let badges: [RelayAdminDeviceBadge]
    let live: Live
    /// Refresh is offered only while the device can answer.
    let canRefreshLive: Bool
    let record: [RelayAdminDeviceFact]
    let compatibility: [RelayAdminDeviceFact]
    /// Shown only while the device reports an update phase other than idle.
    let lastUpdate: [RelayAdminDeviceFact]?
    let updateIsRunning: Bool
    let actions: [RelayAdminDeviceDetailAction]

    init(device: RelayAdminDevice,
         status: RelayAdminStatus?,
         info: RelayAdminResource<RelayAdminDeviceInfo>,
         updateStatus: RelayAdminDeviceUpdateStatus?,
         canOpenRemote: Bool,
         now: Date,
         locale: Locale = .current,
         timeZone: TimeZone = .current) {
        name = device.name
        badges = Self.badges(for: device, status: status)

        let reachable = RelayAdminDeviceRules.isReachable(device)
        canRefreshLive = reachable
        if device.status == .revoked {
            live = .revoked
        } else if device.status != .approved {
            live = .notApproved
        } else if !device.online {
            live = .offline
        } else if let value = info.value {
            live = .loaded(Self.liveFacts(value), staleSince: info.failure != nil ? info.loadedAt : nil)
        } else if let failure = info.failure {
            live = .failed(message: RelayAdminDeviceCopy.failureMessage(failure, name: device.name), hint: failure.accessibilityHint)
        } else {
            live = .loading
        }

        func absolute(_ seconds: Int64?) -> String { RelayAdminFormat.absolute(seconds, locale: locale, timeZone: timeZone) }
        func relative(_ seconds: Int64?) -> String { RelayAdminFormat.relative(seconds, now: now, locale: locale, timeZone: timeZone) }
        var record = [
            RelayAdminDeviceFact(label: "Device ID", value: device.id, isMonospaced: true, isCopyable: true),
            RelayAdminDeviceFact(label: "Created", value: absolute(device.createdAt)),
            RelayAdminDeviceFact(label: "Approved", value: absolute(device.approvedAt)),
        ]
        if device.status == .revoked {
            record.append(RelayAdminDeviceFact(label: "Revoked", value: absolute(device.revokedAt)))
        }
        record.append(RelayAdminDeviceFact(label: "Last seen", value: device.online ? "Online now" : relative(device.lastSeenAt),
                                           tone: device.online ? .success : nil))
        record.append(RelayAdminDeviceFact(label: "Updated", value: relative(device.updatedAt)))
        self.record = record

        var compatibility = [
            RelayAdminDeviceFact(label: "Daemon", value: device.daemonVersion ?? "legacy", isMonospaced: device.daemonVersion != nil),
        ]
        if let package = device.packageVersion, package != device.daemonVersion {
            compatibility.append(RelayAdminDeviceFact(label: "Package", value: package, isMonospaced: true))
        }
        compatibility.append(RelayAdminDeviceFact(label: "Browser bundle", value: device.browserVersion ?? "legacy",
                                                  isMonospaced: device.browserVersion != nil))
        compatibility.append(RelayAdminDeviceFact(label: "Protocol",
                                                  value: device.protocolMajor.map { "\($0).\(device.protocolMinor ?? 0)" } ?? "unknown"))
        compatibility.append(RelayAdminDeviceFact(label: "Features", value: String(device.features.count)))
        let compatibilityStatus: RelayAdminDeviceFact = if !device.compatible {
            RelayAdminDeviceFact(label: "Status", value: "Incompatible", tone: .danger)
        } else if device.legacyProtocol {
            RelayAdminDeviceFact(label: "Status", value: "Legacy bridge", tone: .attention)
        } else {
            RelayAdminDeviceFact(label: "Status", value: "Compatible", tone: .success)
        }
        compatibility.append(compatibilityStatus)
        if !device.compatible {
            compatibility.append(RelayAdminDeviceFact(label: "Reason", value: RelayAdminDeviceDisplay.incompatibilityReason(device)))
        }
        if let target = RelayAdminDeviceDisplay.updateTarget(for: device, status: status), device.status == .approved {
            let current = RelayAdminDeviceDisplay.version(of: device)
            let behind = RelayAdminDeviceDisplay.canUpdate(device, status: status)
                || RelayAdminDeviceDisplay.needsManualUpdate(device, status: status)
            compatibility.append(RelayAdminDeviceFact(label: "Relay target", value: behind || current == nil ? "\(target) available" : "Up to date",
                                                      tone: behind ? .accent : nil))
        }
        self.compatibility = compatibility

        if let update = updateStatus, !update.isIdle {
            lastUpdate = Self.updateFacts(update)
            updateIsRunning = !update.terminal
        } else {
            lastUpdate = nil
            updateIsRunning = false
        }
        // A running update is tracked below; starting another is not offered.
        let running = updateIsRunning
        actions = RelayAdminDeviceDetailAction.available(for: device, status: status, canOpenRemote: canOpenRemote)
            .filter { !(running && $0 == .update) }
    }

    /// Relay status, then the connection (not for revoked devices), then
    /// what needs attention: an incompatible protocol or an available update.
    static func badges(for device: RelayAdminDevice, status: RelayAdminStatus?) -> [RelayAdminDeviceBadge] {
        var badges: [RelayAdminDeviceBadge] = switch device.status {
        case .pending: [RelayAdminDeviceBadge(text: "Pending", tone: .attention)]
        case .approved: [RelayAdminDeviceBadge(text: "Approved", tone: .neutral)]
        case .revoked: [RelayAdminDeviceBadge(text: "Revoked", tone: .danger)]
        case let .unrecognized(raw): [RelayAdminDeviceBadge(text: raw.isEmpty ? "Unknown" : RelayAdminFormat.humanize(raw), tone: .neutral)]
        }
        guard device.status != .revoked else { return badges }
        badges.append(device.online ? RelayAdminDeviceBadge(text: "Online", tone: .success) : RelayAdminDeviceBadge(text: "Offline", tone: .neutral))
        if !device.compatible {
            badges.append(RelayAdminDeviceBadge(text: "Incompatible", tone: .danger))
        } else if RelayAdminDeviceDisplay.canUpdate(device, status: status) {
            badges.append(RelayAdminDeviceBadge(text: "Update available", tone: .accent))
        }
        return badges
    }

    static func liveFacts(_ info: RelayAdminDeviceInfo) -> [RelayAdminDeviceFact] {
        [
            RelayAdminDeviceFact(label: "Model", value: info.modelID ?? info.model ?? RelayAdminFormat.missing),
            RelayAdminDeviceFact(label: "iOS", value: info.iOSVersion ?? RelayAdminFormat.missing),
            RelayAdminDeviceFact(label: "Battery", value: info.battery ?? RelayAdminFormat.missing),
            RelayAdminDeviceFact(label: "Brightness", value: brightness(info.brightness)),
        ]
    }

    static func brightness(_ value: Double?) -> String {
        guard let value, value.isFinite else { return RelayAdminFormat.missing }
        return "\(Int((min(max(value, 0), 1) * 100).rounded()))%"
    }

    static func updateFacts(_ update: RelayAdminDeviceUpdateStatus) -> [RelayAdminDeviceFact] {
        let result: String = if let message = update.message, !message.isEmpty {
            RelayAdminDeviceDisplay.readable(message)
        } else {
            update.terminal ? "Finished" : "In progress"
        }
        let failed = update.phase.contains("fail") || update.phase.contains("rollback") || update.phase.contains("rolled_back")
        return [
            RelayAdminDeviceFact(label: "Phase", value: RelayAdminFormat.deviceUpdatePhase(update.phase),
                                 tone: failed ? .danger : (update.terminal ? .success : nil)),
            RelayAdminDeviceFact(label: "Target", value: update.toVersion ?? RelayAdminFormat.missing, isMonospaced: update.toVersion != nil),
            RelayAdminDeviceFact(label: "Previous", value: update.fromVersion ?? RelayAdminFormat.missing, isMonospaced: update.fromVersion != nil),
            RelayAdminDeviceFact(label: "Result", value: result),
        ]
    }
}

// MARK: - Diagnostics

/// The diagnostics screen: hardware, system and identity from the live
/// info, then every category the device reports, as reported.
struct RelayAdminDeviceDiagnosticsState: Equatable {
    struct Group: Equatable {
        let id: String
        let title: String
        let facts: [RelayAdminDeviceFact]
    }

    let hardware: Group
    let system: Group
    /// Nil when the device reports no identifiers.
    let identity: Group?

    init(info: RelayAdminDeviceInfo) {
        hardware = Group(id: "hardware", title: "Hardware", facts: [
            RelayAdminDeviceFact(label: "Model", value: info.modelID ?? info.model ?? RelayAdminFormat.missing),
            RelayAdminDeviceFact(label: "CPU", value: info.cpu ?? RelayAdminFormat.missing),
            RelayAdminDeviceFact(label: "Memory", value: info.memory ?? RelayAdminFormat.missing),
            RelayAdminDeviceFact(label: "Storage", value: info.storage ?? RelayAdminFormat.missing),
        ])
        let iOS = info.iOSVersion.map { version in info.build.map { "\(version) (\($0))" } ?? version } ?? RelayAdminFormat.missing
        system = Group(id: "system", title: "System", facts: [
            RelayAdminDeviceFact(label: "iOS", value: iOS),
            RelayAdminDeviceFact(label: "Uptime", value: info.uptime ?? RelayAdminFormat.missing),
            RelayAdminDeviceFact(label: "Brightness", value: RelayAdminDeviceDetailState.brightness(info.brightness)),
        ])
        let identifiers: [(String, String?)] = [("UDID", info.udid), ("Serial", info.serial), ("IMEI", info.imei)]
        let identity = identifiers.compactMap { label, value -> RelayAdminDeviceFact? in
            guard let value, !value.isEmpty else { return nil }
            return RelayAdminDeviceFact(label: label, value: value, isMonospaced: true, isCopyable: true)
        }
        self.identity = identity.isEmpty ? nil : Group(id: "identity", title: "Identity", facts: identity)
    }

    /// Reported categories with stable ids; a repeated title keeps its own group.
    static func categories(_ diagnostics: RelayAdminDiagnostics) -> [Group] {
        var seen: [String: Int] = [:]
        return diagnostics.categories.map { category in
            let count = seen[category.title, default: 0]
            seen[category.title] = count + 1
            return Group(id: "category-\(category.title)-\(count)", title: category.title,
                         facts: category.fields.map { RelayAdminDeviceFact(label: $0.label, value: $0.value.isEmpty ? RelayAdminFormat.missing : $0.value) })
        }
    }

    static func copiedToast(label: String) -> AdminToast { AdminToast(title: "\(label) copied") }
}

// MARK: - Local network access

/// The two local access modes and their copy.
enum RelayAdminLocalAccessChoice: String, CaseIterable, Equatable, Sendable {
    /// Port 8080 accepts trusted LAN clients.
    case lanAndRelay
    /// Port 8080 listens only inside the device.
    case relayOnly

    init(enabled: Bool) {
        self = enabled ? .lanAndRelay : .relayOnly
    }

    var enabled: Bool { self == .lanAndRelay }

    var title: String {
        switch self {
        case .lanAndRelay: "LAN + Relay"
        case .relayOnly: "Relay only"
        }
    }

    var detail: String {
        switch self {
        case .lanAndRelay: "Port 8080 accepts trusted LAN clients."
        case .relayOnly: "Port 8080 listens only inside the device."
        }
    }
}

enum RelayAdminLocalAccessCopy {
    static let title = "Local network access"

    static func message(name: String) -> String {
        "Choose how “\(name)” accepts direct connections. Relay access remains available in both modes."
    }

    static let relayOnlyWarning = "Direct Wi-Fi and USB browser connections will stop working. Keep relay access and SSH recovery available before applying this mode."

    static let currentUnknown = "The current mode could not be read. Applying sets the mode you choose."

    static func toast(for choice: RelayAdminLocalAccessChoice) -> AdminToast {
        switch choice {
        case .lanAndRelay: AdminToast(title: "LAN access enabled; device is reconnecting")
        case .relayOnly: AdminToast(title: "Relay-only mode enabled; device is reconnecting")
        }
    }

    /// The device refuses Relay only while it has no approved relay
    /// connection, so turning off LAN can never lock the owner out.
    static func approvedRelayRequired(name: String) -> String {
        "“\(name)” keeps LAN access on until its own connection to an approved relay is working, so turning it off cannot lock you out. Check the device’s relay connection, then try again."
    }

    /// Whether Apply changes anything. An unknown current mode always applies.
    static func applyChangesMode(current: RelayAdminLocalAccessChoice?, selected: RelayAdminLocalAccessChoice) -> Bool {
        current != selected
    }

    /// The current mode as a short detail for the action row.
    static func modeSummary(_ access: RelayAdminLocalAccess?) -> String? {
        guard let access else { return nil }
        let mode = RelayAdminLocalAccessChoice(enabled: access.enabled).title
        return access.restarting ? "\(mode) · reconnecting" : mode
    }
}
