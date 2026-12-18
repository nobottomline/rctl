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
    private var devicesDirty = false
    static let retention: TimeInterval = 30
    static let capacity = 64

    var devices: [DiscoveredLocalDevice] {
        if !devicesDirty {
            return cachedDevices
        }
        return Self.sortedDevices(from: entries)
    }

    private static func sortedDevices(from entries: [LocalServiceIdentity: Entry]) -> [DiscoveredLocalDevice] {
        var list: [DiscoveredLocalDevice] = []
        list.reserveCapacity(entries.count)
        for entry in entries.values {
            list.append(entry.device)
        }
        list.sort { $0.id.name < $1.id.name }
        return list
    }

    private mutating func rebuildCache() {
        cachedDevices = Self.sortedDevices(from: entries)
        devicesDirty = false
    }

    mutating func update(_ sources: [LocalServiceIdentity: [UInt32]], changed: Set<LocalServiceIdentity>, now: TimeInterval) {
        var mutated = false
        for id in entries.keys where sources[id] == nil {
            guard var entry = entries[id], entry.missingSince == nil else { continue }
            revision &+= 1
            entry.revision = revision
            entry.missingSince = now
            entry.retryAt = nil
            entry.device.isPresent = false
            entry.device.endpoint = nil
            entry.device.error = .unavailable
            entries[id] = entry
            missingCount &+= 1
            mutated = true
        }
        if expire(now: now) {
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

    @discardableResult
    mutating func expire(now: TimeInterval) -> Bool {
        guard missingCount > 0 else { return false }
        var expiredAny = false
        for id in entries.keys {
            if let since = entries[id]?.missingSince, now - since >= Self.retention {
                entries[id] = nil
                missingCount &-= 1
                expiredAny = true
            }
        }
        if expiredAny {
            rebuildCache()
        }
        return expiredAny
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
