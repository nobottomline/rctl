import Foundation
import RctlClient

/// Enrollment tokens and personalized device packages. Created tokens and
/// packages are returned once to the caller and never kept here.
@MainActor
final class RelayAdminEnrollmentStore: RelayAdminStore<[RelayAdminEnrollment]> {
    /// Last jailbreak architecture picked in Pair a device during this session.
    /// Cleared when the relay changes or administration ends.
    var preferredPackageArchitecture: RelayAdminPackageArchitecture?

    init(service: RelayAdminService) {
        super.init(section: .enrollment, service: service)
    }

    override func didReset() {
        preferredPackageArchitecture = nil
    }

    override func load(using service: RelayAdminService) async throws -> [RelayAdminEnrollment] {
        try await service.enrollments().sorted { $0.createdAt > $1.createdAt }
    }

    var active: [RelayAdminEnrollment] { (value ?? []).filter(\.isActive) }
    /// Used, expired and revoked tokens.
    var history: [RelayAdminEnrollment] { (value ?? []).filter { !$0.isActive } }

    /// A token for the manual package workflow.
    func createToken(label: String?, ttlSeconds: Int) async throws -> RelayAdminCreatedEnrollment {
        try await mutate("create-token") { try await $0.createEnrollment(RelayAdminEnrollmentRequest(label: label, ttlSeconds: ttlSeconds)) }
    }

    /// Streams a personalized package into `file` (from `TemporaryShareFiles`).
    /// The package embeds a one-time enrollment credential, so any failure —
    /// before, during or after streaming, including a relay switch that
    /// discards a finished download — deletes the file and its directory.
    func downloadPackage(_ request: RelayAdminPackageRequest, to file: TemporaryShareFile) async throws -> RelayAdminDevicePackage {
        try await download(request, to: file.url, discard: file.remove)
    }

    /// Streams a personalized package to `destination` (an app-private
    /// temporary file); any failure deletes it. Prefer the
    /// `TemporaryShareFile` overload, which also removes the directory.
    func downloadPackage(_ request: RelayAdminPackageRequest, to destination: URL) async throws -> RelayAdminDevicePackage {
        try await download(request, to: destination) { try? FileManager.default.removeItem(at: destination) }
    }

    /// The one place a failed download is cleaned up.
    private func download(_ request: RelayAdminPackageRequest, to destination: URL,
                          discard: () -> Void) async throws -> RelayAdminDevicePackage {
        do {
            return try await mutate("download-package") { try await $0.downloadDevicePackage(request, to: destination) }
        } catch {
            discard()
            throw error
        }
    }

    func revoke(id: String) async throws {
        try await mutate("revoke:\(id)") { try await $0.revokeEnrollment(id: id) }
    }

    func delete(id: String) async throws {
        try await mutate("delete:\(id)") { try await $0.deleteEnrollment(id: id) }
    }

    /// Removes used, expired and revoked tokens. Returns how many.
    func clearHistory() async throws -> Int {
        try await mutate("clear-history") { try await $0.clearEnrollmentHistory() }
    }
}
