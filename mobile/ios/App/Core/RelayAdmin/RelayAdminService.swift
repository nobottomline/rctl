import Foundation
import RctlClient

/// Every native relay administration operation (protocol/controller-admin-v1.md).
///
/// `LiveRelayAdminService` talks to the selected relay through
/// `ControllerAppModel`; `DemoRelayAdminService` is an in-memory relay for
/// `--rctl-demo`, UI tests and screenshots. Stores depend only on this
/// protocol, so screens and tests never know which one they use.
///
/// Errors are `ControllerClientError.http(status:code:)` with the relay's
/// error code, transport errors, or `CancellationError` when the selected
/// relay changed while the request ran. Turn them into copy with
/// `RelayAdminFailure`.
@MainActor
protocol RelayAdminService: AnyObject {
    /// The controller this phone is paired as, so lists can mark "This iPhone".
    var currentControllerID: String? { get }

    // MARK: Relay
    func status() async throws -> RelayAdminStatus
    func hostUpdates() async throws -> RelayAdminHostUpdates
    func checkHostUpdates() async throws -> RelayAdminHostUpdates
    func installHostUpdate(version: String) async throws -> RelayAdminHostUpdates
    func setHostUpdatePolicy(_ policy: RelayAdminHostUpdates.Policy) async throws -> RelayAdminHostUpdates

    // MARK: Browser sessions
    func browserSessions() async throws -> [RelayAdminBrowserSession]
    func revokeBrowserSession(id: String) async throws
    func revokeAllBrowserSessions() async throws -> RelayAdminRevokeResult

    // MARK: Activity
    func audit(limit: Int, beforeID: Int64?) async throws -> [RelayAdminAuditEntry]

    // MARK: Devices
    func devices() async throws -> [RelayAdminDevice]
    func approveDevice(id: String) async throws
    func revokeDevice(id: String) async throws
    func deleteDevice(id: String) async throws
    func updateDevice(id: String) async throws -> RelayAdminDeviceUpdateJob
    func deviceInfo(id: String) async throws -> RelayAdminDeviceInfo
    func deviceDiagnostics(id: String) async throws -> RelayAdminDiagnostics
    func deviceUpdateStatus(id: String) async throws -> RelayAdminDeviceUpdateStatus
    func deviceLocalAccess(id: String) async throws -> RelayAdminLocalAccess
    func setDeviceLocalAccess(id: String, enabled: Bool) async throws -> RelayAdminLocalAccess
    func respringDevice(id: String) async throws

    // MARK: Enrollment
    func enrollments() async throws -> [RelayAdminEnrollment]
    func createEnrollment(_ request: RelayAdminEnrollmentRequest) async throws -> RelayAdminCreatedEnrollment
    func downloadDevicePackage(_ request: RelayAdminPackageRequest, to destination: URL) async throws -> RelayAdminDevicePackage
    func revokeEnrollment(id: String) async throws
    func deleteEnrollment(id: String) async throws
    func clearEnrollmentHistory() async throws -> Int

    // MARK: Controllers
    func controllers() async throws -> [RelayAdminController]
    func createControllerPairing(_ request: RelayAdminPairingRequest) async throws -> ControllerPairingPayload
    func revokeControllerPairing(id: String) async throws
    func renameController(id: String, name: String) async throws -> String
    /// `scopes` is the complete raw set, including scopes this app does not recognize.
    func updateControllerPermissions(id: String, scopes: [String], expectedRevision: Int64) async throws -> RelayAdminControllerPermissions
    @discardableResult
    func revokeController(id: String) async throws -> RelayAdminControllerRevocation
    func deleteController(id: String) async throws
    func clearControllerHistory() async throws -> Int

    // MARK: Guest access
    func guestGrants() async throws -> [RelayAdminGuestGrant]
    func createGuestGrant(_ request: RelayAdminGuestRequest) async throws -> RelayAdminGuestInvitation
    func updateGuestPermissions(id: String, permissions: [String], expectedRevision: Int64) async throws -> RelayAdminGuestDisconnect
    func revokeGuestGrant(id: String) async throws -> RelayAdminGuestDisconnect
    func revokeAllGuestGrants() async throws -> RelayAdminGuestDisconnect
    func deleteGuestGrant(id: String) async throws
}

/// "Token only" enrollment for the manual package workflow.
struct RelayAdminEnrollmentRequest: Equatable, Sendable {
    var label: String?
    /// -1 creates a token that never expires.
    var ttlSeconds: Int
}

/// A personalized device package for one jailbreak flavor.
struct RelayAdminPackageRequest: Equatable, Sendable {
    var deviceName: String
    var architecture: RelayAdminPackageArchitecture?
    var ttlSeconds: Int
}

struct RelayAdminPairingRequest: Equatable, Sendable {
    var name: String
    /// Device scopes only; `relay.admin` is granted in the browser.
    var scopes: [ControllerScope]
    var ttlSeconds: Int
}

struct RelayAdminGuestRequest: Equatable, Sendable {
    var deviceID: String
    var label: String
    var permissions: [String]
    var ttlSeconds: Int
    /// Off keeps media on TURN so the guest never learns network addresses.
    var allowDirect: Bool
}

/// Choices the browser admin offers, shared so every screen uses the same values.
enum RelayAdminChoices {
    /// Enrollment token lifetimes; -1 never expires.
    static let enrollmentLifetimes: [(title: String, seconds: Int)] = [
        ("30 minutes", 1_800), ("1 hour", 3_600), ("6 hours", 21_600), ("1 day", 86_400),
        ("7 days", 604_800), ("30 days", 2_592_000), ("Never", -1),
    ]
    static let defaultEnrollmentLifetime = 1_800

    static let pairingLifetimes: [(title: String, seconds: Int)] = [("2 min", 120), ("5 min", 300), ("10 min", 600)]
    static let defaultPairingLifetime = 300
    static let defaultPairingName = "My phone"

    static let guestLifetimes: [(title: String, seconds: Int)] = [
        ("5 minutes", 300), ("15 minutes", 900), ("1 hour", 3_600), ("4 hours", 14_400), ("24 hours", 86_400),
    ]
    static let defaultGuestLifetime = 3_600
    static let defaultGuestLabel = "Guest"

    /// Names, labels and controller names are limited to 80 characters by the relay.
    static let maximumNameLength = 80

    /// `text` within the relay's name limit. The relay counts runes (Unicode
    /// scalars), so "👍🏽" is two; the cut falls between whole characters.
    static func clampedName(_ text: String, limit: Int = maximumNameLength) -> String {
        guard text.unicodeScalars.count > limit else { return text }
        var scalars = 0
        var end = text.startIndex
        for index in text.indices {
            let next = scalars + text[index].unicodeScalars.count
            guard next <= limit else { break }
            scalars = next
            end = text.index(after: index)
        }
        return String(text[..<end])
    }

    /// Whether `text` is over the relay's name limit.
    static func exceedsNameLimit(_ text: String) -> Bool {
        text.unicodeScalars.count > maximumNameLength
    }
}
