import Combine
import Foundation
import RctlClient
import UIKit

@MainActor
final class ControllerAppModel: ObservableObject {
    @Published private(set) var profile: ControllerProfile?
    @Published private(set) var savedProfiles: [ControllerProfile] = []
    @Published private(set) var devices: [ControllerDevice] = []
    @Published private(set) var isBusy = false
    @Published private(set) var isRevoking = false
    @Published var presentedError: String?
    /// Public capabilities of the selected relay, fetched after restore,
    /// selection and refresh (never before the first frame). Nil until known
    /// or when the relay does not publish them.
    @Published private(set) var relayCapabilities: RelayCapabilities?
    /// Set when "Delete relay" could not get the relay's revocation acknowledgement.
    /// The view offers to delete locally anyway; nothing is removed until then.
    @Published var relayDeletionFailure: RelayDeletionFailure?

    struct RelayDeletionFailure: Equatable {
        let message: String
        /// The relay no longer recognizes this controller: an admin already revoked it.
        let alreadyRevoked: Bool
    }

    private let api: ControllerAPIClient
    private let keychain: KeychainControllerStore
    private let profiles: ControllerProfileStore
    private let allowInsecureLoopback: Bool
    private var accessToken: String?
    private var accessExpiresAt: Int64?
    private var restored = false
    private var profileRevision: UInt64 = 0
    nonisolated(unsafe) private var refreshOperation: (id: UUID, task: Task<AccessSession, Error>)?
    nonisolated(unsafe) private var refreshDevicesTask: (id: UUID, revision: UInt64, task: Task<Error?, Never>)?
    nonisolated(unsafe) private var devicesRefreshOperation: (id: UUID, token: String, task: Task<[ControllerDevice], Error>)?
    private let networkPath = NetworkPathObserver()
    nonisolated(unsafe) private var profileSyncTask: Task<Void, Never>?
    /// Signing keys per relay, loaded once. Without this every heartbeat and
    /// signed request read the Keychain and rebuilt the Secure Enclave key on
    /// the main actor, even with a valid cached access token.
    private var signingKeys: [String: ControllerSigningKey] = [:]
    private var profileSyncAttempt: (relayID: String, at: Date)?
    private var controllerSyncRevision: UInt64 = 0
    nonisolated(unsafe) private var capabilitiesTask: Task<Void, Never>?
    private var capabilitiesFetchedAt: Date?
    /// Capabilities are re-read at most this often by routine refreshes.
    private static let capabilitiesRefreshInterval: TimeInterval = 60

    deinit {
        refreshOperation?.task.cancel()
        refreshDevicesTask?.task.cancel()
        devicesRefreshOperation?.task.cancel()
        profileSyncTask?.cancel()
        capabilitiesTask?.cancel()
    }

    init(
        api: ControllerAPIClient = ControllerAPIClient(),
        keychain: KeychainControllerStore = KeychainControllerStore(),
        profiles: ControllerProfileStore = ControllerProfileStore(),
        allowInsecureLoopback: Bool? = nil
    ) {
        self.api = api
        self.keychain = keychain
        self.profiles = profiles
        self.allowInsecureLoopback = allowInsecureLoopback ?? Self.debugLoopbackEnabled
    }

    func restore() async {
        guard !restored else { return }
        restored = true
        do { savedProfiles = try profiles.loadAll() }
        catch { presentedError = "Saved relay profiles could not be read. They have not been overwritten."; return }
        guard let stored = profiles.load() else { return }
        profile = stored
        await refreshDevices()
    }

