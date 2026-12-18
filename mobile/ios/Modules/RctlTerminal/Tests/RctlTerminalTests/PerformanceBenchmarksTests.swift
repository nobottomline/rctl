import Foundation
import XCTest
@testable import RctlTerminal

@MainActor
final class TerminalPerformanceBenchmarksTests: XCTestCase {
    private static var isFullBench: Bool {
        ProcessInfo.processInfo.environment["RCTL_BENCH"] == "1"
    }

    private struct BenchResult {
        let name: String
        let medianUs: Double
        let p99Us: Double
        let extra: String

        var formatted: String {
            String(format: "%-38s  median: %9.1f us   p99: %9.1f us%@", (name as NSString).utf8String!, medianUs, p99Us, extra)
        }
    }

    private static var sinkAccumulator: UInt64 = 0

    @inline(never)
    private static func consume(_ value: UInt64) {
        sinkAccumulator &+= value
    }

    private func measureBench(
        _ name: String,
        warmup: Int = 2,
        trials: Int,
        extra: (Double) -> String = { _ in "" },
        body: () -> UInt64
    ) -> BenchResult {
        for _ in 0..<warmup { Self.consume(body()) }
        var samples: [Double] = []
        samples.reserveCapacity(trials)
        let clock = ContinuousClock()
        for _ in 0..<trials {
            var acc: UInt64 = 0
            let elapsed = clock.measure { acc = body() }
            Self.consume(acc)
            let c = elapsed.components
            let us = Double(c.seconds) * 1e6 + Double(c.attoseconds) * 1e-12
            samples.append(us)
        }
        samples.sort()
        let median = samples[samples.count / 2]
        let p99 = samples[min(samples.count - 1, Int(Double(samples.count) * 0.99))]
        return BenchResult(name: name, medianUs: median, p99Us: p99, extra: extra(median))
    }

    private static func makeCatBurst(targetBytes: Int) -> Data {
        // Mix plain ASCII lines with realistic ANSI SGR colored output (like `ls -la --color` / logs)
        let lines = [
            "\u{1b}[32mdrwxr-xr-x\u{1b}[0m  12 mobile staff    384 Dec 18 22:40 \u{1b}[1;34mDocuments\u{1b}[0m\r\n",
            "-rw-r--r--   1 mobile staff  14288 Dec 18 22:39 \u{1b}[36mRemoteSessionViewController.swift\u{1b}[0m\r\n",
            "\u{1b}[33mWARN\u{1b}[0m  [22:40:12.041] decoder queue depth=2 bitrate=4820kbps rtt=18.2ms\r\n",
            "0x00001040: 48 65 6c 6c 6f 20 57 6f 72 6c 64 21 20 54 65 73  |Hello World! Tes|\r\n",
            "\u{1b}[31mERROR\u{1b}[0m [22:40:12.099] \u{1b}[1mconnection reset by peer\u{1b}[0m (retrying in 250ms)\r\n",
        ]
        var data = Data()
        data.reserveCapacity(targetBytes + 256)
        var i = 0
        while data.count < targetBytes {
            data.append(contentsOf: lines[i % lines.count].utf8)
            i += 1
        }
        return data
    }

