import CryptoKit
import Foundation
import Testing
@testable import RctlClient

@Suite("RctlClient optimization regressions")
struct RctlClientOptimizationRegressionTests {
    @Test("Base64URL encoder and decoder match Foundation across all lengths and invalid inputs")
    func base64URLParity() {
        for length in 0...150 {
            let bytes = Data((0..<length).map { UInt8(($0 * 73 + 17) & 0xFF) })
            let reference = bytes.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            let actual = bytes.base64URLEncodedString
            #expect(actual == reference, "Encode mismatch at length \(length)")
            #expect(Data(base64URLString: actual) == bytes, "Decode mismatch at length \(length)")
            // Also verify padded standard base64 input parity
            #expect(Data(base64URLString: bytes.base64EncodedString()) == bytes)
        }

        // Reject invalid inputs
        for invalid in [" ", "AA BB", "AA\nBB", "AA\tBB", "A", "AAAAA", "=", "==", "===", "====", "A===", "AAAA=", "AA!B", "éééé"] {
            #expect(Data(base64URLString: invalid) == nil, "Expected nil for \(invalid.debugDescription)")
        }
    }

    @Test("RFC 3339 fast parser matches ISO8601DateFormatter across valid and invalid timestamps")
    func rfc3339Parity() throws {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let validSamples = [
            "1970-01-01T00:00:00Z",
            "2000-02-29T12:34:56Z",
            "2024-02-29T23:59:59Z",
            "2026-12-18T10:30:00Z",
            "2100-01-01T00:00:00Z",
            "2026-06-15T08:15:30+05:30",
            "2026-06-15T08:15:30-08:00",
            "2026-12-18T10:30:45.1Z",
            "2026-12-18T10:30:45.123Z",
            "2026-12-18T10:30:45.123456+02:00",
            "2026-12-18T10:30:45.987654321-04:00",
        ]
        for sample in validSamples {
            let expected = plain.date(from: sample) ?? frac.date(from: sample)
            let actual = RelayAdminTime.date(rfc3339: sample)
            let expDate = try #require(expected, "Reference failed for \(sample)")
            let actDate = try #require(actual, "Fast parser failed for \(sample)")
            #expect(abs(actDate.timeIntervalSince1970 - expDate.timeIntervalSince1970) < 0.001,
                    "Mismatch for \(sample): got \(actDate.timeIntervalSince1970), expected \(expDate.timeIntervalSince1970)")
        }
        // RFC 3339 lowercase t/z matches uppercase T/Z
        #expect(RelayAdminTime.date(rfc3339: "2026-12-18t10:30:00z") == RelayAdminTime.date(rfc3339: "2026-12-18T10:30:00Z"))