    @discardableResult
    func pair(using rawPayload: String) async -> Bool {
        guard !isBusy else { return false }
        // The selected relay stays selected until the claim succeeds, so a
        // rejected code must not hide its administration row.
        invalidateProfileRequests(keepingCapabilities: true)
        let revision = profileRevision
        var paired = false
        isBusy = true
        defer { if profileRevision == revision { isBusy = false } }
        do {
            guard let data = rawPayload.data(using: .utf8) else {
                throw ControllerClientError.invalidPairing
            }
            let pairing = try api.decodePairing(
                from: data,
                allowInsecureLoopback: allowInsecureLoopback
            )
            // A relay-provided ID must not overwrite another saved identity or
            // reuse its refresh credential at a different origin.
            if try profiles.loadAll().contains(where: { $0.relayID == pairing.relayID }) {
                presentedError = "This relay is already saved. Select it from the Relay menu."
                return false
            }
            if let existing = try keychain.loadCredential(relayID: pairing.relayID),
               existing.origin != pairing.origin {
                throw ControllerProfileStoreError.duplicateIdentity
            }
            let key = try signingKey(relayID: pairing.relayID)
            let claim = try await api.claim(
                pairing: pairing,
                controllerName: ControllerDeviceProfile.defaultControllerName(),
                signingKey: key,
                allowInsecureLoopback: allowInsecureLoopback
            )
            try requireCurrentProfile(revision)
            let credential = ControllerRefreshCredential(pairing: pairing, claim: claim)
            try keychain.save(credential)
            let newProfile = ControllerProfile(
                origin: pairing.origin,
                relayID: pairing.relayID,
                controller: claim.controller
            )
            try profiles.save(newProfile)
            savedProfiles = try profiles.loadAll()
            // The previous relay's capabilities go before the new profile is
            // published, so the two are never combined, even for a moment.
            forgetRelayCapabilities()
            profile = newProfile
            paired = true
            accessToken = claim.tokens.accessToken
            accessExpiresAt = claim.tokens.accessExpiresAt
            devices = []
            // Read right away, whether or not the first device read succeeds.
            refreshRelayCapabilities(force: true)
            try await loadDevices(
                session: AccessSession(profile: newProfile, token: claim.tokens.accessToken, key: key),
                revision: revision
            )
            syncClientProfile(for: newProfile)
            return true
        } catch {
            if profileRevision == revision, !(error is CancellationError), !Task.isCancelled {
                presentedError = Self.message(for: error)
            }
        }
        return profileRevision == revision && paired
    }

    func selectProfile(_ relayID: String) async {
        guard !isRevoking, profile?.relayID != relayID,
              let selected = savedProfiles.first(where: { $0.relayID == relayID }) else { return }
        invalidateProfileRequests()
        accessToken = nil
        accessExpiresAt = nil
        devices = []
        profiles.select(relayID)
        profile = selected
        await refreshDevices()
    }

    func refreshDevices(silent: Bool = false) async {
        guard profile != nil else { return }
        if let active = refreshDevicesTask, active.revision == profileRevision {
            let error = await active.task.value
            if !silent, let error, profileRevision == active.revision,
               !(error is CancellationError), !Task.isCancelled {
                presentedError = Self.message(for: error)
            }
            return
        }
        guard !isBusy else { return }
        refreshRelayCapabilities()
        let revision = profileRevision
        isBusy = true
        let task = Task<Error?, Never> { @MainActor in
            defer { if profileRevision == revision { isBusy = false } }
            do {
                let session = try await ensureAccessSession(forceRefresh: accessToken == nil)
                do {
                    try await loadDevices(session: session, revision: revision)
                } catch ControllerClientError.http(status: 401, code: _) {
                    try requireCurrentProfile(revision)
                    let refreshed = try await ensureAccessSession(replacing: session.token)
                    try await loadDevices(session: refreshed, revision: revision)
                } catch ControllerClientError.invalidToken {
                    try requireCurrentProfile(revision)
                    let refreshed = try await ensureAccessSession(forceRefresh: false)
                    try await loadDevices(session: refreshed, revision: revision)
                }
                return nil
            } catch {
                return error
            }
        }
        let id = UUID()
        refreshDevicesTask = (id, revision, task)
        let error = await task.value
        if refreshDevicesTask?.id == id { refreshDevicesTask = nil }
        if !silent, let error, profileRevision == revision,
           !(error is CancellationError), !Task.isCancelled {
            presentedError = Self.message(for: error)
        }
    }

