import Darwin
import dnssd
import Foundation

/// DNS-only resolution. No TCP connection or HTTP request occurs here.
@MainActor
public final class LocalDeviceResolver {
    private var queries: [UUID: LocalDNSQuery] = [:]
    public init() {}

    public func resolve(_ identity: LocalServiceIdentity, interfaceIndices: [UInt32], userInitiated: Bool = false) async throws -> ResolvedLocalDevice {
        let end = ProcessInfo.processInfo.systemUptime + (userInitiated ? 20 : 5)
        var lastError: Error = LocalDiscoveryError.unsupportedNetwork
        var seen = Set<UInt32>()
        let interfaces = interfaceIndices.prefix(8).filter { seen.insert($0).inserted }
        guard !interfaces.isEmpty else { throw lastError }
        for attempt in 0..<(userInitiated ? 4 : 1) {
            if attempt > 0 { try await Task.sleep(nanoseconds: 250_000_000) }
            for index in interfaces {
                try Task.checkCancellation()
                let remaining = end - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw LocalDiscoveryError.timedOut }
                let budget = min(remaining, interfaces.count > 1 ? 2 : 5)
                do { return try await resolve(identity, interfaceIndex: index, timeout: budget, wakeOnResolve: userInitiated) }
                catch is CancellationError { throw CancellationError() }
                catch LocalDiscoveryError.malformedRecord { throw LocalDiscoveryError.malformedRecord }
                catch LocalDiscoveryError.unsupportedVersion { throw LocalDiscoveryError.unsupportedVersion }
                catch { lastError = error }
            }
        }
        throw lastError
    }

    /// `timeout` is in seconds, clamped to 0...5 (NaN counts as 0).
    public func resolve(_ identity: LocalServiceIdentity, interfaceIndex: UInt32, timeout: TimeInterval = 5, wakeOnResolve: Bool = false) async throws -> ResolvedLocalDevice {
        try Task.checkCancellation()
        guard queries.count < 4 else { throw LocalDiscoveryError.busy }
        let id = UUID()
        let bounded = timeout.isNaN ? 0 : min(max(timeout, 0), 5)
        let query = LocalDNSQuery(identity: identity, interfaceIndex: interfaceIndex, timeout: bounded, wakeOnResolve: wakeOnResolve)
        queries[id] = query
        defer { queries[id] = nil }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { query.start($0) }
        } onCancel: {
            Task { @MainActor in query.finish(.failure(CancellationError())) }
        }
    }

    public func cancelAll() {
        for query in queries.values { query.finish(.failure(CancellationError())) }
        queries.removeAll()
    }
}

/// Holds `DNSServiceRef` handles and a weak back-reference to `LocalDNSQuery`.
/// Passed as the mDNS C callback `context` so off-main-thread deallocation can
/// retain the box until `DNSServiceRefDeallocate` runs on `.main`, preventing
/// any use-after-free while `query` safely zeroes on deinit.
private final class DNSRefBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var queryRef: LocalDNSQuery?
    private var resolveRef: DNSServiceRef?
    private var addressRef: DNSServiceRef?

    func setQuery(_ query: LocalDNSQuery?) {
        lock.lock(); queryRef = query; lock.unlock()
    }

    func takeQuery() -> LocalDNSQuery? {
        lock.lock(); defer { lock.unlock() }
        return queryRef
    }

    func setResolveRef(_ ref: DNSServiceRef?) {
        lock.lock(); resolveRef = ref; lock.unlock()
    }

    func setAddressRef(_ ref: DNSServiceRef?) {
        lock.lock(); addressRef = ref; lock.unlock()
    }

    func deallocateResolveRef() {
        lock.lock(); let ref = resolveRef; resolveRef = nil; lock.unlock()
        if let ref { DNSServiceRefDeallocate(ref) }
    }

    func deallocateAll() {
        lock.lock()
        queryRef = nil
        let r = resolveRef; resolveRef = nil
        let a = addressRef; addressRef = nil
        lock.unlock()
        if r == nil && a == nil { return }
        if Thread.isMainThread {
            if let r { DNSServiceRefDeallocate(r) }
            if let a { DNSServiceRefDeallocate(a) }
        } else {
            let rAddr = r.map { Int(bitPattern: $0) }
            let aAddr = a.map { Int(bitPattern: $0) }
            // Retain `self` until both refs are deallocated on `.main` so any
            // already-queued mDNS callback sees a live `DNSRefBox` with `queryRef == nil`.
            DispatchQueue.main.async { [self] in
                _ = self
                if let rAddr, let ptr = DNSServiceRef(bitPattern: rAddr) { DNSServiceRefDeallocate(ptr) }
                if let aAddr, let ptr = DNSServiceRef(bitPattern: aAddr) { DNSServiceRefDeallocate(ptr) }
            }
        }
    }
}

@MainActor
private final class LocalDNSQuery {
    let identity: LocalServiceIdentity
    let interfaceIndex: UInt32
    let timeout: TimeInterval
    let wakeOnResolve: Bool
    private let refs = DNSRefBox()
    var addressStarted = false
    var continuation: CheckedContinuation<ResolvedLocalDevice, Error>?
    var deadline: Task<Void, Never>?
    var record: LocalDiscoveryRecord?
    var port: UInt16 = 0
    var finished = false
    var seenAddresses = 0
    var candidates: [ResolvedLocalDevice] = []

