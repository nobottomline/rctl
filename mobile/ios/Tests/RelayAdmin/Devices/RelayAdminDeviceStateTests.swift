import RctlClient
import XCTest
@testable import Rctl

/// Display rules for relay devices: status, row lines, grouping, notices,
/// action availability and copy. Pure values, no UIKit.
final class RelayAdminDeviceStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let posix = Locale(identifier: "en_US_POSIX")

    private func ago(_ seconds: TimeInterval) -> Int64 { Int64(now.timeIntervalSince1970 - seconds) }

    private static let modern = [RelayAdminDevice.transactionalUpdateFeature, RelayAdminDevice.localAccessPolicyFeature,
                                 RelayAdminDevice.guestSessionsFeature, "controller.scoped_sessions"]

    private func device(_ id: String = "dev-1", name: String = "Studio iPad", status: RelayAdminDeviceStatus = .approved,
                        online: Bool = true, version: String? = "0.4.2", features: [String] = modern) -> RelayAdminDevice {
        var device = RelayAdminDevice(id: id, name: name, status: status)
        device.online = online
        device.daemonVersion = version
        device.packageVersion = version
        device.features = features
        device.createdAt = ago(3_600)
        device.updatedAt = ago(120)
        device.lastSeenAt = ago(online ? 10 : 3 * 3_600)
        device.protocolMajor = 1
        device.protocolMinor = 6
        return device
    }

    private func relayStatus(target: String? = "0.4.2", rootlessTarget: String? = "0.4.2", configured: Bool = true) -> RelayAdminStatus {
        var status = RelayAdminStatus(version: "1.4.0")
        status.updateConfigured = configured
        status.updateTargetVersion = target
        status.rootlessUpdateConfigured = configured
        status.rootlessUpdateTargetVersion = rootlessTarget
        return status
    }

    // MARK: Status badges

    func testBadgeFollowsStatusThenCompatibilityThenConnectionThenUpdate() {
        let status = relayStatus()
        XCTAssertEqual(RelayAdminDeviceDisplay.badge(for: device(status: .pending), status: status), RelayAdminDeviceBadge(text: "Pending", tone: .attention))
        XCTAssertEqual(RelayAdminDeviceDisplay.badge(for: device(status: .revoked, online: false), status: status).text, "Revoked")
        var incompatible = device()
        incompatible.compatible = false
        XCTAssertEqual(RelayAdminDeviceDisplay.badge(for: incompatible, status: status), RelayAdminDeviceBadge(text: "Incompatible", tone: .danger))
        XCTAssertEqual(RelayAdminDeviceDisplay.badge(for: device(online: false, version: "0.4.0"), status: status).text, "Offline",
                       "An offline device cannot take an update, so it reads as offline")
        XCTAssertEqual(RelayAdminDeviceDisplay.badge(for: device(version: "0.4.0"), status: status), RelayAdminDeviceBadge(text: "Update available", tone: .accent))
        XCTAssertEqual(RelayAdminDeviceDisplay.badge(for: device(), status: status), RelayAdminDeviceBadge(text: "Online", tone: .success))
        XCTAssertEqual(RelayAdminDeviceDisplay.badge(for: device(version: "0.4.0"), status: nil).text, "Online",
                       "Without the relay status no update is claimed")
        XCTAssertEqual(RelayAdminDeviceDisplay.badge(for: device(status: .unrecognized("quarantined")), status: status).text, "Quarantined")
    }

    // MARK: Update rules

    func testUpdateUsesTheRootlessLaneForRootlessDevices() {
        let status = relayStatus(target: "0.4.2", rootlessTarget: "0.5.0")
        let rootless = device(version: "0.4.2", features: Self.modern + [RelayAdminDevice.rootlessUpdateFeature])
        XCTAssertTrue(RelayAdminDeviceDisplay.canUpdate(rootless, status: status), "The rootless lane has a newer release")
        XCTAssertEqual(RelayAdminDeviceDisplay.updateTarget(for: rootless, status: status), "0.5.0")
        XCTAssertFalse(RelayAdminDeviceDisplay.canUpdate(device(version: "0.4.2"), status: status), "The rootful lane is current")

        var rootlessOff = status
        rootlessOff.rootlessUpdateConfigured = false
        XCTAssertFalse(RelayAdminDeviceDisplay.canUpdate(rootless, status: rootlessOff), "An unconfigured lane offers nothing")
    }

    func testRelayAnswerWinsOverVersionComparison() {
        var current = device(version: "0.4.2")
        current.updateAvailable = true
        XCTAssertTrue(RelayAdminDeviceDisplay.canUpdate(current, status: relayStatus()))
        var behind = device(version: "0.4.0")
        behind.updateAvailable = false
        XCTAssertFalse(RelayAdminDeviceDisplay.canUpdate(behind, status: relayStatus()))
    }

    func testManualUpdateIsFlaggedOnlyForDevicesWithoutTheUpdater() {
        let status = relayStatus()
        XCTAssertTrue(RelayAdminDeviceDisplay.needsManualUpdate(device(version: "0.3.9", features: ["screen.webrtc"]), status: status))
        XCTAssertFalse(RelayAdminDeviceDisplay.needsManualUpdate(device(version: "0.4.2", features: ["screen.webrtc"]), status: status))
        XCTAssertFalse(RelayAdminDeviceDisplay.needsManualUpdate(device(version: "0.3.9"), status: status), "The updater handles it remotely")
        XCTAssertFalse(RelayAdminDeviceDisplay.needsManualUpdate(device(version: "0.3.9", features: []), status: relayStatus(configured: false)),
                       "Without a configured target nothing is claimed")
        var legacy = device(version: nil, features: [])
        legacy.legacyProtocol = true
        XCTAssertTrue(RelayAdminDeviceDisplay.needsManualUpdate(legacy, status: nil), "The legacy bridge always needs a package update")
    }

    func testReleaseComparisonIsNumeric() {
        XCTAssertTrue(RelayAdminDeviceDisplay.isRelease("0.4.9", olderThan: "0.4.10"))
        XCTAssertFalse(RelayAdminDeviceDisplay.isRelease("0.4.10", olderThan: "0.4.9"))
        XCTAssertFalse(RelayAdminDeviceDisplay.isRelease("0.4.2", olderThan: "0.4.2"))
        XCTAssertTrue(RelayAdminDeviceDisplay.isRelease("0.4", olderThan: "0.4.1"))
        XCTAssertTrue(RelayAdminDeviceDisplay.isRelease("0.4.2-beta", olderThan: "0.4.3"))
        XCTAssertTrue(RelayAdminDeviceDisplay.isRelease("custom", olderThan: "0.4.3"), "Unparseable releases report the mismatch")
    }

    // MARK: Rows

    func testRowLinesForEachState() {
        let status = relayStatus()
        func row(_ device: RelayAdminDevice) -> RelayAdminDeviceRowState {
            RelayAdminDeviceRowState(device: device, status: status, now: now, locale: posix, timeZone: utc)
        }
        let online = row(device())
        XCTAssertEqual(online.detail, "rctl 0.4.2")
        XCTAssertNil(online.detailAccessory)

        let update = row(device(version: "0.4.1"))
        XCTAssertEqual(update.detail, "rctl 0.4.1 → 0.4.2")
        XCTAssertEqual(update.badge.text, "Update available")

        let manual = row(device(version: "0.3.0", features: ["screen.webrtc"]))
        XCTAssertEqual(manual.detail, "Needs update")
        XCTAssertEqual(manual.detailAccessory, "rctl 0.3.0")

        let offline = row(device(online: false))
        XCTAssertEqual(offline.detail, "Last seen 3h ago")
        XCTAssertEqual(offline.detailAccessory, "rctl 0.4.2")

        var never = device(online: false)
        never.lastSeenAt = nil
        XCTAssertEqual(row(never).detail, "Never connected")

        var incompatible = device()
        incompatible.compatible = false
        incompatible.protocolMajor = 0
        incompatible.protocolMinor = 9
        XCTAssertEqual(row(incompatible).detail, "Protocol 0.9 not supported")

        let pending = row(device(status: .pending))
        XCTAssertEqual(pending.detail, "Online")
        XCTAssertEqual(pending.detailAccessory, "enrolled 1h ago")
        XCTAssertEqual(pending.group, .pending)

        var revoked = device(status: .revoked, online: false)
        revoked.revokedAt = ago(2 * 86_400)
        let revokedRow = row(revoked)
        XCTAssertEqual(revokedRow.detail, "Revoked 2d ago")
        XCTAssertFalse(revokedRow.appearsEnabled, "Revoked devices read as inactive")
        XCTAssertEqual(revokedRow.group, .revoked)

        var legacy = device(version: nil, features: [])
        legacy.legacyProtocol = true
        XCTAssertEqual(row(legacy).detail, "Needs update")
        XCTAssertEqual(row(legacy).detailAccessory, "legacy bridge")
        XCTAssertEqual(RelayAdminDeviceRowState(device: device(version: nil), status: nil, now: now).detail, "Legacy version")
        XCTAssertEqual(row(device(version: nil)).detail, "Legacy version → 0.4.2", "An unversioned daemon with the updater can take the release")
    }

    func testGroupsOrderApprovedOnlineFirstAndSortByName() {
        let devices = [
            device("a", name: "Zebra iPad", online: false),
            device("b", name: "alpha iPad", online: true),
            device("c", name: "Mid iPad", online: true),
            device("d", name: "Hall iPad", status: .pending),
            device("e", name: "Lent iPad", status: .revoked, online: false),
            device("f", name: "Beta iPad", online: false),
        ]
        let state = RelayAdminDevicesState(devices: devices, status: relayStatus(), now: now, locale: posix, timeZone: utc)
        XCTAssertEqual(state.groups.map(\.title), ["Awaiting approval", "Approved", "Revoked"])
        XCTAssertEqual(state.groups[1].rows.map(\.id), ["b", "c", "f", "a"], "Online first, then offline, each by name")
        XCTAssertEqual(state.groups[1].subtitle, "4 devices · 2 online")
        XCTAssertEqual(state.groups[0].subtitle, "1 device")
    }

    func testEmptyGroupsAreLeftOut() {
        let state = RelayAdminDevicesState(devices: [device()], status: nil, now: now)
        XCTAssertEqual(state.groups.map(\.group), [.approved])
        XCTAssertTrue(RelayAdminDevicesState(devices: [], status: nil, now: now).groups.isEmpty)
    }

    func testLongNamesAreKeptWhole() {
        let name = String(repeating: "Conference room iPad Pro ", count: 3) + "east wing"
        let row = RelayAdminDeviceRowState(device: device(name: name), status: nil, now: now)
        XCTAssertEqual(row.name, name, "Truncation is the row's job, not the state's")
    }

    // MARK: Banners

    func testBannersFollowTheBrowserRules() {
        var incompatible = device("x")
        incompatible.compatible = false
        var legacy = device("y")
        legacy.legacyProtocol = true
        let pending = [device("p1", status: .pending), device("p2", status: .pending)]

        let all = RelayAdminDevicesState.banners(for: pending + [incompatible, legacy])
        XCTAssertEqual(all.map(\.kind), [.pending, .incompatible], "The legacy notice gives way to the rejection notice")
        XCTAssertEqual(all[0].text, "2 devices awaiting approval")
        XCTAssertEqual(all[1].text, "1 device rejected: incompatible protocol version")
        XCTAssertEqual(all[1].tone, .danger)

        let legacyOnly = RelayAdminDevicesState.banners(for: [legacy, legacy])
        XCTAssertEqual(legacyOnly.map(\.text), ["2 devices still use the legacy compatibility bridge"])
        XCTAssertEqual(RelayAdminDevicesState.banners(for: [legacy]).map(\.text), ["1 device still uses the legacy compatibility bridge"])

        var revokedIncompatible = device("z", status: .revoked, online: false)
        revokedIncompatible.compatible = false
        XCTAssertTrue(RelayAdminDevicesState.banners(for: [revokedIncompatible, device()]).isEmpty, "Revoked devices cannot connect and do not count")
    }

    // MARK: Actions

    func testRowMenuMatchesTheBrowserActionSet() {
        let status = relayStatus()
        XCTAssertEqual(RelayAdminDeviceAction.available(for: device(status: .pending), status: status), [.details, .approve, .copyID, .delete])
        XCTAssertEqual(RelayAdminDeviceAction.available(for: device(version: "0.4.0"), status: status),
                       [.details, .revoke, .localAccess, .update, .copyID, .delete])
        XCTAssertEqual(RelayAdminDeviceAction.available(for: device(), status: status), [.details, .revoke, .localAccess, .copyID, .delete])
        XCTAssertEqual(RelayAdminDeviceAction.available(for: device(online: false, version: "0.4.0"), status: status), [.details, .revoke, .copyID, .delete],
                       "Offline devices cannot change local access or update")
        XCTAssertEqual(RelayAdminDeviceAction.available(for: device(features: []), status: status), [.details, .revoke, .copyID, .delete],
                       "Local access needs the policy feature")
        var incompatible = device(version: "0.4.0")
        incompatible.compatible = false
        XCTAssertEqual(RelayAdminDeviceAction.available(for: incompatible, status: status), [.details, .revoke, .copyID, .delete])
        XCTAssertEqual(RelayAdminDeviceAction.available(for: device(status: .revoked, online: false), status: status), [.details, .copyID, .delete])
        XCTAssertEqual(RelayAdminDeviceAction.allCases.filter(\.isDestructive), [.revoke, .delete])
    }

    /// The relay delivers a device's credential only at approval, so an
    /// offline pending device keeps Approve visible but unavailable.
    func testOnlyConnectedPendingDevicesCanBeApproved() {
        let offline = device(status: .pending, online: false)
        XCTAssertFalse(RelayAdminDeviceRules.canApprove(offline))
        XCTAssertTrue(RelayAdminDeviceRules.canApprove(device(status: .pending)))
        XCTAssertFalse(RelayAdminDeviceRules.canApprove(device()), "Approved devices are not approved again")
        XCTAssertEqual(RelayAdminDeviceAction.available(for: offline, status: relayStatus()), [.details, .approve, .copyID, .delete])
        XCTAssertEqual(RelayAdminDeviceAction.approve.unavailableReason(for: offline), RelayAdminDeviceCopy.approvalNeedsConnectionShort)
        XCTAssertNil(RelayAdminDeviceAction.approve.unavailableReason(for: device(status: .pending)))
        XCTAssertNil(RelayAdminDeviceAction.delete.unavailableReason(for: offline))
        XCTAssertEqual(RelayAdminDeviceDetailAction.available(for: offline, status: relayStatus(), canOpenRemote: true), [.approve, .delete])
        XCTAssertEqual(RelayAdminDeviceDetailAction.approve.unavailableReason(for: offline), RelayAdminDeviceCopy.approvalNeedsConnection)
        XCTAssertFalse(RelayAdminDeviceCopy.approvalNeedsConnection.contains("!"))
    }

    func testDetailActionsAddRemoteControlAndRespring() {
        let status = relayStatus()
        XCTAssertEqual(RelayAdminDeviceDetailAction.available(for: device(version: "0.4.0"), status: status, canOpenRemote: true),
                       [.openRemote, .localAccess, .update, .respring, .revoke, .delete])
        XCTAssertEqual(RelayAdminDeviceDetailAction.available(for: device(), status: status, canOpenRemote: false),
                       [.localAccess, .respring, .revoke, .delete])
        XCTAssertEqual(RelayAdminDeviceDetailAction.available(for: device(status: .pending), status: status, canOpenRemote: true),
                       [.approve, .delete], "A pending device is neither controllable nor respringable")
        XCTAssertEqual(RelayAdminDeviceDetailAction.available(for: device(online: false), status: status, canOpenRemote: true),
                       [.revoke, .delete])
        XCTAssertEqual(RelayAdminDeviceDetailAction.allCases.filter(\.isDangerZone), [.respring, .revoke, .delete])
    }

    func testRemoteControlNeedsTheDeviceInThisControllersListAndScreenView() throws {
        let json = """
        {"id":"dev-1","name":"Studio iPad","status":"approved","online":true,"features":["controller.scoped_sessions"],"compatible":true}
        """
        let own = try JSONDecoder().decode(ControllerDevice.self, from: Data(json.utf8))
        XCTAssertTrue(RelayAdminDeviceRemoteAccess.canOpen(device(), controllerDevices: [own], scopes: [.screenView]))
        XCTAssertFalse(RelayAdminDeviceRemoteAccess.canOpen(device(), controllerDevices: [own], scopes: [.deviceControl]),
                       "Administering the relay does not grant screen access")
        XCTAssertFalse(RelayAdminDeviceRemoteAccess.canOpen(device(), controllerDevices: [], scopes: [.screenView]),
                       "The device must be in this controller's own list")
        XCTAssertFalse(RelayAdminDeviceRemoteAccess.canOpen(device(online: false), controllerDevices: [own], scopes: [.screenView]))
        XCTAssertFalse(RelayAdminDeviceRemoteAccess.canOpen(device(status: .pending), controllerDevices: [own], scopes: [.screenView]))
    }

    // MARK: Copy

    func testConfirmationsNameTheDeviceInFull() {
        let name = String(repeating: "Long name ", count: 8)
        for confirmation in [RelayAdminDeviceCopy.approveConfirmation(name: name), RelayAdminDeviceCopy.revokeConfirmation(name: name),
                             RelayAdminDeviceCopy.deleteConfirmation(name: name), RelayAdminDeviceCopy.updateConfirmation(name: name),
                             RelayAdminDeviceCopy.respringConfirmation(name: name)] {
            XCTAssertTrue(confirmation.message.contains("“\(name)”"), confirmation.title)
            XCTAssertFalse(confirmation.message.contains("!"))
        }
        XCTAssertEqual(RelayAdminDeviceCopy.deleteConfirmation(name: "Hall").message,
                       "“Hall” will be removed from the relay. If it reconnects it will need a fresh enrollment.")
        XCTAssertEqual(RelayAdminDeviceCopy.deleteConfirmation(name: "Hall").actionTitle, "Delete device")
        XCTAssertEqual(RelayAdminDeviceCopy.revokeConfirmation(name: "Hall").actionTitle, "Revoke access")
        XCTAssertEqual(RelayAdminDeviceCopy.updateConfirmation(name: "Hall").actionTitle, "Start update")
        XCTAssertFalse(RelayAdminDeviceCopy.approveConfirmation(name: "Hall").isDestructive, "Approval is not destructive")
        XCTAssertFalse(RelayAdminDeviceCopy.updateConfirmation(name: "Hall").isDestructive)
        XCTAssertTrue(RelayAdminDeviceCopy.revokeConfirmation(name: "Hall").isDestructive)
        XCTAssertTrue(RelayAdminDeviceCopy.respringConfirmation(name: "Hall").isDestructive)
        XCTAssertEqual(RelayAdminDeviceCopy.approveReason(name: "Hall"), "approve “Hall”")
        XCTAssertEqual(RelayAdminDeviceCopy.respringReason(name: "Hall"), "restart SpringBoard on “Hall”")
    }

    func testToasts() {
        XCTAssertEqual(RelayAdminDeviceCopy.approvedToast(name: "Hall").title, "Hall approved")
        XCTAssertEqual(RelayAdminDeviceCopy.revokedToast(name: "Hall").title, "Hall access revoked")
        XCTAssertEqual(RelayAdminDeviceCopy.deletedToast(name: "Hall").title, "Hall deleted")
        XCTAssertEqual(RelayAdminDeviceCopy.updateStartedToast(name: "Hall").title, "Update started")
        XCTAssertEqual(RelayAdminDeviceCopy.copiedIDToast.title, "Device ID copied")
        XCTAssertEqual(RelayAdminLocalAccessCopy.toast(for: .relayOnly).title, "Relay-only mode enabled; device is reconnecting")
        XCTAssertEqual(RelayAdminLocalAccessCopy.toast(for: .lanAndRelay).title, "LAN access enabled; device is reconnecting")
    }

    /// Device codes read as sentences from the central copy on every screen.
    func testDeviceFailuresReadAsSentences() {
        let refusal = RelayAdminFailure(ControllerClientError.http(status: 409, code: "approved_relay_required"))
        XCTAssertTrue(refusal.message.contains("approved relay"), "The device needs an approved relay before it turns off LAN")
        XCTAssertFalse(refusal.message.contains("_"))

        let mismatch = RelayAdminFailure(ControllerClientError.http(status: 409, code: "protocol_major_mismatch"))
        XCTAssertTrue(mismatch.message.contains("protocol"))
        XCTAssertFalse(mismatch.message.contains("_"))
        XCTAssertEqual(mismatch.accessibilityHint, "Relay code protocol major mismatch.")
    }

    func testIncompatibilityReasonNeverShowsACode() {
        var device = device()
        device.compatible = false
        device.compatibilityError = "protocol_major_mismatch"
        device.protocolMajor = 0
        device.protocolMinor = 9
        XCTAssertEqual(RelayAdminDeviceDisplay.incompatibilityReason(device), "Uses protocol 0.9, which this relay does not support.")
        device.compatibilityError = "some_future_code"
        XCTAssertEqual(RelayAdminDeviceDisplay.incompatibilityReason(device), "Not compatible with this relay.")
        device.compatibilityError = "Protocol 0.9 is no longer supported"
        XCTAssertEqual(RelayAdminDeviceDisplay.incompatibilityReason(device), "Protocol 0.9 is no longer supported")
    }

    // MARK: Local network access

    func testLocalAccessChoices() {
        XCTAssertEqual(RelayAdminLocalAccessChoice(enabled: true), .lanAndRelay)
        XCTAssertEqual(RelayAdminLocalAccessChoice(enabled: false), .relayOnly)
        XCTAssertEqual(RelayAdminLocalAccessChoice.lanAndRelay.title, "LAN + Relay")
        XCTAssertEqual(RelayAdminLocalAccessChoice.relayOnly.detail, "Port 8080 listens only inside the device.")
        XCTAssertFalse(RelayAdminLocalAccessCopy.applyChangesMode(current: .relayOnly, selected: .relayOnly), "Unchanged closes without a request")
        XCTAssertTrue(RelayAdminLocalAccessCopy.applyChangesMode(current: .lanAndRelay, selected: .relayOnly))
        XCTAssertTrue(RelayAdminLocalAccessCopy.applyChangesMode(current: nil, selected: .lanAndRelay), "An unknown mode always applies")
        XCTAssertTrue(RelayAdminLocalAccessCopy.message(name: "Hall").contains("“Hall”"))
        XCTAssertNil(RelayAdminLocalAccessCopy.modeSummary(nil))
        var restarting = RelayAdminLocalAccess(enabled: false)
        restarting.restarting = true
        XCTAssertEqual(RelayAdminLocalAccessCopy.modeSummary(restarting), "Relay only · reconnecting")
        XCTAssertEqual(RelayAdminLocalAccessCopy.modeSummary(RelayAdminLocalAccess(enabled: true)), "LAN + Relay")
    }
}