    func testTerminalEngineAndSocketBenchmarks() throws {
        let trials = Self.isFullBench ? 15 : 3
        let burstBytes = Self.isFullBench ? 1_048_576 : 65_536
        let burst = Self.makeCatBurst(targetBytes: burstBytes)

        var chunks4K: [Data] = []
        var offset = 0
        while offset < burst.count {
            let end = min(offset + 4_096, burst.count)
            chunks4K.append(burst.subdata(in: offset..<end))
            offset = end
        }

        let rFeedOnly = measureBench(
            "TerminalEngine feed (cat burst)",
            trials: trials,
            extra: { us in
                let mibs = (Double(burst.count) / (1024 * 1024)) / (us / 1e6)
                return String(format: "   [%.1f MiB/s]", mibs)
            }
        ) {
            let engine = try! TerminalEngine(size: TerminalGridSize(columns: 80, rows: 24))
            var acc: UInt64 = 0
            for chunk in chunks4K {
                acc &+= UInt64(engine.feed(chunk).count)
            }
            if let frame = engine.frame() { acc &+= UInt64(frame.rows.count) }
            return acc
        }

        // Simulate 60 Hz displayLink pulling 16 KiB per frame during `cat`
        let rFeedAndFrame = measureBench(
            "TerminalEngine feed+frame (16KiB/f)",
            trials: trials,
            extra: { us in
                let mibs = (Double(burst.count) / (1024 * 1024)) / (us / 1e6)
                let frames = max(1, burst.count / 16_384)
                return String(format: "   [%.1f MiB/s, %.1f us/frame]", mibs, us / Double(frames))
            }
        ) {
            let engine = try! TerminalEngine(size: TerminalGridSize(columns: 80, rows: 24))
            var acc: UInt64 = 0
            var fedSinceFrame = 0
            for chunk in chunks4K {
                _ = engine.feed(chunk)
                fedSinceFrame += chunk.count
                if fedSinceFrame >= 16_384 {
                    if let frame = engine.frame() {
                        for (_, row) in frame.rows {
                            acc &+= UInt64(row.runs.count)
                        }
                    }
                    fedSinceFrame = 0
                }
            }
            if let frame = engine.frame() { acc &+= UInt64(frame.rows.count) }
            return acc
        }

        // Full 80x24 screen read (every cell populated with colored text)
        let fullEngine = try TerminalEngine(size: TerminalGridSize(columns: 80, rows: 24))
        fullEngine.feed(chunks4K[0])
        fullEngine.feed(chunks4K[1 % chunks4K.count])
        _ = fullEngine.frame()

        let fullIters = Self.isFullBench ? 200 : 10
        let rFullFrame = measureBench(
            "TerminalEngine full 80x24 frame()",
            trials: trials,
            extra: { us in String(format: "   [%.1f us/frame]", us / Double(fullIters)) }
        ) {
            var acc: UInt64 = 0
            for i in 0..<fullIters {
                // Force full screen redraw by toggling alternate screen or scrolling 1 row
                fullEngine.feed("\u{1b}[24;1Hline \(i) \u{1b}[32mok\u{1b}[0m \u{1b}[36mstatus=ready\u{1b}[0m\r\n")
                if let frame = fullEngine.frame() {
                    acc &+= UInt64(frame.rows.count)
                    for (_, row) in frame.rows {
                        acc &+= UInt64(row.runs.count)
                    }
                }
            }
            return acc
        }

        // Single dirty row update (e.g. typing or progress spinner)
        let dirtyIters = Self.isFullBench ? 500 : 20
        let rDirtyRow = measureBench(
            "TerminalEngine 1-row dirty frame()",
            trials: trials,
            extra: { us in String(format: "   [%.1f us/frame]", us / Double(dirtyIters)) }
        ) {
            var acc: UInt64 = 0
            for i in 0..<dirtyIters {
                fullEngine.feed("\u{1b}[12;1H\u{1b}[2KProgress: [##########] \(i)% \u{1b}[33mworking...\u{1b}[0m")
                if let frame = fullEngine.frame() {
                    acc &+= UInt64(frame.rows.count)
                    for (_, row) in frame.rows {
                        acc &+= UInt64(row.runs.count)
                    }
                }
            }
            return acc
        }

        // TerminalSocket inbound queue burst (exercises O(N^2) vs O(1) drainInbound)
        let packetCount = Self.isFullBench ? 512 : 64
        let socketChunk = Data(repeating: 0x41, count: 1_024)
        let request = URLRequest(url: URL(string: "ws://192.0.2.10:8080/ws/term?cols=80&rows=24")!)
        let rSocket = measureBench(
            "TerminalSocket inbound burst+drain",
            trials: trials,
            extra: { us in
                let totalBytes = packetCount * socketChunk.count
                let mibs = (Double(totalBytes) / (1024 * 1024)) / (us / 1e6)
                return String(format: "   [%.1f MiB/s, %d chunks]", mibs, packetCount)
            }
        ) {
            var transport: BenchTransport?
            var limits = TerminalSocket.Limits()
            limits.inboundBytes = packetCount * socketChunk.count + 4096
            let socket = TerminalSocket(limits: limits) { _, _ in
                let t = BenchTransport()
                transport = t
                return t
            }
            socket.connect(request, size: TerminalGridSize(columns: 80, rows: 24))
            transport?.emit(.opened)
            for _ in 0..<packetCount {
                transport?.deliver(socketChunk)
            }
            var acc: UInt64 = 0
            while socket.inboundBytes > 0 {
                let drained = socket.drainInbound(maxBytes: 4_096)
                for d in drained { acc &+= UInt64(d.count) }
            }
            socket.close()
            return acc
        }

        XCTAssertGreaterThan(Self.sinkAccumulator, 0)

        if Self.isFullBench {
            print("\n=== RctlTerminal Benchmarks ===")
            for r in [rFeedOnly, rFeedAndFrame, rFullFrame, rDirtyRow, rSocket] {
                print(r.formatted)
            }
        }
    }
}

@MainActor
private final class BenchTransport: TerminalTransport {
    private var events: (@MainActor (TerminalTransportEvent) -> Void)?
    private var receiveCompletion: (@MainActor (Data?) -> Void)?

    func start(_ events: @escaping @MainActor (TerminalTransportEvent) -> Void) {
        self.events = events
    }

    func send(_ data: Data, completion: @escaping @MainActor (Bool) -> Void) {
        completion(true)
    }

    func receive(_ completion: @escaping @MainActor (Data?) -> Void) {
        receiveCompletion = completion
    }

    func cancel() {
        receiveCompletion = nil
    }

    func emit(_ event: TerminalTransportEvent) {
        events?(event)
    }

    func deliver(_ data: Data) {
        let cb = receiveCompletion
        receiveCompletion = nil
        cb?(data)
    }
}
