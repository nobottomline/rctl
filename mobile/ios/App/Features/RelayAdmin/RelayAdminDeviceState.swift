import Foundation
import RctlClient

// Display rules for relay devices, shared by the Devices list, the device
// detail, its menus and sheets. Pure functions of their inputs (pass `now`,
// `locale` and `timeZone`), so every rule is unit-tested without UIKit.

/// Tone of a device fact or badge; screens map it to design-system tones.
enum RelayAdminDeviceTone: Equatable, Sendable {
    case neutral, success, attention, danger, accent
}

/// A short status shown as text in a badge, never by color alone.
struct RelayAdminDeviceBadge: Equatable, Sendable {
    var text: String
    var tone: RelayAdminDeviceTone
}

enum RelayAdminDeviceDisplay {
    /// The release the device reports: its package when known, else the daemon.
    static func version(of device: RelayAdminDevice) -> String? {
        device.packageVersion ?? device.daemonVersion
    }

    /// "rctl 0.4.2", or "Legacy version" for daemons that predate versioning.
    static func versionText(of device: RelayAdminDevice) -> String {
        version(of: device).map { "rctl \($0)" } ?? "Legacy version"
    }

    /// The release the relay installs on this device's lane, when it has a
    /// fixed one (a custom catalog has no single version).
    static func updateTarget(for device: RelayAdminDevice, status: RelayAdminStatus?) -> String? {
        guard let status else { return nil }
        let target = RelayAdminDeviceRules.updateTarget(for: device, status: status)
        return target.configured ? target.version : nil
    }

    /// The device can take an update remotely right now.
    static func canUpdate(_ device: RelayAdminDevice, status: RelayAdminStatus?) -> Bool {
        guard let status else { return false }
        return RelayAdminDeviceRules.canUpdate(device, status: status)
    }

    /// The device runs an older release than the relay's target but cannot
    /// install it from here: it lacks the transactional updater, or it still
    /// talks through the legacy bridge. The owner updates it with a package.
    static func needsManualUpdate(_ device: RelayAdminDevice, status: RelayAdminStatus?) -> Bool {
        guard device.status == .approved, device.compatible else { return false }
        if device.legacyProtocol { return true }
        guard !device.supports(RelayAdminDevice.transactionalUpdateFeature),
              let target = updateTarget(for: device, status: status),
              let current = version(of: device) else { return false }
        return isRelease(current, olderThan: target)
    }

    /// The device runs something older than `target`; an unknown version
    /// counts as behind. The relay always sends `update_available`, but it
    /// only computes it for a connected, compatible device with the
    /// transactional updater and sends false for every other device, so only
    /// then does its answer settle the question.
    static func isBehind(_ device: RelayAdminDevice, target: String) -> Bool {
        if device.updateAvailable == true { return true }
        if device.updateAvailable == false, device.online, device.compatible,
           device.supports(RelayAdminDevice.transactionalUpdateFeature) {
            return false
        }
        guard let current = version(of: device) else { return true }
        return isRelease(current, olderThan: target)
    }

