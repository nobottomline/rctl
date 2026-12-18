import Foundation
import RctlClient
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RelayAdminUpdatesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_560_520) // Dec 18, 2026 02:22 UTC
    private let utc = TimeZone(identifier: "UTC")!
    private let us = Locale(identifier: "en_US")

    private func makeHost(
        installed: String = "1.4.0",
        latest: String? = "1.5.0",
        available: Bool = true,
        phase: RelayAdminHostUpdates.Phase = .idle,
        automatic: Bool = false,
        hourUTC: Int = 3
    ) -> RelayAdminHostUpdates {
        var host = RelayAdminHostUpdates(installed: installed)
        host.latest = latest
        host.available = available
        host.phase = phase
        host.checkedAt = Int64(now.timeIntervalSince1970 - 3_600)
        host.policy = .init(automatic: automatic, hourUTC: hourUTC)
        var job = RelayAdminHostUpdates.Job(target: "1.4.0", phase: .succeeded)
        job.completedAt = Int64(now.timeIntervalSince1970 - 86_400)
        host.job = job
        return host
    }

    // MARK: Pure view state

    func testReleaseNotesURLValidationRequiresStrictSemverDigits() {
        XCTAssertEqual(
            RelayAdminUpdatesViewState.releaseNotesURL(for: "1.5.0")?.absoluteString,
            "https://github.com/nobottomline/rctl/releases/tag/v1.5.0"
        )
        XCTAssertEqual(
            RelayAdminUpdatesViewState.releaseNotesURL(for: "12.34.56")?.absoluteString,
            "https://github.com/nobottomline/rctl/releases/tag/v12.34.56"
        )
        XCTAssertNil(RelayAdminUpdatesViewState.releaseNotesURL(for: nil))
        XCTAssertNil(RelayAdminUpdatesViewState.releaseNotesURL(for: ""))
        XCTAssertNil(RelayAdminUpdatesViewState.releaseNotesURL(for: "v1.5.0"))
        XCTAssertNil(RelayAdminUpdatesViewState.releaseNotesURL(for: "1.5.0-rc1"))
        XCTAssertNil(RelayAdminUpdatesViewState.releaseNotesURL(for: "1.5"))
        XCTAssertNil(RelayAdminUpdatesViewState.releaseNotesURL(for: "1.5.0/../../foo"))
        XCTAssertNil(RelayAdminUpdatesViewState.releaseNotesURL(for: "١.٢.٣"), "Only ASCII digits match")
    }

    func testMaintenanceHourUTCToLocalConversion() throws {
        let utcText = RelayAdminUpdatesViewState.localTimeDescription(forHourUTC: 3, now: now, locale: us, timeZone: utc)
        XCTAssertTrue(utcText.contains("3:00") && utcText.contains("UTC"), utcText)

        let kolkata = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let indiaText = RelayAdminUpdatesViewState.localTimeDescription(forHourUTC: 3, now: now, locale: us, timeZone: kolkata)
        XCTAssertTrue(indiaText.contains("8:30"), "UTC+5:30 shifts 03:00 UTC to 8:30 AM: \(indiaText)")

        let options = RelayAdminUpdatesViewState.hourMenuOptions(selectedHourUTC: 14, now: now, locale: us, timeZone: utc)
        XCTAssertEqual(options.count, 24)
        XCTAssertEqual(options[0].title, "00:00 UTC")
        XCTAssertEqual(options[23].title, "23:00 UTC")
        XCTAssertEqual(options.filter(\.isSelected).map(\.hourUTC), [14])
    }

    func testBusyPhasesAndReconnectDisableControlsWhileKeepingLastStatus() {
        for busyPhase in [RelayAdminHostUpdates.Phase.checking, .downloading, .installing, .recovering] {
            let state = RelayAdminUpdatesViewState(
                updatesResource: .loaded(makeHost(phase: busyPhase), at: now),
                pendingMutations: [],
                inlineActionError: nil,
                overviewResource: .idle,
                now: now,
                locale: us,
                timeZone: utc
            )
            guard case let .loaded(loaded) = state.relayServer else {
                return XCTFail("Expected loaded state for \(busyPhase)")
            }
            XCTAssertTrue(loaded.isBusy)
            XCTAssertFalse(loaded.canCheckNow)
            XCTAssertFalse(loaded.canInstallUpdate)
            XCTAssertFalse(loaded.canEditPolicy)
            XCTAssertEqual(loaded.phaseTone, .signal)
        }

        // Transient disconnect while installing keeps last status + calm reconnecting note.
        let snapshot = RelayAdminSnapshot(value: makeHost(phase: .installing), loadedAt: now)
        let reconnecting = RelayAdminUpdatesViewState(
            updatesResource: .failed(RelayAdminFailure(URLError(.networkConnectionLost)), previous: snapshot),
            pendingMutations: [],
            inlineActionError: nil,
            overviewResource: .idle,
            now: now,
            locale: us,
            timeZone: utc
        )
        guard case let .loaded(loaded) = reconnecting.relayServer else {
            return XCTFail("Last known status must stay visible while reconnecting")
        }
        XCTAssertTrue(loaded.isReconnecting)
        XCTAssertEqual(loaded.reconnectingNote, RelayAdminUpdatesViewState.reconnectingMessage)
        XCTAssertTrue(loaded.isBusy)
        XCTAssertFalse(loaded.canCheckNow)
        XCTAssertFalse(loaded.canInstallUpdate)
        XCTAssertNil(loaded.errorMessage, "Reconnect must not surface as a red error banner")
    }

    func testNotManagedUnavailableAndDeviceTargets() {
        let notManaged = RelayAdminUpdatesViewState(
            updatesResource: .failed(RelayAdminFailure(ControllerClientError.http(status: 503, code: "host_updates_not_managed")), previous: nil),
            pendingMutations: [],
            inlineActionError: nil,
            overviewResource: .idle,
            now: now
        )
        XCTAssertEqual(notManaged.relayServer, .notManaged("Server updates are not managed by the setup wizard."))

        let unavailable = RelayAdminUpdatesViewState(
            updatesResource: .failed(RelayAdminFailure(URLError(.cannotConnectToHost)), previous: nil),
            pendingMutations: [],
            inlineActionError: nil,
            overviewResource: .idle,
            now: now
        )
        XCTAssertEqual(unavailable.relayServer, .unavailable("Waiting for the update service. The relay may be restarting."))

        var status = RelayAdminStatus(version: "1.4.0")
        status.updateConfigured = true
        status.updateTargetVersion = "0.4.2"
        status.rootlessUpdateConfigured = true
        status.rootlessUpdateTargetVersion = nil

        let targets = RelayAdminUpdatesViewState(
            updatesResource: .loading(previous: nil),
            pendingMutations: [],
            inlineActionError: nil,
            overviewResource: .loaded(status, at: now),
            now: now
        )
        XCTAssertEqual(
            targets.deviceUpdates,
            .loaded(
                rootful: .init(value: "0.4.2", isMonospaced: true, isConfigured: true),
                rootless: .init(value: "Custom catalog", isMonospaced: false, isConfigured: true)
            )
        )

        var unconfigured = RelayAdminStatus(version: "1.4.0")
        unconfigured.updateConfigured = false
        unconfigured.rootlessUpdateConfigured = false
        let off = RelayAdminUpdatesViewState(
            updatesResource: .loading(previous: nil),
            pendingMutations: [],
            inlineActionError: nil,
            overviewResource: .loaded(unconfigured, at: now),
            now: now
        )
        XCTAssertEqual(
            off.deviceUpdates,
            .loaded(
                rootful: .init(value: "Not configured", isMonospaced: false, isConfigured: false),
                rootless: .init(value: "Not configured", isMonospaced: false, isConfigured: false)
            )
        )
    }

    func testConfirmationsAndErrorNormalization() {
        let install = RelayAdminUpdatesViewState.installConfirmation(version: "1.5.0")
        XCTAssertEqual(install.title, "Update relay to 1.5.0?")
        XCTAssertTrue(install.message.contains("Remote connections will briefly disconnect."))
        XCTAssertEqual(install.actionTitle, "Install update")
        XCTAssertFalse(install.isDestructive)

        let auto = RelayAdminUpdatesViewState.enableAutomaticConfirmation
        XCTAssertEqual(auto.title, "Enable automatic relay updates?")
        XCTAssertTrue(auto.message.contains("selected UTC hour"))
        XCTAssertEqual(auto.actionTitle, "Enable")
        XCTAssertFalse(auto.isDestructive)

        XCTAssertEqual(RelayAdminUpdatesViewState.normalizeError("host_updates_not_managed"),
                       "Server updates are not managed by the setup wizard on this relay.")
        XCTAssertEqual(RelayAdminUpdatesViewState.normalizeError("custom_supervisor_error"),
                       "Custom supervisor error.")
        XCTAssertEqual(RelayAdminUpdatesViewState.normalizeError("Could not reach release server."),
                       "Could not reach release server.")
    }

    // MARK: Store & screen tests

    func testUpdatesStorePollsFastWhileReconnectingButNotWhenUnmanaged() async {
        let harness = RelayAdminModelHarness()
        let store = harness.model.updates
        await store.refresh()
        XCTAssertEqual(store.pollingInterval, 30)
        XCTAssertFalse(store.isReconnecting)

        harness.service.fail("hostUpdates", with: URLError(.networkConnectionLost))
        await store.refresh()
        XCTAssertTrue(store.isReconnecting)
        XCTAssertEqual(store.pollingInterval, 5, "Fast polling rides out relay restarts")
        XCTAssertNotNil(store.value, "Previous status stays cached")

        await store.refresh()
        XCTAssertFalse(store.isReconnecting)
        XCTAssertEqual(store.pollingInterval, 30)

        let unmanaged = RelayAdminModelHarness()
        unmanaged.service.fail("hostUpdates", with: ControllerClientError.http(status: 503, code: "host_updates_not_managed"))
        await unmanaged.model.updates.refresh()
        XCTAssertTrue(unmanaged.model.updates.isNotManaged)
        XCTAssertFalse(unmanaged.model.updates.isReconnecting)
        XCTAssertEqual(unmanaged.model.updates.pollingInterval, 30)
    }

    func testUpdatesScreenRendersPopulatedReconnectingNotManagedAndReleaseNotesLink() async throws {
        let (environment, harness, _) = RelayAdminOperationsTestSupport.makeEnvironment(testCase: self)
        let screen = RelayAdminUpdatesViewController(environment: environment, presentation: .pushed)
        var openedURLs: [URL] = []
        screen.openExternalURL = { openedURLs.append($0) }
        RelayAdminOperationsTestSupport.host(screen)

        await harness.model.updates.refresh()
        await harness.model.overview.refresh()
        screen.renderer.renderNow()
        screen.view.layoutIfNeeded()

        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-row-installed", in: screen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-row-latest", in: screen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-last-update", in: screen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-device-rootful", in: screen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-device-rootless", in: screen.view))

        let releaseNotes = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-release-notes", in: screen.view) as? RCButton
        )
        releaseNotes.onTap?()
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://github.com/nobottomline/rctl/releases/tag/v1.5.0"])

        // Simulate transient disconnect: keeps last status visible with calm reconnecting note.
        harness.service.fail("hostUpdates", with: URLError(.networkConnectionLost))
        await harness.model.updates.refresh()
        screen.renderer.renderNow()
        screen.view.layoutIfNeeded()

        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-reconnecting", in: screen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-row-installed", in: screen.view))
        let updateButton = try XCTUnwrap(
            RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-install", in: screen.view) as? RCButton
        )
        XCTAssertFalse(updateButton.isEnabled)

        // Separate unmanaged screen still renders the Device updates group.
        let (unmanagedEnv, unmanagedHarness, _) = RelayAdminOperationsTestSupport.makeEnvironment(testCase: self)
        unmanagedHarness.service.fail("hostUpdates", with: ControllerClientError.http(status: 503, code: "host_updates_not_managed"))
        let unmanagedScreen = RelayAdminUpdatesViewController(environment: unmanagedEnv, presentation: .pushed)
        RelayAdminOperationsTestSupport.host(unmanagedScreen)
        await unmanagedHarness.model.updates.refresh()
        await unmanagedHarness.model.overview.refresh()
        unmanagedScreen.renderer.renderNow()
        unmanagedScreen.view.layoutIfNeeded()

        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-not-managed", in: unmanagedScreen.view))
        XCTAssertNotNil(RelayAdminOperationsTestSupport.visibleView(identifier: "admin-updates-device-rootful", in: unmanagedScreen.view))
    }
}
