import Foundation
import Testing
@testable import RctlProtocol

@Suite("RctlProtocol performance benchmarks", .serialized)
struct RctlProtocolPerformanceBenchmarksTests {
    private static var isFullBench: Bool {
        ProcessInfo.processInfo.environment["RCTL_BENCH"] == "1"
    }

    @Test("Benchmark wire protocol hot paths")
    func runBenchmarks() throws {
        let samples = Self.isFullBench ? 25 : 3
        let scale = Self.isFullBench ? 1 : 200

        let touch = ControlMessage.touch(phase: 1, finger: 2, x: 0.4321, y: 0.8765)
        let keyDown = ControlMessage.key(page: 7, usage: 0x04, down: true)
        let keyTap = ControlMessage.keyTap(page: 7, usage: 0x28)
        let touchJSON = try WireJSON.encode(touch)
        let keyJSON = try WireJSON.encode(keyTap)
        let stateJSON = Data(#"{"v":1,"orientation":3}"#.utf8)
        let candidate = SignalingMessage.candidate(
            candidate: "candidate:842163049 1 udp 1677729535 192.168.1.10 54321 typ srflx raddr 10.0.0.2 rport 54321 generation 0",
            mid: "0"
        )
        let candidateJSON = try WireJSON.encode(candidate)
        let capabilitiesJSON = Data("""
        {"product":"rctl","component":"daemon","daemon":{"version":"0.4.0"},"browser":{"version":"0.4.0"},"protocol":{"major":1,"minor":6},"features":["screen.webrtc","camera.live","controller.scoped_sessions","controller.authorization_lease_v1","guest.scoped_sessions_v1","guest.operations_v1","update.transactional","network.local_access_policy"]}
        """.utf8)
        let asciiText = String(repeating: "Hello, World! 1234567890 -_=+[]{}|;:'\",.<>/?`~ \n", count: 5) // 240 chars
        let basicPerms = ["screen.view", "input.touch", "input.keyboard", "input.button.home"]
        let extendedPerms = ["screen.view", "input.touch", "clipboard.read", "files.list"]

        var sink: UInt64 = 0

        let r1 = measure(name: "WireJSON.encode(touch)", iterations: max(10, 5_000 / scale), samples: samples) {
            let data = try! WireJSON.encode(touch)
            sink &+= UInt64(data.count)
        }
        let r2 = measure(name: "WireJSON.encode(key)", iterations: max(10, 5_000 / scale), samples: samples) {
            let d1 = try! WireJSON.encode(keyDown)
            let d2 = try! WireJSON.encode(keyTap)
            sink &+= UInt64(d1.count &+ d2.count)
        }
        let r3 = measure(name: "WireJSON.decode(touch)", iterations: max(10, 5_000 / scale), samples: samples) {
            let msg = try! WireJSON.decode(ControlMessage.self, from: touchJSON)
            if case let .touch(p, f, _, _) = msg { sink &+= UInt64(p &+ f) }
        }
        let r4 = measure(name: "WireJSON.decode(key)", iterations: max(10, 5_000 / scale), samples: samples) {
            let msg = try! WireJSON.decode(ControlMessage.self, from: keyJSON)
            if case let .keyTap(pg, u) = msg { sink &+= UInt64(pg &+ u) }
        }
        let r5 = measure(name: "WireJSON.decode(RemoteState)", iterations: max(10, 5_000 / scale), samples: samples) {
            let msg = try! WireJSON.decode(RemoteStateMessage.self, from: stateJSON)
            sink &+= UInt64(msg.orientation)
        }
        let r6 = measure(name: "WireJSON.encode(candidate)", iterations: max(10, 2_000 / scale), samples: samples) {
            let data = try! WireJSON.encode(candidate)
            sink &+= UInt64(data.count)
        }
        let r7 = measure(name: "WireJSON.decode(candidate)", iterations: max(10, 2_000 / scale), samples: samples) {
            let msg = try! WireJSON.decode(SignalingMessage.self, from: candidateJSON)
            if case let .candidate(c, _) = msg { sink &+= UInt64(c.utf8.count) }
        }
        let r8 = measure(name: "WireJSON.decode(Capabilities)", iterations: max(10, 1_000 / scale), samples: samples) {
            let cap = try! WireJSON.decode(Capabilities.self, from: capabilitiesJSON)
            sink &+= UInt64(cap.features.count)
        }
        let r9 = measure(name: "HIDKeyboard.strokes(240B)", iterations: max(10, 2_000 / scale), samples: samples) {
            let strokes = try! HIDKeyboard.strokes(for: asciiText)
            sink &+= UInt64(strokes.count)
        }
        let r10 = measure(name: "GuestPerm.requiresOperations", iterations: max(10, 20_000 / scale), samples: samples) {
            let a = GuestPermissionCatalog.requiresOperations(basicPerms)
            let b = GuestPermissionCatalog.requiresOperations(extendedPerms)
            sink &+= (a ? 1 : 0) &+ (b ? 2 : 0)
        }

        blackHole(sink)
        #expect(sink > 0)
        #expect(BenchSink.shared.read() != 0)

        if Self.isFullBench {
            print("\n=== RctlProtocol Benchmarks ===")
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
            format: "%-32s  median: %9.1f ns/op   p99: %9.1f ns/op   throughput: %11.0f ops/s",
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
    for _ in 0..<max(2, iterations / 10) { body() }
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
