import Foundation
import RctlClient

/// The audit feed, newest first.
struct RelayAdminActivityFeed: Equatable, Sendable {
    var entries: [RelayAdminAuditEntry]
    /// Older rows may exist (the last page was full).
    var hasMore: Bool
}

/// The relay's activity log. Polling reads the newest page and merges it
/// above what is shown; `loadMore()` pages back with `before_id`.
@MainActor
final class RelayAdminActivityStore: RelayAdminStore<RelayAdminActivityFeed> {
    static let pageSize = 100
    @Published private(set) var isLoadingMore = false
    @Published private(set) var loadMoreFailure: RelayAdminFailure?

    init(service: RelayAdminService) {
        super.init(section: .activity, service: service)
    }

    override func load(using service: RelayAdminService) async throws -> RelayAdminActivityFeed {
        let page = try await service.audit(limit: Self.pageSize, beforeID: nil)
        return RelayAdminActivityFeed(entries: page, hasMore: page.count >= Self.pageSize)
    }

    override var pollingInterval: TimeInterval { 30 }

    override func merge(_ fresh: RelayAdminActivityFeed, into current: RelayAdminActivityFeed?) -> RelayAdminActivityFeed {
        Self.merge(fresh, into: current)
    }

    /// New rows go on top. When the fresh page does not reach what is shown
    /// (more than a page arrived), older rows are dropped rather than leaving
    /// a silent gap; `hasMore` lets the user page back.
    static func merge(_ fresh: RelayAdminActivityFeed, into current: RelayAdminActivityFeed?) -> RelayAdminActivityFeed {
        guard let current, let oldestFresh = fresh.entries.last?.id, let newestShown = current.entries.first?.id else { return fresh }
        guard oldestFresh <= newestShown else { return fresh }
        let older = current.entries.filter { $0.id < oldestFresh }
        return RelayAdminActivityFeed(entries: fresh.entries + older, hasMore: older.isEmpty ? fresh.hasMore : current.hasMore)
    }

    var entries: [RelayAdminAuditEntry] { value?.entries ?? [] }

    /// Appends the next older page. Does nothing while a page is loading or
    /// when there is nothing more.
    func loadMore() async {
        guard let feed = value, feed.hasMore, !isLoadingMore, let oldest = feed.entries.last?.id else { return }
        let generation = generation
        isLoadingMore = true
        loadMoreFailure = nil
        defer { if self.generation == generation { isLoadingMore = false } }
        do {
            let page = try await service.audit(limit: Self.pageSize, beforeID: oldest)
            // A refresh that replaced the tail meanwhile (more than a page of
            // new rows) would leave a gap above this page: drop it, and the
            // user pages back again from the new tail.
            guard self.generation == generation, let current = value, current.entries.last?.id == oldest else { return }
            let known = Set(current.entries.map(\.id))
            replaceValue(RelayAdminActivityFeed(entries: current.entries + page.filter { !known.contains($0.id) },
                                                hasMore: page.count >= Self.pageSize))
        } catch {
            guard self.generation == generation else { return }
            let failure = RelayAdminFailure(error)
            if !failure.isSilent { loadMoreFailure = failure }
        }
    }

    override func didReset() {
        isLoadingMore = false
        loadMoreFailure = nil
    }
}
