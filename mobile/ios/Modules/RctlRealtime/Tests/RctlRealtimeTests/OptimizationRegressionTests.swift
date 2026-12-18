import Darwin
import Foundation
import RctlProtocol
import Testing
@testable import RctlRealtime

@Suite("RctlRealtime optimization and lifecycle regressions")
struct RctlRealtimeOptimizationRegressionTests {
    @Test("ControlBuffer ring deque handles wrap-around, out-of-order deadlines, equal-deadline FIFO, and keyboard cancel")
    func controlBufferRingDequeCorrectness() throws {
        let buffer = RealtimeControlBuffer()
        buffer.reset(open: true)

        // Wrap-around stress across multiple cycles
        for cycle in 0..<5 {
            let base = Double(cycle * 100)
            for i in 0..<300 {
                let ok = buffer.append(.keyTap(page: 7, usage: 4 + (i % 26)), delay: Double(i) * 0.01, keyboard: true, now: base)
                #expect(ok)
            }
            let firstHalf = buffer.takeDue(now: base + 1.495) // 0..149 -> 150 items
            #expect(firstHalf.count == 150)
            for (idx, entry) in firstHalf.enumerated() {
                #expect(entry.message == .keyTap(page: 7, usage: 4 + (idx % 26)))
            }
            let secondHalf = buffer.takeDue(now: base + 5.0)
            #expect(secondHalf.count == 150)
            #expect(buffer.nextDeadline == nil)
        }

        // Out-of-order insertion + equal-deadline FIFO ordering + prepend before head + middle binary search
        #expect(buffer.append(.keyTap(page: 7, usage: 10), delay: 2.0, keyboard: true, now: 100)) // 102.0
        #expect(buffer.append(.keyTap(page: 7, usage: 20), delay: 5.0, keyboard: true, now: 100)) // 105.0
        #expect(buffer.append(.keyTap(page: 7, usage: 1), delay: 0.5, keyboard: true, now: 100))  // 100.5 (prepend!)
        #expect(buffer.append(.keyTap(page: 7, usage: 11), delay: 2.0, keyboard: true, now: 100)) // 102.0 (equal deadline FIFO!)
        #expect(buffer.append(.keyTap(page: 7, usage: 15), delay: 3.0, keyboard: true, now: 100)) // 103.0 (middle!)
        #expect(buffer.append(.touch(phase: 0, finger: 1, x: 0.5, y: 0.5), delay: 1.0, keyboard: false, now: 100)) // 101.0 (touch!)
        #expect(buffer.append(.keyTap(page: 7, usage: 16), delay: 3.0, keyboard: true, now: 100)) // 103.0 (equal deadline FIFO!)

        // Cancel keyboard preserves only the touch at 101.0
        buffer.cancelKeyboard()
        #expect(buffer.nextDeadline == 101.0)
        let remaining = buffer.takeDue(now: 200)
        #expect(remaining.count == 1)
        #expect(remaining[0].message == .touch(phase: 0, finger: 1, x: 0.5, y: 0.5))

        // Verify exact FIFO ordering across all 7 out-of-order inserts without cancel
        let order: [(Int, TimeInterval)] = [(10, 2.0), (20, 5.0), (1, 0.5), (11, 2.0), (15, 3.0), (2, 0.5), (16, 3.0), (5, 1.0), (19, 4.0)]
        for (usage, delay) in order {
            #expect(buffer.append(.keyTap(page: 7, usage: usage), delay: delay, keyboard: true, now: 100))
        }
        let drained = buffer.takeDue(now: 200)
        let usages: [Int] = drained.compactMap {
            if case let .keyTap(_, u) = $0.message { return u }
            return nil
        }
        #expect(usages == [1, 2, 5, 10, 11, 15, 16, 19, 20])
    }

    @Test("ControlBuffer is thread-safe under concurrent producers and consumers")
    func controlBufferConcurrentSafety() async {
        let buffer = RealtimeControlBuffer()
        buffer.reset(open: true)
        await withTaskGroup(of: Void.self) { group in
            for producer in 0..<4 {
                group.addTask {
                    for i in 0..<150 {
                        _ = buffer.append(
                            .touch(phase: 1, finger: producer, x: Double(i) / 150.0, y: 0.5),
                            delay: Double(i % 5) * 0.001,
                            keyboard: producer == 3,
                            now: 10
                        )
                        if i == 75 && producer == 3 {
                            buffer.cancelKeyboard()
                        }
                    }
                }
            }
            group.addTask {
                for _ in 0..<100 {
                    let due = buffer.takeDue(now: 11)
                    for entry in due {
                        _ = buffer.isCurrent(entry)
                    }
                }
            }
        }
        buffer.reset(open: false)
        #expect(buffer.nextDeadline == nil)
    }

