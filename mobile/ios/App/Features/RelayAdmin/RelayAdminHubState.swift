import Foundation
import RctlClient

/// What the hub reads from the stores, captured in one value.
struct RelayAdminHubSnapshot: Equatable {
    var context: RelayAdminContext?
    var status: RelayAdminResource<RelayAdminStatus> = .idle
    var devices: RelayAdminResource<[RelayAdminDevice]> = .idle
    var updates: RelayAdminResource<RelayAdminHostUpdates> = .idle
    var enrollments: [RelayAdminEnrollment]?
    var controllers: [RelayAdminController]?
    var guests: [RelayAdminGuestGrant]?
    var sessions: [RelayAdminBrowserSession]?
    var now = Date()
}

/// The hub's display values: identity, attention items and the section list
/// with trailing counts. A pure function of the snapshot (unit-tested).
struct RelayAdminHubState: Equatable {
    struct Attention: Equatable, Identifiable {
        let id: String
        let title: String
        let detail: String
        let glyph: RCIconGlyph
        let tone: RelayAdminTone
        /// Where the row leads.
        let section: RelayAdminSection
    }

    enum Trailing: Equatable {
        case none
        case value(String)
        case badge(String, RelayAdminTone)
    }

    struct Row: Equatable {
        let section: RelayAdminSection
        let trailing: Trailing
    }

    var title = "Relay"
    var subtitle: String
    /// Shown once the reads they depend on have settled, so items arrive in
    /// one change instead of one by one.
    var attention: [Attention]
    var attentionSettled: Bool
    var rows: [Row]
    var footer: String

    init(_ snapshot: RelayAdminHubSnapshot) {
        let status = snapshot.status.value
        let devices = snapshot.devices.value
        let updates = snapshot.updates.value
        let host = snapshot.context?.host ?? "Relay"

        let statusLine: String
        if let status {
            statusLine = "Version \(status.version) · up \(RelayAdminFormat.uptime(status.uptimeSeconds)) · protocol \(status.protocolMajor).\(status.protocolMinor)"
        } else if snapshot.status.failure != nil {
            statusLine = "Relay status unavailable"
        } else {
            statusLine = "Loading relay status…"
        }
        subtitle = "\(host)\n\(statusLine)"

        attention = Self.attention(status: status, devices: devices, updates: updates)
        attentionSettled = Self.settled(snapshot.status) && Self.settled(snapshot.devices) && Self.settled(snapshot.updates)
        rows = RelayAdminSection.hubOrder.map { Row(section: $0, trailing: Self.trailing(for: $0, snapshot: snapshot)) }
        let name = snapshot.context?.controllerName ?? "this phone"
        footer = "Paired as \(name). Every change made here is recorded in Activity."
    }

    private static func settled<Value>(_ resource: RelayAdminResource<Value>) -> Bool {
        resource.hasValue || resource.failure != nil
    }

    static func attention(status: RelayAdminStatus?, devices: [RelayAdminDevice]?, updates: RelayAdminHostUpdates?) -> [Attention] {
        var items: [Attention] = []
        let pendingDevices = devices?.filter { $0.status == .pending }
        let pending = pendingDevices?.count ?? status?.devicesPending ?? 0
        if pending > 0 {
            items.append(Attention(id: "pending", title: "\(RelayAdminFormat.plural(pending, "device")) awaiting approval",
                                   detail: pendingDetail(pending: pending, offline: pendingDevices?.filter { !$0.online }.count ?? 0),
                                   glyph: .shieldAlert, tone: .signal, section: .devices))
        }
        if let devices, let status {
            let updatable = devices.filter { RelayAdminDeviceRules.canUpdate($0, status: status) }
            if !updatable.isEmpty {
                let targets = Set(updatable.compactMap { RelayAdminDeviceRules.updateTarget(for: $0, status: status).version })
                let detail = targets.count == 1 ? "Version \(targets.first!) is ready" : "Newer versions are ready"
                items.append(Attention(id: "device-updates", title: "\(RelayAdminFormat.plural(updatable.count, "device")) can be updated",
                                       detail: detail, glyph: .download, tone: .signal, section: .devices))
            }
        }
        if let devices {
            let incompatible = devices.filter { !$0.compatible && $0.status != .revoked }.count
            if incompatible > 0 {
                items.append(Attention(id: "incompatible", title: "\(RelayAdminFormat.plural(incompatible, "device")) cannot connect",
                                       detail: "Protocol no longer supported",
                                       glyph: .triangleAlert, tone: .danger, section: .devices))
            }
        }
        if let updates {
            if updates.phase.isBusy {
                items.append(Attention(id: "relay-update", title: "Relay update in progress",
                                       detail: RelayAdminFormat.hostUpdatePhase(updates.phase), glyph: .download, tone: .signal, section: .updates))
            } else if updates.available, let latest = updates.latest {
                items.append(Attention(id: "relay-update", title: "Relay update available",
                                       detail: "\(latest) · installed \(updates.installed)", glyph: .download, tone: .signal, section: .updates))
            }
        }
        return items
    }

    /// Offline devices cannot be approved (they take their credential at
    /// approval), so the item says what the owner has to do first.
    private static func pendingDetail(pending: Int, offline: Int) -> String {
        if offline == 0 { return "Review them in Devices" }
        if offline == pending { return pending == 1 ? "Offline · turn it on to approve it" : "Offline · turn them on to approve them" }
        return "\(pending - offline) ready to approve · \(offline) offline"
    }

    static func trailing(for section: RelayAdminSection, snapshot: RelayAdminHubSnapshot) -> Trailing {
        let status = snapshot.status.value
        switch section {
        case .overview:
            return status.map { .value($0.version) } ?? .none
        case .devices:
            let devices = snapshot.devices.value
            let pending = devices.map { $0.filter { $0.status == .pending }.count } ?? status?.devicesPending ?? 0
            if pending > 0 { return .badge("\(pending) pending", .signal) }
            if let total = devices?.count ?? status?.devicesTotal { return .value(String(total)) }
            return .none
        case .enrollment:
            return snapshot.enrollments.map { .value(String($0.filter(\.isActive).count)) } ?? .none
        case .controllers:
            return snapshot.controllers.map { .value(String($0.filter(\.isActive).count)) } ?? .none
        case .guests:
            return snapshot.guests.map { .value(String($0.filter(\.status.isLive).count)) } ?? .none
        case .sessions:
            if let count = snapshot.sessions?.count ?? status?.sessions { return .value(String(count)) }
            return .none
        case .activity:
            return .none
        case .updates:
            guard let updates = snapshot.updates.value else { return .none }
            if updates.phase.isBusy { return .badge("Updating", .signal) }
            if updates.available { return .badge("Available", .signal) }
            return .value(updates.installed)
        }
    }
}