    func signalingRequest(deviceID: String, media: ControllerMediaRole, expectedProfile: ControllerProfile? = nil) async throws -> URLRequest {
        if let expectedProfile, profile?.hasSameIdentity(as: expectedProfile) != true { throw CancellationError() }
        guard profile != nil else { throw SessionPreflightError.deviceUnavailable }
        let revision = profileRevision
        refreshRelayCapabilities(force: true)
        var session = try await ensureAccessSession(forceRefresh: false)
        do {
            try await synchronizeController(session: session, revision: revision)
        } catch ControllerClientError.http(status: 401, code: _) {
            try requireCurrentProfile(revision)
            session = try await ensureAccessSession(replacing: session.token)
            try await synchronizeController(session: session, revision: revision)
        }
        let loaded: [ControllerDevice]?
        do {
            loaded = try await refreshDevicesCoalesced(session: session, revision: revision)
        } catch ControllerClientError.http(status: 401, code: _) {
            try requireCurrentProfile(revision)
            session = try await ensureAccessSession(replacing: session.token)
            do {
                loaded = try await refreshDevicesCoalesced(session: session, revision: revision)
            } catch let error as ControllerClientError {
                if case .http(status: 401, code: _) = error { throw error }
                loaded = nil
            } catch {
                loaded = nil
            }
        } catch ControllerClientError.invalidToken {
            try requireCurrentProfile(revision)
            session = try await ensureAccessSession(forceRefresh: false)
            do {
                loaded = try await refreshDevicesCoalesced(session: session, revision: revision)
            } catch let error as ControllerClientError {
                if case .http(status: 401, code: _) = error { throw error }
                loaded = nil
            } catch {
                loaded = nil
            }
        } catch {
            loaded = nil
        }
        let device: ControllerDevice
        if let loaded {
            try requireCurrentProfile(revision)
            guard let refreshed = loaded.first(where: { $0.id == deviceID }) else {
                throw SessionPreflightError.deviceUnavailable
            }
            device = refreshed
        } else {
            try requireCurrentProfile(revision)
            guard let cached = devices.first(where: { $0.id == deviceID }) else {
                throw SessionPreflightError.deviceUnavailable
            }
            device = cached
        }
        guard device.online else {
            throw SessionPreflightError.deviceOffline
        }
        guard device.compatible else {
            throw SessionPreflightError.incompatibleDevice(device.compatibilityError)
        }
        guard device.supportsNativeControllerSessions else {
            throw SessionPreflightError.deviceUpdateRequired(device.daemonVersion)
        }
        guard device.supports(media) else {
            throw SessionPreflightError.unsupportedMedia(media)
        }
        let requiredScope: ControllerScope = media == .camera ? .camera : .screenView
        guard profile?.controller.scopes.contains(requiredScope) == true else {
            throw SessionPreflightError.missingScope(requiredScope)
        }

        try requireCurrentProfile(revision)
        // Re-read the active access session right before signing so a concurrent
        // token rotation that completed during `/me` or `/devices` never signs
        // signaling with an already-revoked token.
        session = try await ensureAccessSession(forceRefresh: false)
        try requireCurrentProfile(revision)
        do {
            return try api.makeSignalingRequest(
                origin: session.profile.origin,
                deviceID: deviceID,
                media: media,
                accessToken: session.token,
                signingKey: session.key,
                allowInsecureLoopback: allowInsecureLoopback
            )
        } catch ControllerClientError.invalidToken {
            let refreshed = try await ensureAccessSession(forceRefresh: true)
            try requireCurrentProfile(revision)
            return try api.makeSignalingRequest(
                origin: refreshed.profile.origin,
                deviceID: deviceID,
                media: media,
                accessToken: refreshed.token,
                signingKey: refreshed.key,
                allowInsecureLoopback: allowInsecureLoopback
            )
        }
    }

    func resetProfile() {
        guard let relayID = profile?.relayID else { return }
        invalidateProfileRequests()
        do {
            _ = try profiles.loadAll() // Validate metadata before deleting any credential.
            signingKeys[relayID] = nil
            try keychain.deleteProfile(relayID: relayID)
            try profiles.remove(relayID: relayID)
            savedProfiles = try profiles.loadAll()
            accessToken = nil
            accessExpiresAt = nil
            devices = []
            profile = profiles.load()
            if profile != nil { Task { [weak self] in await self?.refreshDevices() } }
        } catch {
            presentedError = Self.message(for: error)
        }
    }

    func revokeProfile() async {
        await revokeAndForget { [weak self] error in
            self?.presentedError = Self.revocationNotConfirmedMessage
        }
    }

    /// The single destructive action for a saved relay: revoke this controller on
    /// the relay, then remove the profile and its keys from the phone. Local
    /// deletion waits for the relay's acknowledgement; if that never comes the
    /// view offers "Delete anyway" through `relayDeletionFailure`.
    func deleteRelay() async {
        await revokeAndForget { [weak self] error in
            guard let self else { return }
            let alreadyRevoked = Self.isAlreadyRevoked(error)
            relayDeletionFailure = RelayDeletionFailure(
                message: alreadyRevoked
                    ? "The relay no longer recognizes this controller: its access was already revoked from relay admin. The profile and keys can be removed from this phone."
                    : "The relay did not confirm the revocation. Deleting anyway removes the profile from this phone, but the controller stays listed in relay admin until you revoke it there.",
                alreadyRevoked: alreadyRevoked
            )
        }
    }

