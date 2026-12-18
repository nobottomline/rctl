import CryptoKit
import Foundation
import Testing
@testable import RctlClient

@Suite("RctlClient performance benchmarks", .serialized)
struct RctlClientPerformanceBenchmarksTests {
    private static var isFullBench: Bool {
        ProcessInfo.processInfo.environment["RCTL_BENCH"] == "1"
    }

    @Test("Benchmark client crypto, signing, and admin decoding hot paths")
    func runBenchmarks() throws {
        let samples = Self.isFullBench ? 25 : 3
        let scale = Self.isFullBench ? 1 : 200

        var scalar = Data(repeating: 0, count: 32)
        scalar[31] = 7
        let key = try ControllerSigningKey(softwareRawRepresentation: scalar)
        let client = ControllerAPIClient()
        let nonce = Data(repeating: 0xab, count: 24)
        let sampleDigest = Data(SHA256.hash(data: Data("sample-payload".utf8)))
        let sampleB64 = sampleDigest.base64URLEncodedString
        let sampleSig = try key.signature(for: Data("sample-message".utf8))
        let queryItems = [
            URLQueryItem(name: "limit", value: "200"),
            URLQueryItem(name: "before_id", value: "12345678"),
            URLQueryItem(name: "filter", value: "device/status & audit~2026"),
            URLQueryItem(name: "actor", value: "Owner iPhone 15 Pro"),
        ]
        let postBody = Data(#"{"expected_revision":42,"scopes":["screen.view","device.control","audio.listen","camera"]}"#.utf8)

        var profile = ControllerClientProfile()
        profile.model = "iPhone16,2"
        profile.modelName = "iPhone 15 Pro Max"
        profile.idiom = "phone"
        profile.systemName = "iOS"
        profile.systemVersion = "18.2"
        profile.osBuild = "22C150"
        profile.appVersion = "1.4.0"
        profile.appBuild = "42"
        profile.bundleID = "com.greatlove.rctl"
        profile.deviceName = "Owner Phone"
        profile.locale = "en_US"
        profile.language = "en"
        profile.timezone = "America/Los_Angeles"
        profile.screen = "1290x2796@3x"
        profile.cpuCount = 6
        profile.memoryBytes = 8_589_934_592
        profile.capabilities = [
            "webrtc.screen", "webrtc.camera", "relay.admin", "lan.bonjour",
            "auth.lease_v1", "input.touch", "input.keyboard", "audio.opus",
        ]

        // Build 500-entry audit JSON payload
        var auditRows: [String] = []
        auditRows.reserveCapacity(500)
        for i in 1...500 {
            let detail = #"{\"controller_id\":\"ctl_abc123\",\"device_id\":\"dev_ipad_\#(i % 10)\",\"grants\":\#(i % 5),\"ok\":true,\"nested\":{\"ignored\":1}}"#
            auditRows.append(
                #"{"id":\#(i),"ts":\#(1_700_000_000 + i),"event":"admin_controller_permissions_updated","ip":"192.0.2.\#(i % 250)","session_id":"sess_\#(i)","method":"POST","path":"/api/controller/admin/controllers/ctl_abc123/permissions","detail":"\#(detail)","actor_kind":"controller","actor_id":"ctl_owner","actor_label":"Owner iPhone","actor_ua":"rctl/1.4","actor_hints":"iOS","actor_touch":5}"#
            )
        }
        let auditJSON = Data(("{\"audit\":[" + auditRows.joined(separator: ",") + "]}").utf8)
        struct AuditEnvelopeBench: Decodable {
            let audit: [RelayAdminAuditEntry]
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                audit = c.lenientList(.audit)
            }
            enum CodingKeys: String, CodingKey { case audit }
        }
        let decodedAudit = try JSONDecoder().decode(AuditEnvelopeBench.self, from: auditJSON).audit
        #expect(decodedAudit.count == 500)

        let rfc3339Plain = "2026-12-18T10:30:45Z"
        let rfc3339Frac = "2026-12-18T10:30:45.123456+02:00"
        let contentDisposition = #"attachment; filename*=UTF-8''rctl_0.5.0~beta1%2Brelay_iphoneos-arm64.deb; filename="fallback.deb""#

        var sink: UInt64 = 0

        let r1 = measure(name: "Base64URL encode (32B+72B)", iterations: max(10, 5_000 / scale), samples: samples) {
            let a = sampleDigest.base64URLEncodedString
            let b = sampleSig.base64URLEncodedString
            sink &+= UInt64(a.utf8.count &+ b.utf8.count)
        }
        let r2 = measure(name: "Base64URL decode (43B)", iterations: max(10, 5_000 / scale), samples: samples) {
            let d = Data(base64URLString: sampleB64)!
            sink &+= UInt64(d.count)
        }
        let r3 = measure(name: "canonicalQuery (4 items)", iterations: max(10, 2_000 / scale), samples: samples) {
            let q = try! ControllerAPIClient.canonicalQuery(queryItems)
            sink &+= UInt64(q.utf8.count)
        }
        let r4 = measure(name: "makeSignedRequest (GET+query)", iterations: max(5, 500 / scale), samples: samples) {
            let req = try! client.makeSignedRequest(
                origin: "https://relay.example",
                path: "/api/controller/admin/audit",
                queryItems: queryItems,
                method: "GET",
                token: "cat_example.secret-value",
                body: Data(),
                signingKey: key,
                expectedTokenPrefix: "cat_",
                timestamp: 1_700_000_010,
                nonce: nonce
            )
            sink &+= UInt64(req.value(forHTTPHeaderField: "X-RCTL-Signature")?.utf8.count ?? 0)
        }
        let r5 = measure(name: "makeSignedRequest (POST JSON)", iterations: max(5, 500 / scale), samples: samples) {
            let req = try! client.makeSignedRequest(
                origin: "https://relay.example",
                path: "/api/controller/admin/controllers/ctl_1/permissions",
                method: "POST",
                token: "cat_example.secret-value",
                body: postBody,
                signingKey: key,
                expectedTokenPrefix: "cat_",
                timestamp: 1_700_000_010
            )
            sink &+= UInt64(req.value(forHTTPHeaderField: "X-RCTL-Signature")?.utf8.count ?? 0)
        }
        let r6 = measure(name: "SigningKey.fingerprint", iterations: max(10, 2_000 / scale), samples: samples) {
            sink &+= UInt64(key.publicKeyFingerprint.utf8.count)
        }
        let r7 = measure(name: "ClientProfile.bounded+fp", iterations: max(5, 500 / scale), samples: samples) {
            sink &+= UInt64(profile.fingerprint.utf8.count)
        }
        let r8 = measure(name: "RelayAdminTime.rfc3339 (x2)", iterations: max(10, 1_000 / scale), samples: samples) {
            let d1 = RelayAdminTime.date(rfc3339: rfc3339Plain)!
            let d2 = RelayAdminTime.date(rfc3339: rfc3339Frac)!
            sink &+= UInt64(Int64(d1.timeIntervalSince1970) &+ Int64(d2.timeIntervalSince1970))
        }
        let r9 = measure(name: "AuditEntry.detailFields x500*4", iterations: max(2, 20 / scale), samples: samples) {
            var count = 0
            for entry in decodedAudit {
                count &+= entry.detailFields.count
                count &+= entry.detailFields["controller_id"]?.utf8.count ?? 0
                count &+= entry.detailFields["grants"]?.utf8.count ?? 0
                count &+= entry.detailFields["ok"]?.utf8.count ?? 0
            }
            sink &+= UInt64(count)
        }
        let r10 = measure(name: "AuditEntry.detailFields cold", iterations: max(10, 500 / scale), samples: samples) {
            var e = RelayAdminAuditEntry(id: 1, event: "test")
            e.detail = #"{"controller_id":"ctl_abc123","device_id":"dev_ipad_1","grants":4,"ok":true,"nested":{"ignored":1}}"#
            sink &+= UInt64(e.detailFields.count)
        }
        let r11 = measure(name: "Decode 500 AuditEntries", iterations: max(2, 20 / scale), samples: samples) {
            let list = try! JSONDecoder().decode(AuditEnvelopeBench.self, from: auditJSON).audit
            sink &+= UInt64(list.count)
        }
        let r12 = measure(name: "packageFilename sanitize", iterations: max(10, 2_000 / scale), samples: samples) {
            let name = RelayAdminClient.packageFilename(contentDisposition: contentDisposition)
            sink &+= UInt64(name.utf8.count)
        }

        blackHole(sink)
        #expect(sink > 0)
        #expect(BenchSink.shared.read() != 0)

        if Self.isFullBench {
            print("\n=== RctlClient Benchmarks ===")
            for r in [r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12] {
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
            format: "%-32s  median: %10.1f ns/op   p99: %10.1f ns/op   throughput: %11.0f ops/s",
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
