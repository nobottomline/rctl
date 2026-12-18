import CoreGraphics
import Foundation
import RctlProtocol
import Testing
@testable import RctlRealtime

@Suite("RctlRealtime performance benchmarks", .serialized)
struct RctlRealtimePerformanceBenchmarksTests {
    private static var isFullBench: Bool {
        ProcessInfo.processInfo.environment["RCTL_BENCH"] == "1"
    }

    @Test("Benchmark realtime control buffer, discovery, address, and geometry hot paths")
    func runBenchmarks() throws {
        let samples = Self.isFullBench ? 25 : 3
        let scale = Self.isFullBench ? 1 : 200

        // 512 scheduled keyboard events (256 chars * 2 events spaced 20ms apart)
        var keyboardBatch: [ScheduledControlMessage] = []
        keyboardBatch.reserveCapacity(512)
        for i in 0..<512 {
            let msg: ControlMessage = (i % 2 == 0)
                ? .key(page: 7, usage: 0xe1, down: true)
                : .keyTap(page: 7, usage: 4 + (i % 26))
            keyboardBatch.append(ScheduledControlMessage(msg, after: Double(i) * 0.02))
        }

        // Typical + max-size Bonjour TXT records
        let typicalTXT = Data(["txtvers=1", "pv=1.6"].flatMap { [UInt8($0.utf8.count)] + $0.utf8 })
        let fullTXT = Data(["txtvers=1", "pv=1.6", "model=iPad13,1", "x=" + String(repeating: "a", count: 200)]
            .flatMap { [UInt8($0.utf8.count)] + $0.utf8 })

        // 64-device discovery catalog
        let ids: [LocalServiceIdentity] = try (0..<64).map {
            try LocalServiceIdentity(name: "iPad-\($0)", type: "_rctl._tcp", domain: "local.")
        }
        let sources = Dictionary(uniqueKeysWithValues: ids.map { ($0, [UInt32(1), UInt32(2)]) })
        var catalog = LocalDiscoveryCatalog()
        catalog.update(sources, changed: Set(ids), now: 100)

        let geom0 = RctlRemoteVideoGeometry(sourceSize: CGSize(width: 1668, height: 2224), rotation: 0, viewportSize: CGSize(width: 393, height: 852))
        let geom90 = RctlRemoteVideoGeometry(sourceSize: CGSize(width: 1668, height: 2224), rotation: 90, viewportSize: CGSize(width: 852, height: 393))
        let geom270 = RctlRemoteVideoGeometry(sourceSize: CGSize(width: 1668, height: 2224), rotation: 270, viewportSize: CGSize(width: 852, height: 393))

        var sink: UInt64 = 0

        let r1 = measure(name: "ControlBuffer touch x256", iterations: max(2, 200 / scale), samples: samples) {
            let buf = RealtimeControlBuffer()
            buf.reset(open: true)
            for i in 0..<256 {
                let x = Double(i) / 256.0
                _ = buf.append(.touch(phase: 1, finger: 0, x: x, y: 0.5), delay: 0, keyboard: false, now: 10)
            }
            let due = buf.takeDue(now: 10)
            sink &+= UInt64(due.count)
        }

        let r2 = measure(name: "ControlBuffer kbd 512 batch+drain", iterations: max(2, 50 / scale), samples: samples) {
            let buf = RealtimeControlBuffer()
            buf.reset(open: true)
            _ = buf.append(keyboardBatch, keyboard: true, now: 100)
            var drained = 0
            for tick in 0..<512 {
                let due = buf.takeDue(now: 100 + Double(tick) * 0.02)
                drained &+= due.count
            }
            sink &+= UInt64(drained)
        }

        let r3 = measure(name: "ControlBuffer interleaved x256", iterations: max(2, 50 / scale), samples: samples) {
            let buf = RealtimeControlBuffer()
            buf.reset(open: true)
            _ = buf.append(keyboardBatch, keyboard: true, now: 100)
            // Interleave 256 immediate touches (deadline=100) ahead of future keyboard events
            for i in 0..<256 {
                _ = buf.append(.touch(phase: 1, finger: 0, x: Double(i) / 256.0, y: 0.5), delay: 0, keyboard: false, now: 100 + Double(i) * 0.01)
                let due = buf.takeDue(now: 100 + Double(i) * 0.01)
                sink &+= UInt64(due.count)
            }
        }

        let r4 = measure(name: "PressedControlState 256 moves", iterations: max(5, 2_000 / scale), samples: samples) {
            var state = PressedControlState()
            state.sent(.touch(phase: 0, finger: 0, x: 0.1, y: 0.2))
            state.sent(.touch(phase: 0, finger: 1, x: 0.8, y: 0.9))
            for i in 0..<256 {
                state.sent(.touch(phase: 1, finger: i & 1, x: Double(i) / 256.0, y: 0.5))
            }
            let releases = state.releases()
            sink &+= UInt64(releases.count)
        }

        let r5 = measure(name: "LocalDiscoveryRecord (typical)", iterations: max(10, 5_000 / scale), samples: samples) {
            let rec = try! LocalDiscoveryRecord(data: typicalTXT)
            sink &+= UInt64(rec.major &+ rec.minor)
        }

        let r6 = measure(name: "LocalDiscoveryRecord (full)", iterations: max(10, 2_000 / scale), samples: samples) {
            let rec = try! LocalDiscoveryRecord(data: fullTXT)
            sink &+= UInt64(rec.major &+ rec.minor)
        }

        let r7 = measure(name: "LocalDeviceAddress (IPv4)", iterations: max(10, 2_000 / scale), samples: samples) {
            let a = try! LocalDeviceAddress("192.168.1.42:8080")
            let b = try! LocalDeviceAddress("http://10.0.0.4:9000/")
            sink &+= UInt64(a.port &+ b.port)
        }

        let r8 = measure(name: "LocalDeviceAddress (IPv6 ULA)", iterations: max(10, 2_000 / scale), samples: samples) {
            let a = try! LocalDeviceAddress("[FD01:0:0::5]:8081")
            sink &+= UInt64(a.port)
        }

        let r9 = measure(name: "DiscoveryCatalog 64-dev tick", iterations: max(5, 500 / scale), samples: samples) {
            var c = catalog
            c.expire(now: 110)
            let devs = c.devices
            let rdy = c.ready(now: 110)
            sink &+= UInt64(devs.count &+ rdy.count)
        }

        let r10 = measure(name: "VideoGeometry touch map (x3)", iterations: max(10, 20_000 / scale), samples: samples) {
            let p1 = geom0.normalizedRemotePoint(for: CGPoint(x: 200, y: 400), clamped: true)!
            let p2 = geom90.normalizedRemotePoint(for: CGPoint(x: 400, y: 200), clamped: true)!
            let p3 = geom270.normalizedRemotePoint(for: CGPoint(x: 400, y: 200), clamped: false)!
            sink &+= UInt64((p1.x + p2.y + p3.x) * 1000)
        }

        blackHole(sink)
        #expect(sink > 0)
        #expect(BenchSink.shared.read() != 0)

        if Self.isFullBench {
            print("\n=== RctlRealtime Benchmarks ===")
            for r in [r1, r2, r3, r4, r5, r6, r7, r8, r9, r10] {
                print(r.formatted)
            }
        }
    }
}

