import Foundation
import RctlClient
import XCTest
@testable import Rctl

/// Pure view-state, formatting, confirmation-copy and rule tests for Enrollment.
final class RelayAdminEnrollmentStateTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)
    private let fixedLocale = Locale(identifier: "en_US_POSIX")
    private let fixedTimeZone = TimeZone(secondsFromGMT: 0)!

    // MARK: - Initial segment rule

    func testInitialSegmentStartsOnHistoryOnlyWhenNoActiveAndHistoryExists() {
        let active = makeToken(id: "enr_1", status: .active)
        let used = makeToken(id: "enr_2", status: .used)
        let expired = makeToken(id: "enr_3", status: .expired)
        let revoked = makeToken(id: "enr_4", status: .revoked)

        XCTAssertEqual(RelayAdminEnrollmentSectionState.initialSegment(for: []), .active)
        XCTAssertEqual(RelayAdminEnrollmentSectionState.initialSegment(for: [active]), .active)
        XCTAssertEqual(RelayAdminEnrollmentSectionState.initialSegment(for: [active, used]), .active)
        XCTAssertEqual(RelayAdminEnrollmentSectionState.initialSegment(for: [used]), .history)
        XCTAssertEqual(RelayAdminEnrollmentSectionState.initialSegment(for: [expired, revoked]), .history)
    }

    // MARK: - Row formatting & countdowns

    func testActiveRowUsesCountdownForFutureExpiryAndNeverJustNow() {
        let soon = makeToken(
            id: "enr_0123456789abcdef",
            label: "Studio iPad",
            status: .active,
            createdAt: Int64(fixedNow.timeIntervalSince1970) - 60,
            expiresAt: Int64(fixedNow.timeIntervalSince1970) + 15 // 15 seconds in future
        )
        let rowSoon = RelayAdminEnrollmentRowState(token: soon, isBusy: false, now: fixedNow, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(rowSoon.title, "Studio iPad")
        XCTAssertEqual(rowSoon.detail, "enr_01234567… · expires in 1m")
        XCTAssertFalse(rowSoon.detail.contains("just now"))
        XCTAssertEqual(rowSoon.statusText, "Active")
        XCTAssertEqual(rowSoon.badgeTone, .success)
        XCTAssertEqual(rowSoon.actionTitle, "Revoke token")

        let fourHours = makeToken(
            id: "enr_short",
            label: "",
            status: .active,
            expiresAt: Int64(fixedNow.timeIntervalSince1970) + 4 * 3_600
        )
        let rowFourHours = RelayAdminEnrollmentRowState(token: fourHours, isBusy: false, now: fixedNow, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(rowFourHours.title, "Untitled token")
        XCTAssertEqual(rowFourHours.detail, "enr_short · expires in 4h")
    }

    func testActiveRowHandlesNeverExpiresAndAlreadyExpiredEdgeCase() {
        let never = makeToken(id: "enr_never", label: "Bench iPad", status: .active, expiresAt: RelayAdminEnrollment.neverExpiresThreshold)
        let rowNever = RelayAdminEnrollmentRowState(token: never, isBusy: false, now: fixedNow, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(rowNever.detail, "enr_never · never expires")

        let elapsedActive = makeToken(
            id: "enr_elapsed",
            label: "Late poll",
            status: .active,
            expiresAt: Int64(fixedNow.timeIntervalSince1970) - 10
        )
        let rowElapsed = RelayAdminEnrollmentRowState(token: elapsedActive, isBusy: false, now: fixedNow, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(rowElapsed.detail, "enr_elapsed · expired")
        XCTAssertFalse(rowElapsed.detail.contains("expires expired"))
    }

    func testHistoryRowStatusesTonesAndCreatedRelativeTime() {
        let twoDaysAgo = Int64(fixedNow.timeIntervalSince1970) - 2 * 86_400
        let used = makeToken(id: "enr_used", label: "Kitchen iPad", status: .used, createdAt: twoDaysAgo)
        let expired = makeToken(id: "enr_exp", label: "", status: .expired, createdAt: twoDaysAgo)
        let revoked = makeToken(id: "enr_rev", label: "Old token", status: .revoked, createdAt: twoDaysAgo)
        let unknown = makeToken(id: "enr_unk", label: "Custom", status: .unrecognized("pending_review"), createdAt: twoDaysAgo)

        let usedRow = RelayAdminEnrollmentRowState(token: used, isBusy: false, now: fixedNow, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(usedRow.statusText, "Used")
        XCTAssertEqual(usedRow.badgeTone, .neutral)
        XCTAssertEqual(usedRow.detail, "enr_used · created 2d ago")
        XCTAssertEqual(usedRow.actionTitle, "Delete from history")
        XCTAssertNil(usedRow.revokeConfirmation)

        let expiredRow = RelayAdminEnrollmentRowState(token: expired, isBusy: false, now: fixedNow, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(expiredRow.title, "Untitled token")
        XCTAssertEqual(expiredRow.statusText, "Expired")
        XCTAssertEqual(expiredRow.badgeTone, .neutral)

        let revokedRow = RelayAdminEnrollmentRowState(token: revoked, isBusy: true, now: fixedNow, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(revokedRow.statusText, "Revoked")
        XCTAssertEqual(revokedRow.badgeTone, .danger)
        XCTAssertTrue(revokedRow.isBusy)

        let unknownRow = RelayAdminEnrollmentRowState(token: unknown, isBusy: false, now: fixedNow, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(unknownRow.statusText, "Pending review")
        XCTAssertEqual(unknownRow.badgeTone, .neutral)
    }

    func testRevokeConfirmationNamesFullLabelOrUntitledWithShortID() throws {
        let named = makeToken(id: "enr_demo_hall", label: "Hall iPad", status: .active)
        let namedRow = RelayAdminEnrollmentRowState(token: named, isBusy: false, now: fixedNow)
        let namedConfirm = try XCTUnwrap(namedRow.revokeConfirmation)
        XCTAssertEqual(namedConfirm.title, "Revoke enrollment token?")
        XCTAssertTrue(namedConfirm.message.contains("“Hall iPad”"))
        XCTAssertEqual(namedConfirm.actionTitle, "Revoke token")

        let untitled = makeToken(id: "enr_0123456789abcdef", label: "", status: .active)
        let untitledRow = RelayAdminEnrollmentRowState(token: untitled, isBusy: false, now: fixedNow)
        let untitledConfirm = try XCTUnwrap(untitledRow.revokeConfirmation)
        XCTAssertTrue(untitledConfirm.message.contains("“Untitled token” (enr_01234567…)"))
    }

    // MARK: - Section state, clear history & retention footnote

    func testSectionStateLoadingFailedCountsClearHistoryAndFootnote() {
        let loading = RelayAdminEnrollmentSectionState(
            enrollments: nil, hasFailure: false, selectedSegment: .active, pendingMutations: [], retentionSeconds: 0, now: fixedNow
        )
        XCTAssertEqual(loading.subtitle, "Loading tokens…")
        XCTAssertFalse(loading.showsClearHistory)

        let failed = RelayAdminEnrollmentSectionState(
            enrollments: nil, hasFailure: true, selectedSegment: .active, pendingMutations: [], retentionSeconds: 0, now: fixedNow
        )
        XCTAssertEqual(failed.subtitle, "Enrollment unavailable")

        let tokens = [
            makeToken(id: "enr_1", label: "A", status: .active, expiresAt: Int64(fixedNow.timeIntervalSince1970) + 3_600),
            makeToken(id: "enr_2", label: "B", status: .used),
            makeToken(id: "enr_3", label: "C", status: .revoked),
        ]

        let activeState = RelayAdminEnrollmentSectionState(
            enrollments: tokens, hasFailure: false, selectedSegment: .active, pendingMutations: ["revoke:enr_1"], retentionSeconds: 30 * 86_400, now: fixedNow
        )
        XCTAssertEqual(activeState.subtitle, "1 active token")
        XCTAssertEqual(activeState.segmentTitles, ["Active 1", "History 2"])
        XCTAssertEqual(activeState.rows.map(\.id), ["enr_1"])
        XCTAssertTrue(activeState.rows[0].isBusy)
        XCTAssertFalse(activeState.showsClearHistory)
        XCTAssertNil(activeState.historyFootnote)
        XCTAssertNil(activeState.segmentEmpty)

        let historyState = RelayAdminEnrollmentSectionState(
            enrollments: tokens, hasFailure: false, selectedSegment: .history, pendingMutations: ["clear-history"], retentionSeconds: 30 * 86_400, now: fixedNow
        )
        XCTAssertTrue(historyState.showsClearHistory)
        XCTAssertTrue(historyState.isClearingHistory)
        XCTAssertEqual(historyState.clearHistoryConfirmation?.title, "Clear token history?")
        XCTAssertEqual(
            historyState.clearHistoryConfirmation?.message,
            "2 used, expired or revoked tokens will be removed from this list. Active tokens and the activity history are not affected."
        )
        XCTAssertEqual(
            historyState.historyFootnote,
            "Used, expired and revoked tokens cannot enroll a device. They stay here for reference and are cleared automatically after 30 days. Activity history is never affected."
        )

        let noRetention = RelayAdminEnrollmentSectionState(
            enrollments: [tokens[1]], hasFailure: false, selectedSegment: .history, pendingMutations: [], retentionSeconds: 0, now: fixedNow
        )
        XCTAssertEqual(
            noRetention.clearHistoryConfirmation?.message,
            "1 used, expired or revoked token will be removed from this list. Active tokens and the activity history are not affected."
        )
        XCTAssertEqual(
            noRetention.historyFootnote,
            "Used, expired and revoked tokens cannot enroll a device. They stay here for reference. Activity history is never affected."
        )
        XCTAssertEqual(RelayAdminEnrollmentSectionState.clearedToast(deletedCount: 1), "Removed 1 token from history")
        XCTAssertEqual(RelayAdminEnrollmentSectionState.clearedToast(deletedCount: 4), "Removed 4 tokens from history")
    }

    func testSegmentEmptyMessagesWhenOppositeSegmentHasTokens() {
        let onlyHistory = [makeToken(id: "enr_1", status: .expired)]
        let activeEmpty = RelayAdminEnrollmentSectionState(
            enrollments: onlyHistory, hasFailure: false, selectedSegment: .active, pendingMutations: [], retentionSeconds: 0, now: fixedNow
        )
        XCTAssertEqual(activeEmpty.segmentEmpty?.title, "No active tokens")
        XCTAssertEqual(activeEmpty.segmentEmpty?.message, "Used, expired and revoked ones are under History.")

        let onlyActive = [makeToken(id: "enr_2", status: .active, expiresAt: Int64(fixedNow.timeIntervalSince1970) + 600)]
        let historyEmpty = RelayAdminEnrollmentSectionState(
            enrollments: onlyActive, hasFailure: false, selectedSegment: .history, pendingMutations: [], retentionSeconds: 0, now: fixedNow
        )
        XCTAssertEqual(historyEmpty.segmentEmpty?.title, "No token history")
        XCTAssertFalse(historyEmpty.showsClearHistory)
        XCTAssertNil(historyEmpty.historyFootnote)
    }

    // MARK: - Pair a device state & rules

    func testPairStateWithPackagesAndArchitectureSelection() {
        var status = RelayAdminStatus(version: "1.4.0")
        status.devicePackageAvailable = true
        status.devicePackageVersion = "0.4.2"
        status.devicePackages = [
            .init(architecture: .rootful, version: "0.4.2"),
            .init(architecture: .rootless, version: "0.4.3"),
        ]

        let rootful = RelayAdminEnrollmentPairState(status: status, isLoadingStatus: false, preferredArchitecture: nil, ttlSeconds: 1_800)
        XCTAssertTrue(rootful.packageAvailable)
        XCTAssertEqual(rootful.selectedPackage?.architecture, .rootful)
        XCTAssertEqual(rootful.architectureTitle, "Rootful")
        XCTAssertEqual(rootful.description, "Download a private rctl 0.4.2 package configured for this relay.")
        XCTAssertEqual(rootful.primaryButtonTitle, "Download package")
        XCTAssertTrue(rootful.showsTokenOnlyButton)
        XCTAssertNotNil(rootful.credentialNotice)
        XCTAssertEqual(rootful.lifetimeTitle, "30 minutes")

        let rootless = RelayAdminEnrollmentPairState(status: status, isLoadingStatus: false, preferredArchitecture: .rootless, ttlSeconds: -1)
        XCTAssertEqual(rootless.selectedPackage?.architecture, .rootless)
        XCTAssertEqual(rootless.architectureTitle, "Rootless (Dopamine)")
        XCTAssertEqual(rootless.description, "Download a private rctl 0.4.3 package configured for this relay.")
        XCTAssertEqual(rootless.lifetimeTitle, "Never")

        let unavailablePref = RelayAdminEnrollmentPairState(status: status, isLoadingStatus: false, preferredArchitecture: .unrecognized("other"), ttlSeconds: 3_600)
        XCTAssertEqual(unavailablePref.selectedPackage?.architecture, .rootful, "Unknown preference falls back to first offered package")
    }

    func testPairStateFallsBackToSingleRootfulWhenDevicePackagesListIsEmpty() {
        var status = RelayAdminStatus(version: "1.3.0")
        status.devicePackageAvailable = true
        status.devicePackageVersion = "0.4.1"
        status.devicePackages = []

        let state = RelayAdminEnrollmentPairState(status: status, isLoadingStatus: false, preferredArchitecture: .rootless, ttlSeconds: 1_800)
        XCTAssertTrue(state.packageAvailable)
        XCTAssertEqual(state.packageOptions, [.init(architecture: .rootful, version: "0.4.1")])
        XCTAssertEqual(state.selectedPackage?.architecture, .rootful)
        XCTAssertEqual(state.description, "Download a private rctl 0.4.1 package configured for this relay.")
    }

    func testPairStateWithoutPackagesAndWhileLoading() {
        let loading = RelayAdminEnrollmentPairState(status: nil, isLoadingStatus: true, preferredArchitecture: nil, ttlSeconds: 1_800)
        XCTAssertTrue(loading.waitsForStatus, "A quick tap cannot create a token where a package was meant")
        XCTAssertTrue(RelayAdminEnrollmentPairState(status: nil, isLoadingStatus: false, preferredArchitecture: nil, ttlSeconds: 1_800).waitsForStatus,
                      "Before the first read starts, too")
        XCTAssertFalse(RelayAdminEnrollmentPairState(status: nil, isLoadingStatus: false, statusFailed: true, preferredArchitecture: nil,
                                                     ttlSeconds: 1_800).waitsForStatus, "A failed read falls back to the token workflow")
        XCTAssertFalse(loading.packageAvailable)
        XCTAssertEqual(loading.description, "Checking relay package availability…")
        XCTAssertEqual(loading.primaryButtonTitle, "Create token")
        XCTAssertFalse(loading.showsTokenOnlyButton)
        XCTAssertNil(loading.credentialNotice)

        var status = RelayAdminStatus(version: "1.4.0")
        status.devicePackageAvailable = false
        let tokenOnly = RelayAdminEnrollmentPairState(status: status, isLoadingStatus: false, preferredArchitecture: nil, ttlSeconds: 86_400)
        XCTAssertFalse(tokenOnly.packageAvailable)
        XCTAssertEqual(tokenOnly.description, "Create a one-time token for the manual package workflow.")
        XCTAssertEqual(tokenOnly.primaryButtonTitle, "Create token")
        XCTAssertFalse(tokenOnly.showsTokenOnlyButton)
        XCTAssertNil(tokenOnly.architectureTitle)
        XCTAssertNil(tokenOnly.credentialNotice)
        XCTAssertEqual(tokenOnly.lifetimeTitle, "1 day")
    }

    func testDeviceNameClampingNormalizationAndRequests() {
        let eighty = String(repeating: "a", count: 80)
        let tooLong = eighty + "extra"
        XCTAssertEqual(RelayAdminEnrollmentPairState.clampDeviceName(tooLong), eighty)
        XCTAssertNil(RelayAdminEnrollmentPairState.normalizedLabel("   \n\t  "))
        XCTAssertEqual(RelayAdminEnrollmentPairState.normalizedLabel("  Studio iPad  "), "Studio iPad")

        let blankToken = RelayAdminEnrollmentPairState.tokenRequest(deviceName: "   ", ttlSeconds: 1_800)
        XCTAssertNil(blankToken.label)
        XCTAssertEqual(blankToken.ttlSeconds, 1_800)

        let blankPackage = RelayAdminEnrollmentPairState.packageRequest(deviceName: "   ", architecture: .rootless, ttlSeconds: -1)
        XCTAssertEqual(blankPackage.deviceName, "")
        XCTAssertEqual(blankPackage.architecture, .rootless)
        XCTAssertEqual(blankPackage.ttlSeconds, -1)

        XCTAssertEqual(RelayAdminEnrollmentPairState.ownerAuthReason(forPackage: true, deviceName: "Studio iPad"), "create a device package for “Studio iPad”")
        XCTAssertEqual(RelayAdminEnrollmentPairState.ownerAuthReason(forPackage: true, deviceName: ""), "create a device package")
        XCTAssertEqual(RelayAdminEnrollmentPairState.ownerAuthReason(forPackage: false, deviceName: "Studio iPad"), "create an enrollment token for “Studio iPad”")
        XCTAssertEqual(RelayAdminEnrollmentPairState.ownerAuthReason(forPackage: false, deviceName: "  "), "create an enrollment token")
        XCTAssertEqual(RelayAdminEnrollmentPairState.packageReadyToast(filename: "rctl-device.deb"), "rctl-device.deb ready")
    }

    // MARK: - Token reveal state

    func testTokenRevealStateFormatsEnvAndExpiryNote() {
        let finite = RelayAdminCreatedEnrollment(
            token: "tok_abc123",
            relayURL: "wss://relay.example.net/ws",
            expiresAt: fixedNow
        )
        let finiteState = RelayAdminEnrollmentTokenState(created: finite, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(finiteState.title, "Token created")
        XCTAssertEqual(finiteState.blockTitle, "relay.env")
        XCTAssertEqual(finite.relayEnvironment, "RELAY_URL=wss://relay.example.net/ws\nENROLL_TOKEN=tok_abc123")
        XCTAssertFalse(String(describing: finiteState).contains("tok_abc123"), "The display state never carries the token")
        XCTAssertEqual(finiteState.copyToastTitle, "Enrollment config copied")
        let expectedAbs = RelayAdminFormat.absolute(Int64(fixedNow.timeIntervalSince1970), locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(
            finiteState.expiryNote,
            "Shown once — copy it now. It embeds in the package; keep it private. Expires \(expectedAbs)."
        )

        let never = RelayAdminCreatedEnrollment(
            token: "tok_never",
            relayURL: "wss://relay.example.net/ws",
            expiresAt: Date(timeIntervalSince1970: 4_102_444_800)
        )
        let neverState = RelayAdminEnrollmentTokenState(created: never, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(
            neverState.expiryNote,
            "Shown once — copy it now. It embeds in the package; keep it private. Expires never."
        )

        let missingExpiry = RelayAdminCreatedEnrollment(token: "tok_noexp", relayURL: "wss://relay.example.net/ws", expiresAt: nil)
        let missingState = RelayAdminEnrollmentTokenState(created: missingExpiry, locale: fixedLocale, timeZone: fixedTimeZone)
        XCTAssertEqual(missingState.expiryNote, "Shown once — copy it now. It embeds in the package; keep it private.")
    }

    // MARK: - Error mapping

    func testEnrollmentAndPackageErrorCodesMapToPlainSentences() {
        let cases: [(Int, String, String)] = [
            (409, "enrollment_active", "Revoke the token before deleting it."),
            (503, "device_package_unavailable", "This relay cannot build device packages right now. Create a token for the manual install instead."),
            (429, "device_package_busy", "Another device package is being built. Try again in a moment."),
            (400, "unsupported_package_architecture", "This relay has no package for that jailbreak type."),
            (400, "invalid_device_package_request", "The relay did not accept the package settings. Check the device name and try again."),
        ]
        for (status, code, expected) in cases {
            let failure = RelayAdminFailure(ControllerClientError.http(status: status, code: code))
            XCTAssertEqual(failure.message, expected)
            XCTAssertFalse(failure.message.contains("_"), "User-facing copy must not leak raw code \(code)")
        }
    }

    // MARK: - Helpers

    private func makeToken(
        id: String,
        label: String = "",
        status: RelayAdminEnrollmentStatus,
        createdAt: Int64 = 1_759_900_000,
        expiresAt: Int64 = 1_760_010_000
    ) -> RelayAdminEnrollment {
        var token = RelayAdminEnrollment(id: id, status: status)
        token.label = label
        token.createdAt = createdAt
        token.expiresAt = expiresAt
        return token
    }
}