    /// Numeric comparison of dotted releases ("0.4.10" is newer than "0.4.9").
    /// Releases that do not parse compare as different, so a mismatch is
    /// still reported.
    static func isRelease(_ current: String, olderThan target: String) -> Bool {
        func parts(_ release: String) -> [Int]? {
            let core = release.split(separator: "-", maxSplits: 1).first.map(String.init) ?? release
            let numbers = core.split(separator: ".").map { Int($0) }
            guard !numbers.isEmpty, !numbers.contains(nil) else { return nil }
            return numbers.compactMap { $0 }
        }
        guard let lhs = parts(current), let rhs = parts(target) else { return current != target }
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    // MARK: Status

    /// One status per device, in priority order: pending, revoked,
    /// incompatible, offline, update available, online.
    static func badge(for device: RelayAdminDevice, status: RelayAdminStatus?) -> RelayAdminDeviceBadge {
        switch device.status {
        case .pending:
            return RelayAdminDeviceBadge(text: "Pending", tone: .attention)
        case .revoked:
            return RelayAdminDeviceBadge(text: "Revoked", tone: .danger)
        case let .unrecognized(raw):
            return RelayAdminDeviceBadge(text: raw.isEmpty ? "Unknown" : RelayAdminFormat.humanize(raw), tone: .neutral)
        case .approved:
            if !device.compatible { return RelayAdminDeviceBadge(text: "Incompatible", tone: .danger) }
            if !device.online { return RelayAdminDeviceBadge(text: "Offline", tone: .neutral) }
            if canUpdate(device, status: status) { return RelayAdminDeviceBadge(text: "Update available", tone: .accent) }
            return RelayAdminDeviceBadge(text: "Online", tone: .success)
        }
    }

    /// The relay's account of why a device cannot connect, as a sentence.
    /// The relay stores a snake_case code; demo and older relays may send text.
    static func incompatibilityReason(_ device: RelayAdminDevice) -> String {
        let protocolText = device.protocolMajor.map { "protocol \($0).\(device.protocolMinor ?? 0)" }
        switch device.compatibilityError {
        case "protocol_major_mismatch", nil, "":
            if let protocolText { return "Uses \(protocolText), which this relay does not support." }
            return "Uses a protocol this relay does not support."
        case let .some(code) where isCode(code):
            return "Not compatible with this relay."
        case let .some(text):
            return text
        }
    }

    static func isCode(_ text: String) -> Bool {
        var iterator = text.utf8.makeIterator()
        guard let first = iterator.next(), first >= 0x61 && first <= 0x7A else { return false }
        while let byte = iterator.next() {
            if !((byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x5F) {
                return false
            }
        }
        return true
    }

    /// "Last seen 3h ago", or "Never connected".
    static func lastSeenText(_ device: RelayAdminDevice, now: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let seen = device.lastSeenAt, seen > 0 else { return "Never connected" }
        return "Last seen \(RelayAdminFormat.relative(seen, now: now, locale: locale, timeZone: timeZone))"
    }

    /// Text values the relay or device send as codes ("verification_failed")
    /// read as words; sentences pass through.
    static func readable(_ text: String) -> String {
        isCode(text) ? RelayAdminFormat.humanize(text) : text
    }
}

// MARK: - Devices list

/// One row of the Devices list.
struct RelayAdminDeviceRowState: Equatable {
    enum Group: String, CaseIterable, Equatable {
        case pending, approved, revoked, other
    }

    let id: String
    let name: String
    let group: Group
    /// Primary fact: version, "Needs update", the incompatibility or last seen.
    let detail: String
    /// Secondary fact after " · "; it gives way first when space runs out.
    let detailAccessory: String?
    let badge: RelayAdminDeviceBadge
    let isOnline: Bool
    /// Revoked devices read as inactive.
    let appearsEnabled: Bool

    init(device: RelayAdminDevice, status: RelayAdminStatus?, now: Date, locale: Locale = .current, timeZone: TimeZone = .current) {
        id = device.id
        name = device.name
        isOnline = device.online
        badge = RelayAdminDeviceDisplay.badge(for: device, status: status)
        func relative(_ seconds: Int64?) -> String {
            RelayAdminFormat.relative(seconds, now: now, locale: locale, timeZone: timeZone)
        }
        func lastSeen() -> String {
            RelayAdminDeviceDisplay.lastSeenText(device, now: now, locale: locale, timeZone: timeZone)
        }
        switch device.status {
        case .pending:
            group = .pending
            appearsEnabled = true
            if device.online {
                detail = "Online"
                detailAccessory = device.createdAt > 0 ? "enrolled \(relative(device.createdAt))" : nil
            } else {
                detail = "Offline"
                detailAccessory = device.lastSeenAt.map { "last seen \(relative($0))" }
            }
        case .revoked:
            group = .revoked
            appearsEnabled = false
            detail = device.revokedAt.map { "Revoked \(relative($0))" } ?? lastSeen()
            detailAccessory = nil
        case .unrecognized:
            group = .other
            appearsEnabled = false
            detail = lastSeen()
            detailAccessory = nil
        case .approved:
            group = .approved
            appearsEnabled = true
            if !device.compatible {
                detail = device.protocolMajor.map { "Protocol \($0).\(device.protocolMinor ?? 0) not supported" } ?? "Protocol not supported"
                detailAccessory = device.online ? nil : lastSeen().lowercasedFirst
            } else if !device.online {
                detail = lastSeen()
                detailAccessory = RelayAdminDeviceDisplay.version(of: device).map { "rctl \($0)" }
            } else if RelayAdminDeviceDisplay.canUpdate(device, status: status) {
                // The badge says "Update available"; the line says from what to what.
                let target = RelayAdminDeviceDisplay.updateTarget(for: device, status: status)
                detail = target.map { "\(RelayAdminDeviceDisplay.versionText(of: device)) → \($0)" } ?? RelayAdminDeviceDisplay.versionText(of: device)
                detailAccessory = nil
            } else if RelayAdminDeviceDisplay.needsManualUpdate(device, status: status) {
                detail = "Needs update"
                detailAccessory = device.legacyProtocol ? "legacy bridge" : RelayAdminDeviceDisplay.versionText(of: device)
            } else {
                detail = RelayAdminDeviceDisplay.versionText(of: device)
                detailAccessory = nil
            }
        }
    }
}

/// A notice above the groups.
struct RelayAdminDevicesBanner: Equatable {
    enum Kind: String, Equatable { case pending, incompatible, legacy }

    let kind: Kind
    let text: String
    let tone: RelayAdminDeviceTone
}

/// A titled group of rows.
struct RelayAdminDevicesGroupState: Equatable {
    let group: RelayAdminDeviceRowState.Group
    let title: String
    let subtitle: String
    let rows: [RelayAdminDeviceRowState]
}

/// Everything the Devices section shows, from the device list and the relay
/// status (update targets per lane).
struct RelayAdminDevicesState: Equatable {
    let banners: [RelayAdminDevicesBanner]
    /// Non-empty groups in display order: awaiting approval, approved, revoked.
    let groups: [RelayAdminDevicesGroupState]

    init(devices: [RelayAdminDevice], status: RelayAdminStatus?, now: Date, locale: Locale = .current, timeZone: TimeZone = .current) {
        var pending: [RelayAdminDeviceRowState] = []
        var approvedOnline: [RelayAdminDeviceRowState] = []
        var approvedOffline: [RelayAdminDeviceRowState] = []
        var revoked: [RelayAdminDeviceRowState] = []
        var other: [RelayAdminDeviceRowState] = []

        for device in devices {
            let row = RelayAdminDeviceRowState(device: device, status: status, now: now, locale: locale, timeZone: timeZone)
            switch row.group {
            case .pending:
                pending.append(row)
            case .approved:
                if row.isOnline { approvedOnline.append(row) } else { approvedOffline.append(row) }
            case .revoked:
                revoked.append(row)
            case .other:
                other.append(row)
            }
        }
        // Names first so rows keep their place across polls; ids break ties.
        func byName(_ lhs: RelayAdminDeviceRowState, _ rhs: RelayAdminDeviceRowState) -> Bool {
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
        pending.sort(by: byName)
        approvedOnline.sort(by: byName)
        approvedOffline.sort(by: byName)
        revoked.sort(by: byName)
        other.sort(by: byName)

        let onlineCount = approvedOnline.count
        var approved = approvedOnline
        approved.append(contentsOf: approvedOffline)

        var groups: [RelayAdminDevicesGroupState] = []
        groups.reserveCapacity(4)
        if !pending.isEmpty {
            groups.append(RelayAdminDevicesGroupState(group: .pending, title: "Awaiting approval",
                                                      subtitle: RelayAdminFormat.plural(pending.count, "device"), rows: pending))
        }
        if !approved.isEmpty {
            groups.append(RelayAdminDevicesGroupState(group: .approved, title: "Approved",
                                                      subtitle: "\(RelayAdminFormat.plural(approved.count, "device")) · \(onlineCount) online", rows: approved))
        }
        if !revoked.isEmpty {
            groups.append(RelayAdminDevicesGroupState(group: .revoked, title: "Revoked",
                                                      subtitle: RelayAdminFormat.plural(revoked.count, "device"), rows: revoked))
        }
        if !other.isEmpty {
            groups.append(RelayAdminDevicesGroupState(group: .other, title: "Other",
                                                      subtitle: RelayAdminFormat.plural(other.count, "device"), rows: other))
        }
        self.groups = groups
        banners = Self.banners(for: devices)
    }

    /// Pending approvals, rejected protocol versions, and devices still on
    /// the legacy bridge (only when nothing is rejected). Revoked devices
    /// cannot connect anyway and do not count.
    static func banners(for devices: [RelayAdminDevice]) -> [RelayAdminDevicesBanner] {
        var pending = 0
        var incompatible = 0
        var legacy = 0
        for device in devices where device.status != .revoked {
            if device.status == .pending { pending += 1 }
            if !device.compatible {
                incompatible += 1
            } else if device.legacyProtocol {
                legacy += 1
            }
        }
        var banners: [RelayAdminDevicesBanner] = []
        if pending > 0 {
            banners.append(RelayAdminDevicesBanner(kind: .pending, text: "\(RelayAdminFormat.plural(pending, "device")) awaiting approval", tone: .attention))
        }
        if incompatible > 0 {
            banners.append(RelayAdminDevicesBanner(kind: .incompatible,
                                                   text: "\(RelayAdminFormat.plural(incompatible, "device")) rejected: incompatible protocol version",
                                                   tone: .danger))
        } else if legacy > 0 {
            banners.append(RelayAdminDevicesBanner(kind: .legacy,
                                                   text: "\(RelayAdminFormat.plural(legacy, "device")) still \(legacy == 1 ? "uses" : "use") the legacy compatibility bridge",
                                                   tone: .neutral))
        }
        return banners
    }
}

// MARK: - Actions

/// Device actions offered by the list's row menu, with the browser admin's
/// availability rules.
enum RelayAdminDeviceAction: String, CaseIterable, Equatable, Sendable {
    case details, approve, revoke, localAccess, update, copyID, delete

    var title: String {
        switch self {
        case .details: "View details"
        case .approve: "Approve device"
        case .revoke: "Revoke access"
        case .localAccess: "Local network access…"
        case .update: "Update device…"
        case .copyID: "Copy device ID"
        case .delete: "Delete device"
        }
    }

    var isDestructive: Bool { self == .revoke || self == .delete }

    /// Why an offered action cannot run right now (shown disabled with this
    /// line), or nil when it can.
    func unavailableReason(for device: RelayAdminDevice) -> String? {
        self == .approve && !RelayAdminDeviceRules.canApprove(device) ? RelayAdminDeviceCopy.approvalNeedsConnectionShort : nil
    }

    /// In order: details, approve (pending), revoke (approved), local network
    /// access (approved, online, compatible, policy feature), update (the
    /// relay has a newer release for the device's lane and it can install it),
    /// copy ID, delete.
    static func available(for device: RelayAdminDevice, status: RelayAdminStatus?) -> [RelayAdminDeviceAction] {
        var actions: [RelayAdminDeviceAction] = [.details]
        if device.status == .pending { actions.append(.approve) }
        if device.status == .approved { actions.append(.revoke) }
        if RelayAdminDeviceRules.canChangeLocalAccess(device) { actions.append(.localAccess) }
        if RelayAdminDeviceDisplay.canUpdate(device, status: status) { actions.append(.update) }
        actions.append(contentsOf: [.copyID, .delete])
        return actions
    }
}

/// Actions on the device detail screen.
enum RelayAdminDeviceDetailAction: String, CaseIterable, Equatable, Sendable {
    case openRemote, approve, localAccess, update, respring, revoke, delete

    var title: String {
        switch self {
        case .openRemote: "Open remote control"
        case .approve: "Approve device"
        case .localAccess: "Local network access"
        case .update: "Update device"
        case .respring: "Restart SpringBoard"
        case .revoke: "Revoke access"
        case .delete: "Delete device"
        }
    }

    /// Shown beside the command while it runs.
    var progressTitle: String {
        switch self {
        case .openRemote: "Opening"
        case .approve: "Approving"
        case .localAccess: "Applying"
        case .update: "Starting"
        case .respring: "Restarting"
        case .revoke: "Revoking"
        case .delete: "Deleting"
        }
    }

    /// Respring, revoke and delete sit in the danger zone.
    var isDangerZone: Bool { self == .respring || self == .revoke || self == .delete }

    /// Why an offered action cannot run right now, or nil when it can.
    func unavailableReason(for device: RelayAdminDevice) -> String? {
        self == .approve && !RelayAdminDeviceRules.canApprove(device) ? RelayAdminDeviceCopy.approvalNeedsConnection : nil
    }

    var isDestructive: Bool { isDangerZone }

    /// `canOpenRemote` comes from this controller's own device list and
    /// scopes (see `RelayAdminDeviceRemoteAccess`).
    static func available(for device: RelayAdminDevice, status: RelayAdminStatus?, canOpenRemote: Bool) -> [RelayAdminDeviceDetailAction] {
        var actions: [RelayAdminDeviceDetailAction] = []
        let reachable = RelayAdminDeviceRules.isReachable(device)
        if canOpenRemote, reachable, device.compatible { actions.append(.openRemote) }
        if device.status == .pending { actions.append(.approve) }
        if RelayAdminDeviceRules.canChangeLocalAccess(device) { actions.append(.localAccess) }
        if RelayAdminDeviceDisplay.canUpdate(device, status: status) { actions.append(.update) }
        if reachable, device.compatible { actions.append(.respring) }
        if device.status == .approved { actions.append(.revoke) }
        actions.append(.delete)
        return actions
    }
}

/// Whether this phone can open a remote session to a device it administers:
/// administering a relay does not grant device access, so the device must
/// be in this controller's own list and the controller must hold `screen.view`.
enum RelayAdminDeviceRemoteAccess {
    static func canOpen(_ device: RelayAdminDevice, controllerDevices: [ControllerDevice], scopes: [ControllerScope]) -> Bool {
        guard RelayAdminDeviceRules.isReachable(device), device.compatible, scopes.contains(.screenView),
              let own = controllerDevices.first(where: { $0.id == device.id }) else { return false }
        return own.online && own.compatible && own.supportsNativeControllerSessions
    }
}

// MARK: - Copy

/// Confirmations, device-owner prompts and toasts for device actions. The
/// target is always named in full.
enum RelayAdminDeviceCopy {
    static func approveConfirmation(name: String) -> AdminConfirmation {
        AdminConfirmation(title: "Approve device?",
                          message: "“\(name)” will connect through the relay, and controllers with access to it can start sessions.",
                          actionTitle: "Approve device", glyph: .badgeCheck, isDestructive: false)
    }

    static func revokeConfirmation(name: String) -> AdminConfirmation {
        AdminConfirmation(title: "Revoke device access?",
                          message: "“\(name)” will be disconnected and blocked from the relay. A revoked device can’t be re-approved — restoring it needs a fresh enrollment.",
                          actionTitle: "Revoke access")
    }

    static func deleteConfirmation(name: String) -> AdminConfirmation {
        AdminConfirmation(title: "Delete device?",
                          message: "“\(name)” will be removed from the relay. If it reconnects it will need a fresh enrollment.",
                          actionTitle: "Delete device", glyph: .trash2)
    }

    static func updateConfirmation(name: String) -> AdminConfirmation {
        AdminConfirmation(title: "Update device?",
                          message: "“\(name)” will download a signed release, preserve its relay identity, reinstall cleanly, and roll back automatically if verification fails.",
                          actionTitle: "Start update", glyph: .download, isDestructive: false)
    }

    static func respringConfirmation(name: String) -> AdminConfirmation {
        AdminConfirmation(title: "Restart SpringBoard?",
                          message: "Every open app on “\(name)” will close and the device returns to its Lock Screen. Remote sessions reconnect when it is back.",
                          actionTitle: "Restart SpringBoard", glyph: .rotateCcw)
    }

    /// A pending device receives its credential when it is approved, so it
    /// must be connected then (see `RelayAdminDeviceRules.canApprove`).
    static let approvalNeedsConnection = "Turn the device on and connect it to the relay to approve it — it receives its credential at approval."
    /// The same for a menu line, which has room for two short lines.
    static let approvalNeedsConnectionShort = "Turn it on and connect it first. It receives its credential at approval."

    // Device-owner prompts complete "rctl needs to …".
    static func approveReason(name: String) -> String { "approve “\(name)”" }
    static func updateReason(name: String) -> String { "update “\(name)”" }
    static func respringReason(name: String) -> String { "restart SpringBoard on “\(name)”" }
    static func localAccessReason(name: String) -> String { "change local network access on “\(name)”" }

    static func approvedToast(name: String) -> AdminToast { AdminToast(title: "\(name) approved") }
    static func revokedToast(name: String) -> AdminToast { AdminToast(title: "\(name) access revoked") }
    static func deletedToast(name: String) -> AdminToast { AdminToast(title: "\(name) deleted") }
    static func updateStartedToast(name: String) -> AdminToast {
        AdminToast(title: "Update started", message: "\(name) reconnects when the update finishes.")
    }

    static func respringToast(name: String) -> AdminToast {
        AdminToast(title: "SpringBoard restarting", message: "\(name) will be back in a few seconds.")
    }

    static let copiedIDToast = AdminToast(title: "Device ID copied")
}

private extension String {
    var lowercasedFirst: String {
        guard let first else { return self }
        return first.lowercased() + dropFirst()
    }
}
