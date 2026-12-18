import Foundation

/// Bounded presentation and retry state. Missing services are never connectable
/// from a cached endpoint; an explicit selection must resolve DNS again.
struct LocalDiscoveryCatalog {
    struct Entry {
        var device: DiscoveredLocalDevice
        var revision: UInt64
        var missingSince: TimeInterval?
        var retryAt: TimeInterval?
        var failures = 0
    }

    private(set) var entries: [LocalServiceIdentity: Entry] = [:]
    private var revision: UInt64 = 0
    private var missingCount = 0
    private var cachedDevices: [DiscoveredLocalDevice] = []
    static let retention: TimeInterval = 30
    static let capacity = 64

    var devices: [DiscoveredLocalDevice] {
        cachedDevices
    }

    private mutating func rebuildCache() {
        var list: [DiscoveredLocalDevice] = []
        list.reserveCapacity(entries.count)
        for entry in entries.values {
            list.append(entry.device)
        }
        list.sort { $0.id.name < $1.id.name }
        cachedDevices = list
    }

    mutating func update(_ sources: [LocalServiceIdentity: [UInt32]], changed: Set<LocalServiceIdentity>, now: TimeInterval) {
        var mutated = false
        // Mutate values in place via indices so iterating keys never forces a Dictionary COW copy.
        var idx = entries.startIndex
        while idx != entries.endIndex {
            let id = entries.keys[idx]
            if sources[id] == nil, entries.values[idx].missingSince == nil {
                revision &+= 1
                entries.values[idx].revision = revision
                entries.values[idx].missingSince = now
                entries.values[idx].retryAt = nil
                entries.values[idx].device.isPresent = false
                entries.values[idx].device.endpoint = nil
                entries.values[idx].device.error = .unavailable
                missingCount &+= 1
                mutated = true
            }
            entries.formIndex(after: &idx)
        }
        if expireEntries(now: now) {
            mutated = true
        }
        for (id, interfaces) in sources.prefix(Self.capacity) {
            if let entry = entries[id], entry.missingSince == nil, !changed.contains(id) { continue }
            if let existing = entries[id] {
                if existing.missingSince != nil { missingCount &-= 1 }
            } else if entries.count >= Self.capacity {
                guard missingCount > 0 else { continue }
                var oldestID: LocalServiceIdentity?
                var oldestTime = TimeInterval.infinity
                for (candidateID, candidate) in entries {
                    if let since = candidate.missingSince, since < oldestTime {
                        oldestTime = since
                        oldestID = candidateID
                    }
                }
                guard let oldestID else { continue }
                entries[oldestID] = nil
                missingCount &-= 1
            }
            revision &+= 1
            entries[id] = Entry(device: .init(id: id, interfaces: Array(interfaces.prefix(8)), endpoint: nil, error: nil), revision: revision)
            mutated = true
        }
        if mutated {
            rebuildCache()
        }
    }

    private mutating func expireEntries(now: TimeInterval) -> Bool {
        guard missingCount > 0 else { return false }
        var expiredIDs: [LocalServiceIdentity] = []
        for (id, entry) in entries {
            if let since = entry.missingSince, now - since >= Self.retention {
                expiredIDs.append(id)
            }
        }
        guard !expiredIDs.isEmpty else { return false }
        for id in expiredIDs {
            entries.removeValue(forKey: id)
            missingCount &-= 1
        }
        return true
    }

    @discardableResult
    mutating func expire(now: TimeInterval) -> Bool {
        guard expireEntries(now: now) else { return false }
        rebuildCache()
        return true
    }

    func hasReady(now: TimeInterval) -> Bool {
        for entry in entries.values {
            if entry.missingSince == nil && entry.device.endpoint == nil &&
                (entry.device.error == nil || (entry.retryAt.map { $0 <= now } ?? false)) {
                return true
            }
        }
        return false
    }

    func ready(now: TimeInterval) -> [Entry] {
        var list: [Entry] = []
        for entry in entries.values {
            if entry.missingSince == nil && entry.device.endpoint == nil &&
                (entry.device.error == nil || (entry.retryAt.map { $0 <= now } ?? false)) {
                list.append(entry)
            }
        }
        if list.count > 1 {
            list.sort { $0.device.id.name < $1.device.id.name }
        }
        return list
    }

    mutating func complete(_ id: LocalServiceIdentity, revision: UInt64,
                           result: Result<ResolvedLocalDevice, LocalDiscoveryError>, now: TimeInterval) {
        guard var entry = entries[id], entry.revision == revision, entry.missingSince == nil else { return }
        switch result {
        case .success(let endpoint):
            entry.device.endpoint = endpoint
            entry.device.error = nil
            entry.retryAt = nil
            entry.failures = 0
        case .failure(let error):
            entry.device.endpoint = nil
            entry.device.error = error
            switch error {
            case .unavailable, .timedOut, .busy:
                entry.retryAt = now + min(30, Double(1 << min(entry.failures, 5)))
                entry.failures = min(entry.failures + 1, 5)
            case .unsupportedNetwork, .unsupportedVersion, .malformedRecord:
                entry.retryAt = nil
            }
        }
        entries[id] = entry
        rebuildCache()
    }
}