    /// Completes a delete that the relay could not acknowledge. Only reachable
    /// through the confirmation the view shows for `relayDeletionFailure`.
    func forceDeleteRelay() {
        relayDeletionFailure = nil
        resetProfile()
    }

    private func revokeAndForget(onFailure: @MainActor (Error) -> Void) async {
        guard let selected = profile, !isBusy, !isRevoking else { return }
        let revision = profileRevision
        isRevoking = true
        isBusy = true
        relayDeletionFailure = nil
        defer {
            isRevoking = false
            if profileRevision == revision { isBusy = false }
        }
        do {
            let session = try await ensureAccessSession(forceRefresh: false)
            try requireCurrentProfile(revision)
            do {
                try await api.revokeCurrentController(origin: selected.origin, accessToken: session.token,
                    signingKey: session.key, allowInsecureLoopback: allowInsecureLoopback)
            } catch ControllerClientError.http(status: 401, code: _) {
                // A stale access token is retried once; a rejected refresh
                // credential is the relay saying the controller is already gone.
                try requireCurrentProfile(revision)
                let refreshed = try await ensureAccessSession(replacing: session.token)
                try requireCurrentProfile(revision)
                try await api.revokeCurrentController(origin: selected.origin, accessToken: refreshed.token,
                    signingKey: refreshed.key, allowInsecureLoopback: allowInsecureLoopback)
            }
            try requireCurrentProfile(revision)
            // Only a confirmed server acknowledgement permits local deletion.
            resetProfile()
        } catch {
            guard profileRevision == revision, !(error is CancellationError), !Task.isCancelled else { return }
            onFailure(error)
        }
    }

    private static let revocationNotConfirmedMessage =
        "Revocation was not confirmed. The local profile has been kept. Check relay admin or retry."

    /// A 401 from the relay means the credential itself is rejected: the
    /// controller was revoked (or deleted) on the server side already.
    static func isAlreadyRevoked(_ error: Error) -> Bool {
        if case ControllerClientError.http(status: 401, code: _) = error { return true }
        return false
    }

    // MARK: - Relay administration

    /// The selected relay advertises native administration and this
    /// controller holds `relay.admin`. A UI gate only: the relay checks the
    /// scope on every request.
    var canAdministerRelay: Bool {
        profile?.controller.scopes.contains(.relayAdmin) == true &&
            relayCapabilities?.supportsRelayAdministration == true
    }

    /// Re-reads the selected relay's public capabilities in the background.
    /// Concurrent callers share one in-flight fetch. Routine refreshes reuse a
    /// recent answer; `force: true` always starts a new read when none is in
    /// flight so reconnects pick up an upgraded relay right away. A failure
    /// keeps the last answer for the same relay; a profile change cancels it.
    func refreshRelayCapabilities(force: Bool = false) {
        guard let selected = profile else { return }
        if capabilitiesTask != nil { return }
        if !force, let fetched = capabilitiesFetchedAt,
           Date().timeIntervalSince(fetched) < Self.capabilitiesRefreshInterval { return }
        let revision = profileRevision
        capabilitiesTask = Task { [weak self, api, allowInsecureLoopback] in
            let result: RelayCapabilities?
            do {
                result = try await api.relayCapabilities(origin: selected.origin, allowInsecureLoopback: allowInsecureLoopback)
            } catch ControllerClientError.http(status: 404, code: _) {
                // Relays that predate capability negotiation administer nothing natively.
                result = nil
            } catch {
                guard let self, self.profileRevision == revision, !Task.isCancelled else { return }
                self.capabilitiesTask = nil
                return
            }
            guard let self, self.profileRevision == revision, !Task.isCancelled else { return }
            self.capabilitiesTask = nil
            self.capabilitiesFetchedAt = Date()
            if self.relayCapabilities != result { self.relayCapabilities = result }
        }
    }