    @Test("PressedControlState inline fingers 0...10 and overflow fingers release in ascending order")
    func pressedControlStateOrdering() {
        var state = PressedControlState()
        state.sent(.touch(phase: 0, finger: 10, x: 0.9, y: 0.9))
        state.sent(.touch(phase: 0, finger: 0, x: 0.1, y: 0.1))
        state.sent(.touch(phase: 0, finger: 4, x: 0.4, y: 0.4))
        state.sent(.touch(phase: 1, finger: 4, x: 0.45, y: 0.55))
        state.sent(.touch(phase: 2, finger: 0, x: 0.1, y: 0.1)) // already released
        state.sent(.key(page: 12, usage: 0xea, down: true))    // consumer page (not keyboard)
        state.sent(.key(page: HIDKeyboard.page, usage: 0x04, down: true))

        let kbdOnly = state.releases(keyboardOnly: true)
        #expect(kbdOnly == [.key(page: HIDKeyboard.page, usage: 0x04, down: false)])

        let rest = state.releases()
        #expect(rest == [
            .touch(phase: 2, finger: 4, x: 0.45, y: 0.55),
            .touch(phase: 2, finger: 10, x: 0.9, y: 0.9),
            .key(page: 12, usage: 0xea, down: false),
        ])
        #expect(state.releases().isEmpty)
    }

    @Test("LocalDiscoveryRecord handles >16 TXT entries and detects case-insensitive duplicates")
    func discoveryRecordManyEntries() throws {
        func txt(_ entries: [String]) -> Data {
            Data(entries.flatMap { [UInt8($0.utf8.count)] + $0.utf8 })
        }
        var many = ["TXTVERS=1", "PV=1.6"]
        for i in 0..<24 {
            many.append("k\(i)=v")
        }
        let rec = try LocalDiscoveryRecord(data: txt(many))
        #expect(rec.major == 1 && rec.minor == 6)

        // Duplicate across the 16-entry spill boundary must still be rejected
        many.append("K20=dup")
        #expect(throws: LocalDiscoveryError.malformedRecord) {
            try LocalDiscoveryRecord(data: txt(many))
        }
        // Key without '=' for txtvers must fail
        #expect(throws: LocalDiscoveryError.malformedRecord) {
            try LocalDiscoveryRecord(data: txt(["txtvers", "pv=1.1"]))
        }
    }

    @Test("LocalDeviceAddress fast IPv4 and IPv6 ULA boundaries match strict RFC1918/ULA policy")
    func addressBoundaryParity() throws {
        #expect(try LocalDeviceAddress("10.0.0.0").displayAddress == "10.0.0.0:8080")
        #expect(try LocalDeviceAddress("10.255.255.255:1").displayAddress == "10.255.255.255:1")
        #expect(try LocalDeviceAddress("172.16.0.0:65535").displayAddress == "172.16.0.0:65535")
        #expect(try LocalDeviceAddress("172.31.255.255").displayAddress == "172.31.255.255:8080")
        #expect(try LocalDeviceAddress("192.168.0.0").displayAddress == "192.168.0.0:8080")
        #expect(try LocalDeviceAddress("http://192.168.1.5:8081/").displayAddress == "192.168.1.5:8081")
        #expect(try LocalDeviceAddress("http://[fc00::1]:8080/").displayAddress == "[fc00::1]:8080")
        #expect(try LocalDeviceAddress("[fdff::ffff]").displayAddress == "[fdff::ffff]:8080")

        for rejected in [
            "11.0.0.1", "172.15.255.255", "172.32.0.0", "192.167.1.1", "192.169.1.1",
            "HTTP://192.168.1.5:8081/",
            "[fbff::1]", "[fe00::1]", "[fd01::1]:0", "[fd01::1]:65536", "[fd01::1]:",
            "192.168.1.1:00", "192.168.1.1//", "[fd01::1]/foo",
        ] {
            #expect(throws: LocalConnectionError.invalidAddress, "Should reject \(rejected)") {
                try LocalDeviceAddress(rejected)
            }
        }

        // Direct in_addr initializer
        var priv = in_addr()
        #expect(inet_pton(AF_INET, "192.168.10.20", &priv) == 1)
        let direct = try #require(LocalDeviceAddress(ipv4: priv, port: 8080))
        #expect(direct.displayAddress == "192.168.10.20:8080")
        #expect(LocalDeviceAddress(ipv4: priv, port: 0) == nil)

        var pub = in_addr()
        #expect(inet_pton(AF_INET, "8.8.8.8", &pub) == 1)
        #expect(LocalDeviceAddress(ipv4: pub, port: 8080) == nil)
    }

    @MainActor
    @Test("LocalDeviceBrowser cleans up on deinit without explicit stop")
    func browserDeinitDoesNotLeak() async throws {
        weak var weakBrowser: LocalDeviceBrowser?
        do {
            let browser = LocalDeviceBrowser()
            weakBrowser = browser
            browser.start()
            #expect(browser.state == .searching)
        }
        // Allow queued main tasks to observe weak self == nil and finish
        try await Task.sleep(for: .milliseconds(50))
        #expect(weakBrowser == nil)
    }

    @Test("LocalDiscoveryCatalog expire returns change flag accurately and updates in-place cleanly")
    func catalogExpireReturnValue() throws {
        let idA = try LocalServiceIdentity(name: "alpha-ipad", type: "_rctl._tcp", domain: "local.")
        let idB = try LocalServiceIdentity(name: "beta-ipad", type: "_rctl._tcp", domain: "local.")
        let idC = try LocalServiceIdentity(name: "charlie-ipad", type: "_rctl._tcp", domain: "local.")
        var catalog = LocalDiscoveryCatalog()
        catalog.update([idA: [1], idB: [1]], changed: [idA, idB], now: 0)
        let r1 = catalog.expire(now: 100)
        #expect(!r1)
        #expect(catalog.hasReady(now: 100))

        // Mark idA missing at t=10 while keeping idB present.
        catalog.update([idB: [1]], changed: [], now: 10)
        #expect(catalog.devices.map(\.id) == [idA, idB])
        #expect(catalog.devices[0].isPresent == false)
        #expect(catalog.devices[1].isPresent == true)
        let r2 = catalog.expire(now: 39)
        #expect(!r2)

        // Single update at t=40 simultaneously expires idA, marks idB missing, and inserts idC.
        catalog.update([idC: [2]], changed: [idC], now: 40)
        #expect(catalog.devices.map(\.id) == [idB, idC])
        #expect(catalog.devices[0].isPresent == false)
        #expect(catalog.devices[1].isPresent == true)

        let r3 = catalog.expire(now: 70)
        #expect(r3)
        #expect(catalog.devices.map(\.id) == [idC])
        let r4 = catalog.expire(now: 80)
        #expect(!r4)
    }

    @MainActor
    @Test("LocalDeviceResolver rapid cancel and deinit stress is safe")
    func resolverRapidCancelStress() async throws {
        let id = try LocalServiceIdentity(name: "nonexistent-rctl-test", type: "_rctl._tcp", domain: "local.")
        for _ in 0..<10 {
            let resolver = LocalDeviceResolver()
            let task = Task { @MainActor in
                try await resolver.resolve(id, interfaceIndex: 0, timeout: 0.25)
            }
            await Task.yield()
            resolver.cancelAll()
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("Expected cancellation or discovery error")
            } catch {
                // Expected cancellation/timeout/unavailable
            }
        }
        // Drain main queue to confirm no deferred mDNS callback dereferences freed state.
        await withCheckedContinuation { cont in
            DispatchQueue.main.async { cont.resume() }
        }
    }

    @MainActor
    @Test("RealtimeEventDelivery skips stale revisions without main-thread emission")
    func eventDeliveryStaleShortCircuit() async {
        var received: [RctlRealtimeEvent] = []
        let delivery = RealtimeEventDelivery { received.append($0) }
        let rev1 = delivery.advance()
        let rev2 = delivery.advance()
        delivery.emit(.connection(.signaling), revision: rev1)
        delivery.emit(.connection(.connected), revision: rev2)
        await withCheckedContinuation { cont in
            DispatchQueue.main.async { cont.resume() }
        }
        #expect(received == [.connection(.connected)])
    }
}