    init(identity: LocalServiceIdentity, interfaceIndex: UInt32, timeout: TimeInterval, wakeOnResolve: Bool) {
        self.identity = identity; self.interfaceIndex = interfaceIndex; self.timeout = timeout
        self.wakeOnResolve = wakeOnResolve
        refs.setQuery(self)
    }

    deinit {
        refs.deallocateAll()
    }

    func start(_ continuation: CheckedContinuation<ResolvedLocalDevice, Error>) {
        guard !finished else { continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        let flags = wakeOnResolve ? DNSServiceFlags(kDNSServiceFlagsWakeOnResolve) : 0
        var resolveRef: DNSServiceRef?
        let error = DNSServiceResolve(&resolveRef, flags, interfaceIndex, identity.name, identity.type, identity.domain,
            { _, _, interface, error, _, hostname, port, length, txt, context in
                guard let context else { return }
                let box = Unmanaged<DNSRefBox>.fromOpaque(context).takeUnretainedValue()
                guard let query = box.takeQuery() else { return }
                MainActor.assumeIsolated {
                    query.resolved(interface: interface, error: error, hostname: hostname, port: port, length: length, txt: txt)
                }
            }, Unmanaged.passUnretained(refs).toOpaque())
        refs.setResolveRef(resolveRef)
        guard error == kDNSServiceErr_NoError, let resolveRef else { finish(.failure(LocalDiscoveryError.unavailable)); return }
        guard DNSServiceSetDispatchQueue(resolveRef, .main) == kDNSServiceErr_NoError else {
            finish(.failure(LocalDiscoveryError.unavailable)); return
        }
        deadline = Task { [weak self, timeout] in
            do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch { return }
            self?.finish(.failure(LocalDiscoveryError.timedOut))
        }
    }

    func resolved(interface: UInt32, error: DNSServiceErrorType, hostname: UnsafePointer<CChar>?,
                  port: UInt16, length: UInt16, txt: UnsafePointer<UInt8>?) {
        guard !finished, !addressStarted else { return }
        guard error == kDNSServiceErr_NoError, let hostname, let txt,
              length > 0, length <= LocalDiscoveryRecord.maximumBytes,
              interfaceIndex == 0 || interface == interfaceIndex else {
            finish(.failure(LocalDiscoveryError.unavailable)); return
        }
        let host = String(cString: hostname)
        guard host.utf8.count <= 253, host.lowercased().hasSuffix(".local."), port != 0 else {
            finish(.failure(LocalDiscoveryError.unsupportedNetwork)); return
        }
        do {
            let record = try LocalDiscoveryRecord(data: Data(bytes: txt, count: Int(length)))
            guard record.compatible else { throw LocalDiscoveryError.unsupportedVersion }
            self.record = record
        } catch { finish(.failure(error)); return }
        self.port = UInt16(bigEndian: port)
        // Release the SRV/TXT query IPC descriptor immediately once resolved.
        refs.deallocateResolveRef()
        addressStarted = true
        // Never use NWConnection to resolve: that would connect before target validation.
        var addressRef: DNSServiceRef?
        let error = DNSServiceGetAddrInfo(&addressRef, 0, interface, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host,
            { _, flags, interface, error, _, address, _, context in
                guard let context else { return }
                let box = Unmanaged<DNSRefBox>.fromOpaque(context).takeUnretainedValue()
                guard let query = box.takeQuery() else { return }
                MainActor.assumeIsolated {
                    query.addressed(flags: flags, interface: interface, error: error, address: address)
                }
            }, Unmanaged.passUnretained(refs).toOpaque())
        refs.setAddressRef(addressRef)
        guard error == kDNSServiceErr_NoError, let addressRef,
              DNSServiceSetDispatchQueue(addressRef, .main) == kDNSServiceErr_NoError else {
            finish(.failure(LocalDiscoveryError.unavailable)); return
        }
    }

    func addressed(flags: DNSServiceFlags, interface: UInt32, error: DNSServiceErrorType, address: UnsafePointer<sockaddr>?) {
        guard !finished else { return }
        if error == kDNSServiceErr_NoSuchRecord { return } // A may arrive after a negative cache entry.
        guard error == kDNSServiceErr_NoError, let address, let record else {
            finish(.failure(LocalDiscoveryError.unavailable)); return
        }
        seenAddresses += 1
        guard seenAddresses <= 8 else { finish(.failure(LocalDiscoveryError.unsupportedNetwork)); return }
        if interfaceIndex == 0 || interface == interfaceIndex,
           address.pointee.sa_family == sa_family_t(AF_INET) {
            let sinAddr = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            if let target = LocalDeviceAddress(ipv4: sinAddr, port: port) {
                candidates.removeAll { $0.address == target && $0.interfaceIndex == interface }
                if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
                    candidates.append(.init(address: target, record: record, interfaceIndex: interface))
                }
            }
        }
        if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 {
            if let candidate = candidates.min(by: { $0.address.displayAddress < $1.address.displayAddress }) {
                finish(.success(candidate))
            }
        }
    }

    func finish(_ result: Result<ResolvedLocalDevice, Error>) {
        guard !finished else { return }
        finished = true
        refs.deallocateAll()
        deadline?.cancel(); deadline = nil
        let completion = continuation; continuation = nil
        completion?.resume(with: result)
    }
}