    /// Runs one signed request for the selected relay. Every relay
    /// administration call goes through here:
    /// - with `expectedRelay`, runs only against that relay identity, so an
    ///   action confirmed for one relay never reaches another
    ///   (`CancellationError`);
    /// - ensures an access session (sharing an in-flight refresh);
    /// - on 401 retries once, refreshing only if no other request already
    ///   replaced the rejected token;
    /// - drops results and errors that arrive after the selected relay
    ///   changed (`CancellationError`);
    /// - on `403 insufficient_scope` re-reads `/me`, so a removed
    ///   `relay.admin` hides administration right away, then rethrows.
    func authorizedRequest<Value: Sendable>(
        expectedRelay: RelayAdminContext? = nil,
        _ operation: @escaping @Sendable (ControllerRequestCredentials) async throws -> Value
    ) async throws -> Value {
        guard let profile else { throw CancellationError() }
        if let expectedRelay, !expectedRelay.hasSameIdentity(as: RelayAdminContext(profile: profile)) {
            throw CancellationError()
        }
        let revision = profileRevision
        let session = try await ensureAccessSession(forceRefresh: accessToken == nil)
        try requireCurrentProfile(revision)
        do {
            return try await attemptAuthorized(operation, session: session, revision: revision)
        } catch ControllerClientError.http(status: 401, code: _) {
            try requireCurrentProfile(revision)
            let refreshed = try await ensureAccessSession(replacing: session.token)
            try requireCurrentProfile(revision)
            return try await attemptAuthorized(operation, session: refreshed, revision: revision)
        }
    }

    /// `authorizedRequest` with a relay administration client.
    func withRelayAdmin<Value: Sendable>(
        expectedRelay: RelayAdminContext? = nil,
        _ operation: @escaping @Sendable (RelayAdminClient) async throws -> Value
    ) async throws -> Value {
        try await authorizedRequest(expectedRelay: expectedRelay) { [api] credentials in
            try await operation(RelayAdminClient(api: api, credentials: credentials))
        }
    }

    private func attemptAuthorized<Value: Sendable>(
        _ operation: @Sendable (ControllerRequestCredentials) async throws -> Value,
        session: AccessSession, revision: UInt64
    ) async throws -> Value {
        let credentials = ControllerRequestCredentials(origin: session.profile.origin, accessToken: session.token,
                                                       signingKey: session.key, allowInsecureLoopback: allowInsecureLoopback)
        do {
            let value = try await operation(credentials)
            try requireCurrentProfile(revision)
            return value
        } catch {
            // Whatever failed (HTTP, transport, file), it belongs to the relay
            // that was selected when the request started.
            try requireCurrentProfile(revision)
            if case ControllerClientError.http(status: 403, code: "insufficient_scope") = error {
                // The relay re-reads scopes on every request; follow it now
                // instead of waiting for the next heartbeat.
                try? await synchronizeController(session: session, revision: revision)
                try requireCurrentProfile(revision)
            }
            throw error
        }
    }

    // MARK: - Device profile

    /// Sends the device profile when it differs from what this relay last
    /// accepted. Runs detached from the caller so pairing and presence never
    /// wait on it; unconfirmed reports retry with a bounded foreground backoff.
    func syncClientProfile(for expectedProfile: ControllerProfile, force: Bool = false) {
        let fingerprintOnRecord = profiles.reportedClientProfile(relayID: expectedProfile.relayID)
        let current = ControllerDeviceProfile.current()
        guard force || fingerprintOnRecord != current.fingerprint else { return }
        if !force, let attempt = profileSyncAttempt, attempt.relayID == expectedProfile.relayID,
           Date().timeIntervalSince(attempt.at) < 300 { return }
        profileSyncAttempt = (expectedProfile.relayID, Date())
        profileSyncTask?.cancel()
        profileSyncTask = Task { [weak self] in
            guard let self else { return }
            let revision = profileRevision
            do {
                var session = try await ensureAccessSession(forceRefresh: false)
                try requireCurrentProfile(revision)
                guard profile?.hasSameIdentity(as: expectedProfile) == true else { return }
                let acceptedVersion: Int64?
                do {
                    acceptedVersion = try await api.updateClientProfile(origin: session.profile.origin, profile: current,
                        accessToken: session.token, signingKey: session.key, allowInsecureLoopback: allowInsecureLoopback)
                } catch ControllerClientError.http(status: 401, code: _) {
                    try requireCurrentProfile(revision)
                    session = try await ensureAccessSession(replacing: session.token)
                    try requireCurrentProfile(revision)
                    guard profile?.hasSameIdentity(as: expectedProfile) == true else { return }
                    acceptedVersion = try await api.updateClientProfile(origin: session.profile.origin, profile: current,
                        accessToken: session.token, signingKey: session.key, allowInsecureLoopback: allowInsecureLoopback)
                }
                try requireCurrentProfile(revision)
                if acceptedVersion == ControllerClientProfile.schemaVersion {
                    profiles.setReportedClientProfile(current.fingerprint, relayID: expectedProfile.relayID)
                }
            } catch {
                // Old relays answer 404/405; the next eligible foreground attempt retries.
            }
        }
    }

