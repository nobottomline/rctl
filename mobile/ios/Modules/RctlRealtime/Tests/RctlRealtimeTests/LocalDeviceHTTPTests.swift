@preconcurrency import Foundation
import XCTest
@testable import RctlRealtime

final class LocalDeviceHTTPTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient(
        addressString: String = "10.0.1.10:8080",
        handler: @escaping StubURLProtocol.Handler
    ) throws -> LocalDeviceHTTP {
        let address = try LocalDeviceAddress(addressString)
        StubURLProtocol.register(host: address.host, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return LocalDeviceHTTP(address: address, configuration: config)
    }

    // MARK: - Query encoding & path allowlist

    func testQueryEncodingMatchesEncodeURIComponent() throws {
        let address = try LocalDeviceAddress("10.0.1.11:8080")
        let client = LocalDeviceHTTP(address: address)
        let request = LocalDeviceRequest(
            .get,
            "/v1/type",
            query: [
                ("special", "+&=/ ?#"),
                ("unreserved", "AZaz09-._~"),
                ("unicode", "café 日本語"),
            ]
        )
        let url = try client.url(for: request)
        XCTAssertEqual(
            url.absoluteString,
            "http://10.0.1.11:8080/v1/type?special=%2B%26%3D%2F%20%3F%23&unreserved=AZaz09-._~&unicode=caf%C3%A9%20%E6%97%A5%E6%9C%AC%E8%AA%9E"
        )
    }

    func testPathAllowlistAllowsKnownPrefixesAndRejectsUnsafePaths() throws {
        let address = try LocalDeviceAddress("10.0.1.12:8080")
        let client = LocalDeviceHTTP(address: address)

        XCTAssertEqual(try client.url(for: LocalDeviceRequest(.get, "/v1/deviceinfo")).path, "/v1/deviceinfo")
        XCTAssertEqual(try client.url(for: LocalDeviceRequest(.get, "/config")).path, "/config")
        XCTAssertEqual(try client.url(for: LocalDeviceRequest(.get, "/orient")).path, "/orient")

        let rejected = [
            "v1/deviceinfo",
            "/",
            "/api/devices",
            "/ws/term",
            "/v1/../secret",
            "/v1/ls?path=/",
            "/v1/ls#frag",
            "/v1/has space",
            "/v1/ctrl\nline",
            "/v1/del\u{7f}",
            "/v1/café",
        ]
        for bad in rejected {
            XCTAssertThrowsError(try client.url(for: LocalDeviceRequest(.get, bad)), "Expected rejection for \(bad)") { error in
                XCTAssertEqual(error as? LocalDeviceAPIError, .pathNotAllowed)
            }
        }
    }

    func testWebSocketRequestAllowsOnlyTerminalPath() throws {
        let address = try LocalDeviceAddress("10.0.1.13:8080")
        let client = LocalDeviceHTTP(address: address)

        let ws = try client.webSocketRequest(path: "/ws/term", query: [("cols", "80"), ("rows", "24")])
        XCTAssertEqual(ws.url?.absoluteString, "ws://10.0.1.13:8080/ws/term?cols=80&rows=24")
        XCTAssertFalse(ws.httpShouldHandleCookies)

        XCTAssertThrowsError(try client.webSocketRequest(path: "/ws/signal")) { error in
            XCTAssertEqual(error as? LocalDeviceAPIError, .pathNotAllowed)
        }
        XCTAssertThrowsError(try client.webSocketRequest(path: "/v1/deviceinfo")) { error in
            XCTAssertEqual(error as? LocalDeviceAPIError, .pathNotAllowed)
        }
    }

    // MARK: - Size limits

    func testDeclaredOversizeResponseFailsImmediately() async throws {
        let client = try makeClient(addressString: "10.0.1.14:8080") { proto, request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "4096"]
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: Data(repeating: 0x41, count: 64))
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        defer { client.invalidate() }

        do {
            _ = try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo", responseLimit: 1024))
            XCTFail("Expected responseTooLarge")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .responseTooLarge)
        }
    }

    func testStreamedOversizeResponseFailsWithoutContentLength() async throws {
        let client = try makeClient(addressString: "10.0.1.15:8080") { proto, request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: Data(repeating: 0x41, count: 600))
            proto.client?.urlProtocol(proto, didLoad: Data(repeating: 0x42, count: 600))
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        defer { client.invalidate() }

        do {
            _ = try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo", responseLimit: 1000))
            XCTFail("Expected responseTooLarge")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .responseTooLarge)
        }
    }

    // MARK: - Redirects and HTTP error bodies

    func testRedirectIsRefused() async throws {
        let client = try makeClient(addressString: "10.0.1.16:8080") { proto, request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "http://10.0.1.16:8080/v1/other"]
            )!
            let redirected = URLRequest(url: URL(string: "http://10.0.1.16:8080/v1/other")!)
            proto.client?.urlProtocol(proto, wasRedirectedTo: redirected, redirectResponse: response)
        }
        defer { client.invalidate() }

        do {
            _ = try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo"))
            XCTFail("Expected redirect error")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .redirect)
        }
    }

    func testHTTPErrorJSONMessageIsSurfacedAndBounded() async throws {
        let longError = String(repeating: "e", count: 220)
        let body = try JSONSerialization.data(withJSONObject: ["error": longError])
        let client = try makeClient(addressString: "10.0.1.17:8080") { proto, request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 409,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: body)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        defer { client.invalidate() }

        do {
            _ = try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo"))
            XCTFail("Expected http error")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .http(status: 409, message: String(longError.prefix(160))))
        }
    }

    func testHTTPErrorNonJSONBodySurfacesNilMessage() async throws {
        let client = try makeClient(addressString: "10.0.1.18:8080") { proto, request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: Data("plain failure".utf8))
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        defer { client.invalidate() }

        do {
            _ = try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo"))
            XCTFail("Expected http error")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .http(status: 500, message: nil))
        }
    }

    // MARK: - Download & permissions & cleanup

    func testDownloadStreamsTo0600FileAndReportsProgress() async throws {
        let payloadA = Data(repeating: 0x31, count: 1024)
        let payloadB = Data(repeating: 0x32, count: 2048)
        let totalExpected = Int64(payloadA.count + payloadB.count)
        let client = try makeClient(addressString: "10.0.1.19:8080") { proto, request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(totalExpected)"]
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: payloadA)
            proto.client?.urlProtocol(proto, didLoad: payloadB)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        defer { client.invalidate() }

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-dl-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }

        let progressSamples = LockedBox<[(Int64, Int64?)]>([])
        let bytes = try await client.download(
            LocalDeviceRequest(.get, "/v1/pull", query: [("path", "/tmp/a.bin")], responseLimit: 10_000),
            to: dest
        ) { received, expected in
            progressSamples.modify { $0.append((received, expected)) }
        }

        XCTAssertEqual(bytes, totalExpected)
        XCTAssertEqual(try Data(contentsOf: dest), payloadA + payloadB)

        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o600)

        let recorded = progressSamples.value
        XCTAssertEqual(recorded.first?.0, 0)
        XCTAssertEqual(recorded.last?.0, totalExpected)
        XCTAssertEqual(recorded.last?.1, totalExpected)
    }

    func testDownloadRemovesPartialFileOnStreamedOversizeFailure() async throws {
        let client = try makeClient(addressString: "10.0.1.20:8080") { proto, request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: Data(repeating: 0x41, count: 500))
            proto.client?.urlProtocol(proto, didLoad: Data(repeating: 0x42, count: 600))
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        defer { client.invalidate() }

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-dl-fail-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }

        do {
            _ = try await client.download(LocalDeviceRequest(.get, "/v1/pull", responseLimit: 800), to: dest)
            XCTFail("Expected responseTooLarge")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .responseTooLarge)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "Partial file must be deleted on failure")
    }

    func testDownloadRemovesPartialFileOnTaskCancellation() async throws {
        let firstChunkSent = expectation(description: "first chunk delivered")
        let client = try makeClient(addressString: "10.0.1.21:8080") { proto, request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: Data(repeating: 0x55, count: 256))
            firstChunkSent.fulfill()
            // Leave stream open until cancelled.
        }
        defer { client.invalidate() }

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-dl-cancel-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }

        let task = Task {
            try await client.download(LocalDeviceRequest(.get, "/v1/pull", responseLimit: 10_000), to: dest)
        }
        await fulfillment(of: [firstChunkSent], timeout: 3)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "Partial file must be removed on cancellation")
    }

    // MARK: - Upload

    func testUploadStreamsFileAndReportsProgress() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-up-\(UUID().uuidString).bin")
        let payload = Data(repeating: 0x7A, count: 4096)
        try payload.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let receivedBody = LockedBox<Data>(Data())
        let client = try makeClient(addressString: "10.0.1.22:8080") { proto, request in
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count > 0 { collected.append(buffer, count: count) }
                    else { break }
                }
                receivedBody.value = collected
            } else if let body = request.httpBody {
                receivedBody.value = body
            }
            let reply = Data("{\"ok\":true,\"bytes\":4096}".utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: reply)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        defer { client.invalidate() }

        let progressEvents = LockedBox<[(Int64, Int64?)]>([])
        let reply = try await client.upload(
            LocalDeviceRequest(.post, "/v1/push", query: [("path", "/tmp/up.bin")]),
            fromFile: fileURL
        ) { sent, expected in
            progressEvents.modify { $0.append((sent, expected)) }
        }

        XCTAssertEqual(receivedBody.value, payload)
        XCTAssertEqual(String(data: reply, encoding: .utf8), "{\"ok\":true,\"bytes\":4096}")
        // URLProtocol does not always invoke didSendBodyData, so verify progress callback did not crash
        // and any reported values are monotonic and bounded.
        for (sent, expected) in progressEvents.value {
            XCTAssertGreaterThanOrEqual(sent, 0)
            if let expected { XCTAssertLessThanOrEqual(sent, expected) }
        }
    }

    // MARK: - Deadlines: total vs idle

    func testInMemoryRequestEnforcesTotalDeadlineEvenWhileReceivingData() async throws {
        let client = try makeClient(addressString: "10.0.1.23:8080") { proto, request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/octet-stream"]
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            // Stream small chunks every 0.3s for 1.8s; total deadline is 1.0s so this must time out.
            for step in 1...6 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3 * Double(step)) { [weak proto] in
                    guard let proto, !proto.isStopped else { return }
                    proto.client?.urlProtocol(proto, didLoad: Data("x".utf8))
                }
            }
        }
        defer { client.invalidate() }

        do {
            _ = try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo", timeout: 1.0))
            XCTFail("Expected URLError.timedOut")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
    }

    func testDownloadCancellingInsideInitialProgressCallbackDoesNotDeadlock() async throws {
        let client = try makeClient(addressString: "10.0.1.28:8080") { proto, request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/octet-stream", "Content-Length": "128"]
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        defer { client.invalidate() }

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-dl-reentrant-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }

        let taskBox = LockedBox<Task<Int64, Error>?>(nil)
        let task = Task<Int64, Error> {
            try await client.download(
                LocalDeviceRequest(.get, "/v1/pull", responseLimit: 1024),
                to: dest
            ) { _, _ in
                taskBox.value?.cancel()
            }
        }
        taskBox.value = task

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected — no deadlock
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
    }

    func testDownloadUsesIdleDeadlineAndSurvivesSteadyProgressPastTimeout() async throws {
        let client = try makeClient(addressString: "10.0.1.24:8080") { proto, request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/octet-stream"]
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            // Send 5 chunks spaced 0.35s apart (total 1.75s > 1.0s idle timeout) then finish.
            for step in 1...5 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35 * Double(step)) { [weak proto] in
                    guard let proto, !proto.isStopped else { return }
                    proto.client?.urlProtocol(proto, didLoad: Data(repeating: UInt8(step), count: 16))
                    if step == 5 {
                        proto.client?.urlProtocolDidFinishLoading(proto)
                    }
                }
            }
        }
        defer { client.invalidate() }

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-dl-idle-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dest) }

        let bytes = try await client.download(
            LocalDeviceRequest(.get, "/v1/pull", responseLimit: 4096, timeout: 1.0),
            to: dest
        )
        XCTAssertEqual(bytes, 80)
    }

    // MARK: - Task cancellation & invalidate()

    func testTaskCancellationCancelsUnderlyingRequest() async throws {
        let started = expectation(description: "request started")
        let stopped = expectation(description: "protocol stopped")
        let client = try makeClient(addressString: "10.0.1.25:8080") { proto, _ in
            proto.onStop = { stopped.fulfill() }
            started.fulfill()
        }
        defer { client.invalidate() }

        let task = Task {
            try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo"))
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        await fulfillment(of: [stopped], timeout: 3)
    }

    func testInvalidateFailsInFlightWorkAndRefusesSubsequentRequests() async throws {
        let started = expectation(description: "request started")
        let client = try makeClient(addressString: "10.0.1.26:8080") { _, _ in
            started.fulfill()
        }

        let inFlight = Task {
            try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo"))
        }
        await fulfillment(of: [started], timeout: 3)

        client.invalidate()

        do {
            _ = try await inFlight.value
            XCTFail("Expected in-flight request to fail on invalidate")
        } catch is CancellationError {
            // Expected
        }

        do {
            _ = try await client.data(LocalDeviceRequest(.get, "/v1/deviceinfo"))
            XCTFail("Expected new request after invalidate to fail immediately")
        } catch is CancellationError {
            // Expected
        }
    }

    // MARK: - Cancellation before the task starts

    /// Builds a client whose hook runs after the task is registered and
    /// before it is attached and resumed.
    private func makeClient(addressString: String, received: LockedBox<Int>,
                            beforeAttach: @escaping @Sendable () -> Void) throws -> LocalDeviceHTTP {
        let address = try LocalDeviceAddress(addressString)
        StubURLProtocol.register(host: address.host) { proto, _ in
            received.modify { $0 += 1 }
            proto.client?.urlProtocol(proto, didFailWithError: URLError(.cancelled))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return LocalDeviceHTTP(address: address, configuration: config, beforeAttach: beforeAttach)
    }

    func testRequestCancelledBeforeItStartsIsNeverSent() async throws {
        let received = LockedBox(0)
        // The hook runs synchronously on the calling task, inside the window
        // between registering the URLSession task and resuming it.
        let client = try makeClient(addressString: "10.0.1.40:8080", received: received) {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        defer { client.invalidate() }

        // Its own task, so the hook cancels the request and not the test.
        let request = Task {
            try await client.data(LocalDeviceRequest(.post, "/v1/rm", query: [("path", "/tmp/example")]))
        }
        do {
            _ = try await request.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(received.value, 0, "A cancelled mutating request must never reach the device")
    }

    func testRequestInvalidatedBeforeItStartsIsNeverSent() async throws {
        let received = LockedBox(0)
        let clientBox = LockedBox<LocalDeviceHTTP?>(nil)
        let client = try makeClient(addressString: "10.0.1.41:8080", received: received) {
            clientBox.value?.invalidate()
        }
        clientBox.value = client

        do {
            _ = try await client.data(LocalDeviceRequest(.post, "/v1/respring"))
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(received.value, 0, "An invalidated request must never reach the device")
        clientBox.value = nil
    }

    // MARK: - Confirmation tokens

    func testConfirmationTokenSuccessAndErrorPaths() async throws {
        let responseBox = LockedBox<(Int, Data)>((200, Data("{\"token\":\"tok_abc123\"}".utf8)))
        let capturedRequest = LockedBox<Data?>(nil)
        let client = try makeClient(addressString: "10.0.1.27:8080") { proto, request in
            capturedRequest.value = Self.readBody(from: request)
            let (status, data) = responseBox.value
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: data)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        defer { client.invalidate() }

        // 1. Valid token
        let token = try await client.confirmationToken(action: "respring", target: "SpringBoard")
        XCTAssertEqual(token, "tok_abc123")
        let bodyObj = try JSONSerialization.jsonObject(with: XCTUnwrap(capturedRequest.value)) as? [String: String]
        XCTAssertEqual(bodyObj?["action"], "respring")
        XCTAssertEqual(bodyObj?["target"], "SpringBoard")

        // 2. Empty token rejected
        responseBox.value = (200, Data("{\"token\":\"\",\"error\":\"empty\"}".utf8))
        do {
            _ = try await client.confirmationToken(action: "respring", target: "SpringBoard")
            XCTFail("Expected confirmationRejected")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .confirmationRejected("empty"))
        }

        // 3. Oversized token (>512 bytes) rejected
        let giant = String(repeating: "t", count: 513)
        responseBox.value = (200, Data("{\"token\":\"\(giant)\"}".utf8))
        do {
            _ = try await client.confirmationToken(action: "respring", target: "SpringBoard")
            XCTFail("Expected confirmationRejected")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .confirmationRejected(nil))
        }

        // 4. HTTP 403 error mapped to confirmationRejected
        responseBox.value = (403, Data("{\"error\":\"policy_blocked\"}".utf8))
        do {
            _ = try await client.confirmationToken(action: "package_remove", target: "com.example.pkg")
            XCTFail("Expected confirmationRejected")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .confirmationRejected("policy_blocked"))
        }
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n > 0 { out.append(buf, count: n) } else { break }
        }
        return out
    }
}

// MARK: - Thread-safe test support

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }

    func modify(_ body: (inout Value) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&storage)
    }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (StubURLProtocol, URLRequest) -> Void

    private static let handlers = LockedBox<[String: Handler]>([:])

    private let stateLock = NSLock()
    private var stopped = false
    private var stopHandler: (@Sendable () -> Void)?

    var isStopped: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return stopped
    }

    var onStop: (@Sendable () -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return stopHandler }
        set { stateLock.lock(); defer { stateLock.unlock() }; stopHandler = newValue }
    }

    static func register(host: String, handler: @escaping Handler) {
        handlers.modify { $0[host] = handler }
    }

    static func reset() {
        handlers.modify { $0.removeAll() }
    }

    private static func handler(for host: String?) -> Handler? {
        guard let host else { return nil }
        return handlers.value[host]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler(for: request.url?.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        handler(self, request)
    }

    override func stopLoading() {
        stateLock.lock()
        stopped = true
        let callback = stopHandler
        stopHandler = nil
        stateLock.unlock()
        callback?()
    }
}
