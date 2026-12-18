import Foundation
import RctlClient

/// Browser admin sessions. A native controller holds no browser session, so
/// none is ever "this device". The relay refuses to sign out a browser that
/// signed in during the last ten minutes (`session_recently_authenticated`).
@MainActor
final class RelayAdminSessionsStore: RelayAdminStore<[RelayAdminBrowserSession]> {
    /// Browser sessions younger than this can only be signed out from a browser.
    nonisolated static let recentSignInWindow: TimeInterval = 10 * 60

    init(service: RelayAdminService) {
        super.init(section: .sessions, service: service)
    }

    override func load(using service: RelayAdminService) async throws -> [RelayAdminBrowserSession] {
        try await service.browserSessions().sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    /// Whether the relay will refuse to revoke this session for a controller.
    func isRecentlySignedIn(_ session: RelayAdminBrowserSession, now: Date = Date()) -> Bool {
        now.timeIntervalSince1970 - Double(session.createdAt) < Self.recentSignInWindow
    }

    func revoke(id: String) async throws {
        try await mutate("revoke:\(id)", refreshing: [.overview, .activity]) { try await $0.revokeBrowserSession(id: id) }
    }

    /// Signs out every browser session older than ten minutes. Returns how many.
    func revokeAll() async throws -> Int {
        try await mutate("revoke-all", refreshing: [.overview, .activity]) { try await $0.revokeAllBrowserSessions().revoked ?? 0 }
    }
}