    /// Owned by the root view's foreground task, including while a session is open.
    /// No background keepalive or presence for unselected saved relays.
    func maintainPresence(for expectedProfile: ControllerProfile) async {
        syncClientProfile(for: expectedProfile)
        while !Task.isCancelled, profile?.hasSameIdentity(as: expectedProfile) == true {
            if isBusy {
                do { try await Task.sleep(seconds: 1) } catch { return }
                continue
            }
            do {
                try await sendPresence(for: expectedProfile)
                syncClientProfile(for: expectedProfile)
            } catch is CancellationError { return }
            catch ControllerClientError.http(status: 404, code: _) { return }
            catch ControllerClientError.http(status: 405, code: _) { return }
            catch ControllerClientError.http(status: 401, code: _) { return }
            catch { /* Transient failures let the server lease expire. */ }
            do { try await Task.sleep(seconds: 30) } catch { return }
        }
    }

    func sendPresence(for expectedProfile: ControllerProfile) async throws {
        guard profile?.hasSameIdentity(as: expectedProfile) == true, !isRevoking else { throw CancellationError() }
        let revision = profileRevision
        var session = try await ensureAccessSession(forceRefresh: false)
        try requireCurrentProfile(revision)
        guard !isRevoking else { throw CancellationError() }
        let telemetry = ControllerDeviceProfile.telemetry(network: networkPath.current)
        do {
            try await api.heartbeat(origin: session.profile.origin, telemetry: telemetry, accessToken: session.token,
                signingKey: session.key, allowInsecureLoopback: allowInsecureLoopback)
        } catch ControllerClientError.http(status: 401, code: _) {
            try requireCurrentProfile(revision)
            guard !isRevoking else { throw CancellationError() }
            session = try await ensureAccessSession(replacing: session.token)
            try requireCurrentProfile(revision)
            guard !isRevoking else { throw CancellationError() }
            try await api.heartbeat(origin: session.profile.origin, telemetry: telemetry, accessToken: session.token,
                signingKey: session.key, allowInsecureLoopback: allowInsecureLoopback)
        }
        try requireCurrentProfile(revision)
        try await synchronizeController(session: session, revision: revision)
    }

    /// Authorization is mutable; the relay identity and pairing key are not.
    private func synchronizeController(session: AccessSession, revision: UInt64) async throws {
        controllerSyncRevision &+= 1
        let syncRevision = controllerSyncRevision
        let controller = try await api.controllerInfo(origin: session.profile.origin,
            accessToken: session.token, signingKey: session.key, allowInsecureLoopback: allowInsecureLoopback)
        try requireCurrentProfile(revision)
        guard controllerSyncRevision == syncRevision else { return }
        guard let current = profile, current.hasSameIdentity(as: session.profile),
              controller.id == current.controller.id else { throw ControllerClientError.invalidResponse }
        if let previous = current.controller.authorizationRevision,
           (controller.authorizationRevision ?? 0) < previous {
            throw ControllerClientError.invalidResponse
        }
        guard controller != current.controller else { return }
        let updated = ControllerProfile(origin: current.origin, relayID: current.relayID, controller: controller)
        guard let credential = try keychain.loadCredential(relayID: current.relayID) else {
            throw ControllerClientError.corruptCredential
        }
        try keychain.save(ControllerRefreshCredential(origin: current.origin, relayID: current.relayID,
            controller: controller, refreshToken: credential.refreshToken, refreshExpiresAt: credential.refreshExpiresAt))
        try profiles.save(updated)
        savedProfiles = try profiles.loadAll()
        profile = updated
    }

    /// The session to retry with after `rejectedToken` got a 401. The relay
    /// deletes every access token when it issues a new one, so refreshing
    /// again after a concurrent request already did would revoke the token
    /// that request just obtained. Refresh only while the rejected token is
    /// still the current one; otherwise retry with (or wait for) the newer one.
    private func ensureAccessSession(replacing rejectedToken: String) async throws -> AccessSession {
        try await ensureAccessSession(forceRefresh: accessToken == nil || accessToken == rejectedToken)
    }