private struct BenchResult {
    let name: String
    let medianNs: Double
    let p99Ns: Double
    let opsPerSec: Double

    var formatted: String {
        String(
            format: "%-34s  median: %10.1f ns/op   p99: %10.1f ns/op   throughput: %11.0f ops/s",
            (name as NSString).utf8String!,
            medianNs,
            p99Ns,
            opsPerSec
        )
    }
}

private final class BenchSink: @unchecked Sendable {
    static let shared = BenchSink()
    private let lock = NSLock()
    private var state: UInt64 = 0x9E37_79B9_7F4A_7C15

    @inline(never)
    func mix(_ value: UInt64) {
        lock.lock()
        state = (state ^ value) &* 0x517C_C1B7_2722_0A95
        lock.unlock()
    }

    @inline(never)
    func read() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return state
    }
}

@inline(never)
private func blackHole<T>(_ value: T) {
    withUnsafeBytes(of: value) { bytes in
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        BenchSink.shared.mix(hash)
    }
}

@inline(never)
private func measure(name: String, iterations: Int, samples: Int, body: () -> Void) -> BenchResult {
    for _ in 0..<max(1, iterations / 10) { body() }
    var nsPerOp: [Double] = []
    nsPerOp.reserveCapacity(samples)
    let clock = ContinuousClock()
    for _ in 0..<samples {
        let elapsed = clock.measure {
            for _ in 0..<iterations {
                body()
            }
        }
        let comps = elapsed.components
        let totalNs = Double(comps.seconds) * 1e9 + Double(comps.attoseconds) * 1e-9
        nsPerOp.append(totalNs / Double(iterations))
        blackHole(totalNs)
    }
    nsPerOp.sort()
    let median = nsPerOp[nsPerOp.count / 2]
    let p99 = nsPerOp[min(nsPerOp.count - 1, Int(Double(nsPerOp.count) * 0.99))]
    return BenchResult(name: name, medianNs: median, p99Ns: p99, opsPerSec: median > 0 ? 1e9 / median : 0)
}
