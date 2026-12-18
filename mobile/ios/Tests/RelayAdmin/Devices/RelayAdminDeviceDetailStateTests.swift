import RctlClient
import XCTest
@testable import Rctl

/// The device detail and diagnostics view states: live info states, facts,
/// last update and identity.
final class RelayAdminDeviceDetailStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let posix = Locale(identifier: "en_US_POSIX")

    private func device(status: RelayAdminDeviceStatus = .approved, online: Bool = true) -> RelayAdminDevice {
        var device = RelayAdminDevice(id: "dev-0123456789abcdef", name: "Studio iPad", status: status)
        device.online = online
        device.daemonVersion = "0.4.2"
        device.packageVersion = "0.4.2"
        device.browserVersion = "0.4.2"
        device.protocolMajor = 1
        device.protocolMinor = 6
        device.features = [RelayAdminDevice.transactionalUpdateFeature, RelayAdminDevice.localAccessPolicyFeature]
        device.createdAt = 1_700_000_000
        device.approvedAt = status == .approved ? 1_700_000_600 : nil
        device.updatedAt = Int64(now.timeIntervalSince1970) - 300
        device.lastSeenAt = Int64(now.timeIntervalSince1970) - (online ? 5 : 7_200)
        return device
    }

    private var info: RelayAdminDeviceInfo {
        var info = RelayAdminDeviceInfo()
        info.model = "iPad (9th generation)"
        info.modelID = "iPad12,1"
        info.iOSVersion = "14.4"
        info.build = "18D52"
        info.battery = "82%"
        info.brightness = 0.625
        info.udid = "00008101-TEST0000"
        info.serial = "TESTSERIAL"
        return info
    }

    private func state(_ device: RelayAdminDevice, info: RelayAdminResource<RelayAdminDeviceInfo> = .idle,
                       update: RelayAdminDeviceUpdateStatus? = nil, status: RelayAdminStatus? = nil) -> RelayAdminDeviceDetailState {
        RelayAdminDeviceDetailState(device: device, status: status, info: info, updateStatus: update, canOpenRemote: false,
                                    now: now, locale: posix, timeZone: utc)
    }

    // MARK: Live

    func testLiveExplainsWhyItIsUnavailable() {
        XCTAssertEqual(state(device(status: .pending)).live, .notApproved)
        XCTAssertEqual(state(device(status: .pending)).live.message, "Approve the device to read live info.")
        XCTAssertEqual(state(device(online: false)).live.message, "Device is offline — live info unavailable.")
        XCTAssertEqual(state(device(status: .revoked, online: false)).live, .revoked, "A revoked device cannot be approved again")
        XCTAssertFalse(state(device(online: false)).canRefreshLive)
        XCTAssertEqual(state(device()).live, .loading)
        XCTAssertTrue(state(device()).canRefreshLive)
    }

    func testLiveFactsAndStaleness() {
        let loadedAt = now.addingTimeInterval(-90)
        let loaded = state(device(), info: .loaded(info, at: loadedAt))
        guard case let .loaded(facts, staleSince) = loaded.live else { return XCTFail("Expected facts") }
        XCTAssertEqual(facts.map(\.label), ["Model", "iOS", "Battery", "Brightness"])
        XCTAssertEqual(facts.map(\.value), ["iPad12,1", "14.4", "82%", "63%"])
        XCTAssertNil(staleSince)

        let failure = RelayAdminFailure(ControllerClientError.http(status: 504, code: "device_timeout"))
        let stale = state(device(), info: .failed(failure, previous: RelayAdminSnapshot(value: info, loadedAt: loadedAt)))
        guard case let .loaded(_, since) = stale.live else { return XCTFail("Stale values stay on screen") }
        XCTAssertEqual(since, loadedAt)

        let failed = state(device(), info: .failed(failure, previous: nil))
        XCTAssertEqual(failed.live.message, "Couldn’t reach the device. \(failure.message)")
        XCTAssertFalse(failed.live.message?.contains("device_timeout") ?? true, "Codes are never shown")
    }

    func testBrightnessIsClampedAndRounded() {
        XCTAssertEqual(RelayAdminDeviceDetailState.brightness(0.004), "0%")
        XCTAssertEqual(RelayAdminDeviceDetailState.brightness(1.4), "100%")
        XCTAssertEqual(RelayAdminDeviceDetailState.brightness(nil), RelayAdminFormat.missing)
        XCTAssertEqual(RelayAdminDeviceDetailState.brightness(.nan), RelayAdminFormat.missing)
    }

    // MARK: Header and facts

    func testBadgesNameStatusConnectionAndAttention() {
        XCTAssertEqual(state(device()).badges.map(\.text), ["Approved", "Online"])
        XCTAssertEqual(state(device(status: .pending, online: false)).badges.map(\.text), ["Pending", "Offline"])
        XCTAssertEqual(state(device(status: .revoked, online: false)).badges.map(\.text), ["Revoked"])
        var outdated = device()
        outdated.packageVersion = "0.4.0"
        var status = RelayAdminStatus(version: "1.4.0")
        status.updateConfigured = true
        status.updateTargetVersion = "0.4.2"
        XCTAssertEqual(state(outdated, status: status).badges.map(\.text), ["Approved", "Online", "Update available"])
        var incompatible = device()
        incompatible.compatible = false
        XCTAssertEqual(state(incompatible).badges.last, RelayAdminDeviceBadge(text: "Incompatible", tone: .danger))
    }

    func testRelayRecordCarriesTheFullCopyableID() {
        let record = state(device()).record
        XCTAssertEqual(record.first, RelayAdminDeviceFact(label: "Device ID", value: "dev-0123456789abcdef", isMonospaced: true, isCopyable: true))
        XCTAssertEqual(record.map(\.label), ["Device ID", "Created", "Approved", "Last seen", "Updated"])
        XCTAssertEqual(record.first { $0.label == "Last seen" }?.value, "Online now")
        XCTAssertEqual(state(device(online: false)).record.first { $0.label == "Last seen" }?.value, "2h ago")
        XCTAssertEqual(state(device(status: .pending)).record.first { $0.label == "Approved" }?.value, RelayAdminFormat.missing)
        XCTAssertTrue(state(device(status: .revoked, online: false)).record.contains { $0.label == "Revoked" })
    }

    func testCompatibilityStatusAndReason() {
        let compatible = state(device()).compatibility
        XCTAssertEqual(compatible.map(\.label), ["Daemon", "Browser bundle", "Protocol", "Features", "Status"])
        XCTAssertEqual(compatible.last?.value, "Compatible")

        var legacy = device()
        legacy.daemonVersion = nil
        legacy.packageVersion = nil
        legacy.browserVersion = nil
        legacy.legacyProtocol = true
        let legacyFacts = state(legacy).compatibility
        XCTAssertEqual(legacyFacts.first?.value, "legacy")
        XCTAssertEqual(legacyFacts.first { $0.label == "Status" }?.value, "Legacy bridge")

        var incompatible = device()
        incompatible.compatible = false
        incompatible.compatibilityError = "protocol_major_mismatch"
        let incompatibleFacts = state(incompatible).compatibility
        XCTAssertEqual(incompatibleFacts.first { $0.label == "Status" }?.value, "Incompatible")
        XCTAssertFalse(incompatibleFacts.contains { $0.value.contains("_") }, "The relay's code becomes a sentence")

        var status = RelayAdminStatus(version: "1.4.0")
        status.updateConfigured = true
        status.updateTargetVersion = "0.4.2"
        XCTAssertEqual(state(device(), status: status).compatibility.last?.value, "Up to date")
        var behind = device()
        behind.packageVersion = "0.4.0"
        XCTAssertEqual(state(behind, status: status).compatibility.last?.value, "0.4.2 available")
        // Behind is a matter of versions, not of whether an update can start now.
        var offlineBehind = device(online: false)
        offlineBehind.packageVersion = "0.4.0"
        XCTAssertEqual(state(offlineBehind, status: status).compatibility.last?.value, "0.4.2 available")
        var incompatibleBehind = behind
        incompatibleBehind.compatible = false
        XCTAssertEqual(state(incompatibleBehind, status: status).compatibility.last?.value, "0.4.2 available")
        var newer = device()
        newer.packageVersion = "0.4.10"
        XCTAssertEqual(state(newer, status: status).compatibility.last?.value, "Up to date")
    }

    /// The relay sends `update_available: false` for every device it cannot
    /// evaluate (offline, incompatible, no transactional updater); that false
    /// must not hide an older release.
    func testRelayFalseOnlyCountsWhenTheRelayCouldEvaluateTheDevice() {
        var status = RelayAdminStatus(version: "1.4.0")
        status.updateConfigured = true
        status.updateTargetVersion = "0.4.2"
        func behind(_ change: (inout RelayAdminDevice) -> Void) -> String? {
            var item = device()
            item.packageVersion = "0.4.0"
            item.updateAvailable = false
            change(&item)
            return state(item, status: status).compatibility.last?.value
        }
        XCTAssertEqual(behind { $0.online = false }, "0.4.2 available")
        XCTAssertEqual(behind { $0.compatible = false }, "0.4.2 available")
        XCTAssertEqual(behind { $0.features = [] }, "0.4.2 available")
        // A connected, compatible device with the updater: the relay decides.
        XCTAssertEqual(behind { _ in }, "Up to date")
        XCTAssertEqual(behind { $0.updateAvailable = true; $0.packageVersion = "0.4.2" }, "0.4.2 available")
    }

    // MARK: Last update

    func testLastUpdateShowsOnlyOutsideIdle() {
        XCTAssertNil(state(device(), update: RelayAdminDeviceUpdateStatus(phase: "idle")).lastUpdate)
        var running = RelayAdminDeviceUpdateStatus(phase: "verifying_package")
        running.fromVersion = "0.4.1"
        running.toVersion = "0.4.2"
        let active = state(device(), update: running)
        XCTAssertEqual(active.lastUpdate?.map(\.value), ["Verifying package", "0.4.2", "0.4.1", "In progress"])
        XCTAssertTrue(active.updateIsRunning)

        var done = running
        done.phase = "succeeded"
        done.terminal = true
        XCTAssertEqual(state(device(), update: done).lastUpdate?.last?.value, "Finished")
        XCTAssertFalse(state(device(), update: done).updateIsRunning)

        var failed = done
        failed.phase = "rolled_back"
        failed.message = "verification_failed"
        let facts = state(device(), update: failed).lastUpdate
        XCTAssertEqual(facts?.first?.tone, .danger)
        XCTAssertEqual(facts?.last?.value, "Verification failed", "Device codes read as words")
    }

    func testARunningUpdateIsNotOfferedAgain() {
        var outdated = device()
        outdated.packageVersion = "0.4.0"
        var status = RelayAdminStatus(version: "1.4.0")
        status.updateConfigured = true
        status.updateTargetVersion = "0.4.2"
        XCTAssertTrue(state(outdated, status: status).actions.contains(.update))
        var running = RelayAdminDeviceUpdateStatus(phase: "downloading")
        running.toVersion = "0.4.2"
        XCTAssertFalse(state(outdated, update: running, status: status).actions.contains(.update))
    }

    // MARK: Diagnostics

    func testDiagnosticsGroupsAndIdentity() {
        let diagnostics = RelayAdminDeviceDiagnosticsState(info: info)
        XCTAssertEqual(diagnostics.hardware.facts.map(\.label), ["Model", "CPU", "Memory", "Storage"])
        XCTAssertEqual(diagnostics.system.facts.first?.value, "14.4 (18D52)")
        XCTAssertEqual(diagnostics.identity?.facts.map(\.label), ["UDID", "Serial"], "Missing identifiers are left out")
        XCTAssertTrue(diagnostics.identity?.facts.allSatisfy { $0.isCopyable && $0.isMonospaced } ?? false)
        XCTAssertNil(RelayAdminDeviceDiagnosticsState(info: RelayAdminDeviceInfo()).identity)
        XCTAssertEqual(RelayAdminDeviceDiagnosticsState.copiedToast(label: "UDID").title, "UDID copied")
    }

    func testDiagnosticsCategoriesKeepRepeatedTitlesApart() {
        let categories = RelayAdminDeviceDiagnosticsState.categories(RelayAdminDiagnostics(categories: [
            .init(title: "Network", fields: [.init(label: "Wi-Fi", value: "Connected")]),
            .init(title: "Network", fields: [.init(label: "Cellular", value: "")]),
        ]))
        XCTAssertEqual(categories.map(\.id), ["category-Network-0", "category-Network-1"])
        XCTAssertEqual(categories[1].facts.first?.value, RelayAdminFormat.missing)
    }
}