    private func ensureAccessSession(forceRefresh: Bool) async throws -> AccessSession {
        try Task.checkCancellation()
        guard let profile else { throw ControllerClientError.corruptCredential }
        let revision = profileRevision
        let key = try signingKey(relayID: profile.relayID)
        let minimumLifetime = Int64(Date().timeIntervalSince1970) + 30
        // If a refresh is already in flight, the relay is rotating/revoking the
        // old token; wait for that refresh rather than handing out the old token.
        if !forceRefresh, refreshOperation == nil,
           let accessToken, let accessExpiresAt, accessExpiresAt > minimumLifetime {
            return AccessSession(profile: profile, token: accessToken, key: key)
        }
        if refreshOperation == nil {
            guard let credential = try keychain.loadCredential(relayID: profile.relayID) else {
                throw ControllerClientError.corruptCredential
            }
            guard credential.origin == profile.origin,
                  credential.controller.id == profile.controller.id else {
                throw ControllerClientError.corruptCredential
            }
            let task = Task { @MainActor in
                let tokens = try await api.refresh(
                    origin: profile.origin,
                    refreshToken: credential.refreshToken,
                    signingKey: key,
                    allowInsecureLoopback: allowInsecureLoopback
                )
                try requireCurrentProfile(revision)
                let renewed = ControllerRefreshCredential(
                    origin: profile.origin,
                    relayID: profile.relayID,
                    controller: self.profile?.controller ?? profile.controller,
                    refreshToken: tokens.refreshToken,
                    refreshExpiresAt: tokens.refreshExpiresAt
                )
                try keychain.save(renewed)
                accessToken = tokens.accessToken
                accessExpiresAt = tokens.accessExpiresAt
                return AccessSession(profile: profile, token: tokens.accessToken, key: key)
            }
            refreshOperation = (UUID(), task)
        }
        guard let operation = refreshOperation else { throw CancellationError() }
        defer {
            if refreshOperation?.id == operation.id { refreshOperation = nil }
        }
        let session = try await operation.task.value
        try requireCurrentProfile(revision)
        return session
    }

    private func loadDevices(session: AccessSession, revision: UInt64) async throws {
        try requireCurrentProfile(revision)
        try await synchronizeController(session: session, revision: revision)
        _ = try await refreshDevicesCoalesced(session: session, revision: revision)
    }

    /// Reads `/api/controller/devices` once for concurrent callers sharing the
    /// same profile revision and access token, publishing the result to `devices`.
    /// Rejects stale completions if the token rotated (or started rotating)
    /// while the read was in flight so an older-token response never overwrites
    /// a newer list or drives signaling decisions.
    private func refreshDevicesCoalesced(session: AccessSession, revision: UInt64) async throws -> [ControllerDevice] {
        try requireCurrentProfile(revision)
        guard refreshOperation == nil, accessToken == session.token else {
            throw ControllerClientError.invalidToken
        }
        let operation: (id: UUID, token: String, task: Task<[ControllerDevice], Error>)
        if let active = devicesRefreshOperation, active.token == session.token {
            operation = active
        } else {
            let task = Task { @MainActor [api, allowInsecureLoopback] in
                let loaded = try await api.devices(
                    origin: session.profile.origin,
                    accessToken: session.token,
                    signingKey: session.key,
                    allowInsecureLoopback: allowInsecureLoopback
                )
                try self.requireCurrentProfile(revision)
                guard self.refreshOperation == nil, self.accessToken == session.token else {
                    throw ControllerClientError.invalidToken
                }
                self.devices = loaded
                return loaded
            }
            let created = (UUID(), session.token, task)
            devicesRefreshOperation = created
            operation = created
        }
        defer {
            if devicesRefreshOperation?.id == operation.id { devicesRefreshOperation = nil }
        }
        let loaded = try await operation.task.value
        try requireCurrentProfile(revision)
        guard refreshOperation == nil, accessToken == session.token else {
            throw ControllerClientError.invalidToken
        }
        return loaded
    }

    private func signingKey(relayID: String) throws -> ControllerSigningKey {
        if let key = signingKeys[relayID] { return key }
        let key = try keychain.loadOrCreateSigningKey(relayID: relayID)
        signingKeys[relayID] = key
        return key
    }

    private func requireCurrentProfile(_ revision: UInt64) throws {
        try Task.checkCancellation()
        guard profileRevision == revision else { throw CancellationError() }
    }