        let invalidSamples = [
            "",
            "not-a-date",
            "2025-02-29T00:00:00Z",
            "2026-04-31T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-00-10T00:00:00Z",
            "2026-01-01T24:00:00Z",
            "2026-01-01T00:60:00Z",
            "2026-01-01T00:00:00+25:00",
            "2026-01-01T00:00:00Zextra",
        ]
        for sample in invalidSamples {
            #expect(RelayAdminTime.date(rfc3339: sample) == nil, "Expected nil for invalid date \(sample)")
        }
    }

    @Test("AuditEntry detailFields cache invalidates on mutation, isolates copies, and matches JSONSerialization")
    func auditDetailFieldsCacheAndParity() async throws {
        var entry = RelayAdminAuditEntry(id: 1, event: "test")
        #expect(entry.detailFields.isEmpty)

        entry.detail = #"{"a":"hello","b":42,"c":-7,"d":true,"e":false,"f":null,"g":{"nested":[1,2]},"h":[3,4]}"#
        #expect(entry.detailFields == ["a": "hello", "b": "42", "c": "-7", "d": "true", "e": "false"])

        // Copy isolation: mutating a copy must not affect the original
        var copy = entry
        copy.detail = #"{"a":"changed","count":0}"#
        #expect(entry.detailFields["a"] == "hello")
        #expect(copy.detailFields == ["a": "changed", "count": "0"])

        // Equality ignores whether cache was populated
        var unread = RelayAdminAuditEntry(id: 1, event: "test")
        unread.detail = entry.detail
        #expect(entry == unread)

        // Fallback cases: escapes, unicode, floats, -0, malformed nested JSON
        var fallback = RelayAdminAuditEntry(id: 2, event: "test")
        fallback.detail = #"{"escaped":"line1\nline2\"q\"","uni":"日本語","float":1.5,"negzero":-0}"#
        #expect(fallback.detailFields == ["escaped": "line1\nline2\"q\"", "uni": "日本語", "float": "1.5", "negzero": "0"])

        fallback.detail = #"{"a":"ok","bad":{invalid}}"#
        #expect(fallback.detailFields.isEmpty)

        fallback.detail = nil
        #expect(fallback.detailFields.isEmpty)

        // Concurrent reads on the same decoded entry must be TSan-clean
        let json = Data(#"{"id":9,"event":"test","detail":"{\"controller_id\":\"ctl_1\",\"grants\":3,\"ok\":true}"}"#.utf8)
        let decoded = try JSONDecoder().decode(RelayAdminAuditEntry.self, from: json)
        await withTaskGroup(of: String?.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    var last: String?
                    for _ in 0..<200 {
                        last = decoded.detailFields["controller_id"]
                    }
                    return last
                }
            }
            for await value in group {
                #expect(value == "ctl_1")
            }
        }
    }

    @Test("ControllerClientProfile.bounded handles non-ASCII and control characters safely")
    func clientProfileNonASCII() {
        var profile = ControllerClientProfile()
        profile.deviceName = "Owner\u{0007}Phone\tName"
        profile.capabilities = ["ünicode", "日本語", "  Ü  ", "Valid_Cap:1.0-a", "1bad!char", ""]
        let bounded = profile.bounded()
        #expect(bounded.deviceName == "Owner Phone Name")
        #expect(bounded.capabilities == ["valid_cap:1.0-a"])
    }

    @Test("ControllerAPIClient signed requests verify under concurrent load")
    func concurrentRequestSigning() async throws {
        var scalar = Data(repeating: 0, count: 32)
        scalar[31] = 11
        let key = try ControllerSigningKey(softwareRawRepresentation: scalar)
        let client = ControllerAPIClient()
        let publicKey = try P256.Signing.PublicKey(x963Representation: key.publicKeySPKIDER.suffix(65))

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                group.addTask {
                    for j in 0..<25 {
                        let body = j.isMultiple(of: 2) ? Data() : Data(#"{"i":\#(i),"j":\#(j)}"#.utf8)
                        let method = j.isMultiple(of: 2) ? "get" : "POST"
                        let req = try client.makeSignedRequest(
                            origin: "https://relay.example",
                            path: "/api/controller/devices",
                            queryItems: [URLQueryItem(name: "q", value: "a b/\(i)~\(j)")],
                            method: method,
                            token: "cat_example.secret-value",
                            body: body,
                            signingKey: key,
                            expectedTokenPrefix: "cat_",
                            timestamp: 1_700_000_000 + Int64(j)
                        )
                        let sigB64 = try #require(req.value(forHTTPHeaderField: "X-RCTL-Signature"))
                        let sigDER = try #require(Data(base64URLString: sigB64))
                        let nonce = try #require(req.value(forHTTPHeaderField: "X-RCTL-Nonce"))
                        let ts = try #require(req.value(forHTTPHeaderField: "X-RCTL-Timestamp"))
                        let reqURL = try #require(req.url)
                        let query = try #require(URLComponents(url: reqURL, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
                        let expectedMsg = [
                            "rctl-request-v1", "cat_example", ts, nonce,
                            method.uppercased(), "/api/controller/devices", query,
                            Data(SHA256.hash(data: body)).base64URLEncodedString,
                        ].joined(separator: "\n")
                        let parsedSig = try P256.Signing.ECDSASignature(derRepresentation: sigDER)
                        #expect(publicKey.isValidSignature(parsedSig, for: SHA256.hash(data: Data(expectedMsg.utf8))))
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test("AuditEntry detailFields matches JSONSerialization on duplicate keys and overflowing nested numbers")
    func auditDetailFieldsDuplicateAndOverflowParity() {
        func referenceDetailFields(_ raw: String) -> [String: String] {
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [:] }
            var out: [String: String] = [:]
            for (key, value) in object {
                if let text = value as? String {
                    out[key] = text
                } else if let number = value as? NSNumber {
                    if CFGetTypeID(number) == CFBooleanGetTypeID() {
                        out[key] = number.boolValue ? "true" : "false"
                    } else {
                        out[key] = number.stringValue
                    }
                }
            }
            return out
        }

        let cases = [
            // Overflowing nested numbers rejected by JSONSerialization
            #"{"k":"ok","nested":{"huge":1e999999}}"#,
            #"{"k":"ok","nested":[1e309]}"#,
            #"{"k":"ok","nested":{"big":123456789012345678901234567890}}"#,
            // Duplicate top-level keys across every value/dropped combination
            #"{"k":"first","k":"second"}"#,
            #"{"k":"first","k":null}"#,
            #"{"k":"first","k":{}}"#,
            #"{"k":"first","k":[]}"#,
            #"{"k":null,"k":"second"}"#,
            #"{"k":{},"k":"second"}"#,
            #"{"k":[],"k":"second"}"#,
            #"{"k":null,"k":null}"#,
            #"{"k":1,"k":true}"#,
            #"{"a":"ok","k":null,"k":"late","b":2}"#,
        ]
        for raw in cases {
            var entry = RelayAdminAuditEntry(id: 1, event: "test")
            entry.detail = raw
            #expect(entry.detailFields == referenceDetailFields(raw), "Mismatch for detail: \(raw)")
        }
        // Explicitly verify overflowing nested exponents reject cleanly.
        var overflow = RelayAdminAuditEntry(id: 2, event: "test")
        overflow.detail = #"{"k":"ok","nested":{"huge":1e999999}}"#
        #expect(overflow.detailFields.isEmpty)
    }

    @Test("BoundedControllerRequest concurrent start and cancel never touches suspended timer")
    func boundedRequestConcurrentCancelSafety() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SilentCancelURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let url = URL(string: "https://relay.example/silent")!
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<24 {
                group.addTask {
                    let operation = BoundedControllerRequest(
                        session: session,
                        request: URLRequest(url: url),
                        limit: 1024,
                        deadline: 10
                    )
                    let cancelTask = Task.detached {
                        operation.cancel()
                    }
                    do {
                        _ = try await withCheckedThrowingContinuation { operation.start($0) }
                        Issue.record("Expected cancellation error for silent stub")
                    } catch {
                        // Expected cancellation or timeout error
                    }
                    _ = await cancelTask.value
                }
            }
        }
    }

    @Test("Package filename sanitization handles percent-encoding and case-insensitive extensions")
    func packageFilenameEdgeCases() {
        #expect(RelayAdminClient.packageFilename(contentDisposition: #"attachment; FILENAME="RCTL_1.0.DEB""#) == "RCTL_1.0.DEB")
        #expect(RelayAdminClient.packageFilename(contentDisposition: #"attachment; filename*=UTF-8''bad%ZZ.deb; filename="ok.deb""#) == "ok.deb")
        #expect(RelayAdminClient.packageFilename(contentDisposition: #"attachment; filename*=UTF-8''bad%FF.deb; filename="ok.deb""#) == "ok.deb")
        #expect(RelayAdminClient.packageFilename(contentDisposition: #"attachment; filename="dir/pkg.deb/""#) == "pkg.deb")
    }
}

private final class SilentCancelURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