    /// `keepingCapabilities` leaves the selected relay's capabilities in
    /// place for work that may still fail without changing the profile
    /// (pairing); the in-flight read is cancelled either way.
    private func invalidateProfileRequests(keepingCapabilities: Bool = false) {
        profileRevision &+= 1
        refreshOperation?.task.cancel()
        refreshOperation = nil
        refreshDevicesTask?.task.cancel()
        refreshDevicesTask = nil
        devicesRefreshOperation?.task.cancel()
        devicesRefreshOperation = nil
        profileSyncTask?.cancel()
        profileSyncTask = nil
        capabilitiesTask?.cancel()
        capabilitiesTask = nil
        if !keepingCapabilities { forgetRelayCapabilities() }
        relayDeletionFailure = nil
        isBusy = false
        presentedError = nil
    }

    private func forgetRelayCapabilities() {
        capabilitiesTask?.cancel()
        capabilitiesTask = nil
        capabilitiesFetchedAt = nil
        if relayCapabilities != nil { relayCapabilities = nil }
    }

    private static var debugLoopbackEnabled: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["RCTL_CONTROLLER_ALLOW_INSECURE_LOOPBACK"] == "1" ||
            ProcessInfo.processInfo.arguments.contains("--rctl-allow-insecure-loopback")
#else
        false
#endif
    }

    nonisolated static let invalidPairingCodeMessage = "This isn't a valid pairing code. Create a new one in relay admin."
    nonisolated static let relayUnreachableMessage = "Can't reach the relay. Check your connection and try again."
    nonisolated static let relayTimeoutMessage = "The relay didn't respond in time. Try again."

    /// User-facing copy for relay, pairing and session errors: what happened
    /// and what to do next. Never includes secrets or raw payloads.
    nonisolated static func message(for error: Error) -> String {
        switch error {
        case ControllerProfileStoreError.duplicateIdentity:
            "This relay identity conflicts with a saved profile. Existing credentials were not replaced."
        case let error as SessionPreflightError:
            error.localizedDescription
        case ControllerClientError.expiredPairing:
            "The pairing code expired. Create a new one in relay admin."
        case ControllerClientError.incompatibleProtocol:
            "This controller and relay use incompatible protocol versions."
        case ControllerClientError.unsupportedPairingVersion:
            "This pairing code is from a newer relay. Update the app, then scan the code again."
        case ControllerClientError.insecureRelayOrigin:
            "Pairing requires an HTTPS relay."
        // The only decoding the model does itself is the pairing payload;
        // relay responses surface as `invalidResponse`.
        case ControllerClientError.invalidPairing, ControllerClientError.invalidRelayOrigin, is DecodingError:
            invalidPairingCodeMessage
        case ControllerClientError.relayIdentityMismatch,
             ControllerClientError.http(status: 401, code: "relay_identity_mismatch"):
            "The relay identity does not match this pairing code. Create a new code on the intended relay."
        case let ControllerClientError.http(status, code):
            "Relay request failed (\(status), \(code))."
        case ControllerClientError.corruptCredential:
            "The local controller credential is missing or damaged. Reset this profile and pair again."
        case let error as URLError:
            transportMessage(for: error)
        default:
            "The request could not be completed."
        }
    }

    private nonisolated static func transportMessage(for error: URLError) -> String {
        switch error.code {
        case .timedOut:
            relayTimeoutMessage
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
             .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            relayUnreachableMessage
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .clientCertificateRequired:
            "Can't establish a secure connection to the relay. Check its certificate and try again."
        default:
            "The request could not be completed."
        }
    }

    private enum SessionPreflightError: LocalizedError {
        case deviceUnavailable
        case deviceOffline
        case incompatibleDevice(String?)
        case deviceUpdateRequired(String?)
        case unsupportedMedia(ControllerMediaRole)
        case missingScope(ControllerScope)

        var errorDescription: String? {
            switch self {
            case .deviceUnavailable:
                "This device is no longer available. Refresh the device list."
            case .deviceOffline:
                "The device is offline. Wait for it to reconnect and try again."
            case let .incompatibleDevice(reason):
                reason ?? "The device uses an incompatible protocol version."
            case let .deviceUpdateRequired(version):
                if let version {
                    "Update rctld \(version) before using the native controller. Browser control remains available."
                } else {
                    "Update rctld before using the native controller. Browser control remains available."
                }
            case let .unsupportedMedia(media):
                switch media {
                case .screen:
                    "This rctld build does not support native screen streaming."
                case .camera:
                    "This rctld build does not support native camera streaming."
                }
            case let .missingScope(scope):
                "This controller does not have the \(scope.rawValue) permission. Pair it again with the required access."
            }
        }
    }

    private struct AccessSession {
        let profile: ControllerProfile
        let token: String
        let key: ControllerSigningKey
    }
}
