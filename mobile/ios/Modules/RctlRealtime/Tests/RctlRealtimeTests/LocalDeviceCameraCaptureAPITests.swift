import Foundation
import XCTest
@testable import RctlRealtime

final class LocalDeviceCameraCaptureAPITests: XCTestCase {
    private static let testAddress = try! LocalDeviceAddress("192.168.10.25:8080")

    private func makeHTTP(
        handler: @escaping @Sendable (URLRequest) throws -> (status: Int, headers: [String: String], body: Data)
    ) -> LocalDeviceHTTP {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CameraCaptureStubURLProtocol.self]
        let port = CameraCaptureStubURLProtocol.allocatePort(handler: handler)
        addTeardownBlock {
            CameraCaptureStubURLProtocol.unregister(port: port)
        }
        let address = try! LocalDeviceAddress("192.168.10.25:\(port)")
        return LocalDeviceHTTP(address: address, configuration: config)
    }

    // MARK: - Camera API

    func testCameraStatusDecodesAndValidatesFields() async throws {
        let http = makeHTTP { request in
            XCTAssertEqual(request.url?.path, "/v1/cam_status")
            XCTAssertEqual(request.url?.query, "lease=1")
            let body = """
            {
              "enabled": true,
              "state": "live",
              "position": "front",
              "generation": 4,
              "fps": 10,
              "bitrate": 1500000,
              "owner": "com.example.viewer",
              "frames": 42,
              "bytes": 123456,
              "last_frame_ms": 15,
              "recording": true,
              "record_bytes": 65536,
              "record_ms": 4200,
              "record_path": "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts"
            }
            """
            return (200, ["Content-Type": "application/json"], Data(body.utf8))
        }
        defer { http.invalidate() }

        let status = try await http.cameraStatus(renewLease: true)
        XCTAssertTrue(status.enabled)
        XCTAssertEqual(status.state, .live)
        XCTAssertEqual(status.position, .front)
        XCTAssertEqual(status.generation, 4)
        XCTAssertEqual(status.owner, "com.example.viewer")
        XCTAssertTrue(status.recording)
        XCTAssertEqual(status.recordBytes, 65_536)
        XCTAssertEqual(status.recordMilliseconds, 4_200)
        XCTAssertEqual(status.recordPath, "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts")
        XCTAssertFalse(status.hasDownloadableRecording)
    }

    func testCameraStatusRejectsInvalidStateAndStripsUnsafeRecordPath() async throws {
        let badStateHTTP = makeHTTP { _ in
            let body = #"{"enabled":true,"state":"bogus","position":"back"}"#
            return (200, [:], Data(body.utf8))
        }
        defer { badStateHTTP.invalidate() }
        do {
            _ = try await badStateHTTP.cameraStatus()
            XCTFail("Expected invalidResponse")
        } catch let error as LocalDeviceAPIError {
            XCTAssertEqual(error, .invalidResponse)
        }

        let traversalHTTP = makeHTTP { _ in
            let body = #"{"enabled":false,"state":"off","position":"back","recording":false,"record_bytes":500,"record_path":"/tmp/../etc/passwd"}"#
            return (200, [:], Data(body.utf8))
        }
        defer { traversalHTTP.invalidate() }
        let status = try await traversalHTTP.cameraStatus()
        XCTAssertNil(status.recordPath)
        XCTAssertFalse(status.hasDownloadableRecording)
    }

    func testSetCameraLiveEncodesClampedQueryParameters() async throws {
        let queries = LockedArray<String>()
        let http = makeHTTP { request in
            XCTAssertEqual(request.url?.path, "/v1/cam_live")
            queries.append(request.url?.query ?? "")
            let body = #"{"enabled":true,"state":"waiting_for_app","position":"front"}"#
            return (200, [:], Data(body.utf8))
        }
        defer { http.invalidate() }

        _ = try await http.setCameraLive(enabled: true, position: .front, fps: 99, bitrate: 100)
        _ = try await http.setCameraLive(enabled: false)

        let recorded = queries.snapshot()
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded[0], "on=1&pos=front&fps=30&bitrate=300000")
        XCTAssertEqual(recorded[1], "on=0")
    }

    func testCameraRecordingMaps409ToTypedError() async throws {
        let http = makeHTTP { request in
            XCTAssertEqual(request.url?.path, "/v1/cam_record")
            XCTAssertEqual(request.url?.query, "on=1")
            return (409, [:], Data(#"{"error":"start live camera before recording"}"#.utf8))
        }
        defer { http.invalidate() }

        do {
            _ = try await http.setCameraRecording(true)
            XCTFail("Expected liveCameraRequiredForRecording")
        } catch let error as DeviceCameraError {
            XCTAssertEqual(error, .liveCameraRequiredForRecording)
        }
    }

    func testCaptureCameraStillValidatesJPEGAndMaps409() async throws {
        let conflictHTTP = makeHTTP { request in
            XCTAssertEqual(request.url?.path, "/v1/camera")
            XCTAssertEqual(request.url?.query, "pos=back")
            return (409, [:], Data(#"{"error":"stop live camera before taking a still"}"#.utf8))
        }
        defer { conflictHTTP.invalidate() }
        do {
            _ = try await conflictHTTP.captureCameraStill(position: .back)
            XCTFail("Expected liveCameraActiveForStill")
        } catch let error as DeviceCameraError {
            XCTAssertEqual(error, .liveCameraActiveForStill)
        }

        let badBytesHTTP = makeHTTP { _ in
            (200, ["Content-Type": "image/jpeg"], Data("not a jpeg".utf8))
        }
        defer { badBytesHTTP.invalidate() }
        do {
            _ = try await badBytesHTTP.captureCameraStill(position: .front)
            XCTFail("Expected invalidStillImage")
        } catch let error as DeviceCameraError {
            XCTAssertEqual(error, .invalidStillImage)
        }

        let validJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
        let okHTTP = makeHTTP { request in
            XCTAssertEqual(request.url?.query, "pos=front")
            return (200, ["Content-Type": "image/jpeg"], validJPEG)
        }
        defer { okHTTP.invalidate() }
        let received = try await okHTTP.captureCameraStill(position: .front)
        XCTAssertEqual(received, validJPEG)
    }

    func testDownloadCameraRecordingStreamsAndRejectsUnsafePaths() async throws {
        let payload = Data(repeating: 0x47, count: 188 * 4)
        let http = makeHTTP { request in
            XCTAssertEqual(request.url?.path, "/v1/pull_stream")
            return (200, ["Content-Type": "application/octet-stream"], payload)
        }
        defer { http.invalidate() }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-api-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("out.ts")

        do {
            _ = try await http.downloadCameraRecording(remotePath: "relative/path.ts", to: dest)
            XCTFail("Expected invalidRecordingPath")
        } catch let error as DeviceCameraError {
            XCTAssertEqual(error, .invalidRecordingPath)
        }

        do {
            _ = try await http.downloadCameraRecording(remotePath: "/var/mobile/../etc/hosts", to: dest)
            XCTFail("Expected invalidRecordingPath")
        } catch let error as DeviceCameraError {
            XCTAssertEqual(error, .invalidRecordingPath)
        }

        let written = try await http.downloadCameraRecording(
            remotePath: "/var/mobile/Library/Caches/com.greatlove.rctl/camera-recording.ts",
            to: dest
        )
        XCTAssertEqual(written, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: dest), payload)
    }

    // MARK: - Screenshot, Clipboard, Quality API

    func testCaptureScreenshotValidatesPNGHeader() async throws {
        let validPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        let okHTTP = makeHTTP { request in
            XCTAssertEqual(request.url?.path, "/v1/screenshot")
            return (200, ["Content-Type": "image/png"], validPNG)
        }
        defer { okHTTP.invalidate() }
        let result = try await okHTTP.captureScreenshot()
        XCTAssertEqual(result, validPNG)

        let badHTTP = makeHTTP { _ in
            (200, ["Content-Type": "image/png"], Data("<html>error</html>".utf8))
        }
        defer { badHTTP.invalidate() }
        do {
            _ = try await badHTTP.captureScreenshot()
            XCTFail("Expected invalidPNGData")
        } catch let error as DeviceScreenshotError {
            XCTAssertEqual(error, .invalidPNGData)
        }
    }

    func testClipboardGetAndBoundedSend() async throws {
        let receivedBodies = LockedArray<Data>()
        let http = makeHTTP { request in
            XCTAssertEqual(request.url?.path, "/v1/clipboard")
            if request.httpMethod == "GET" {
                return (200, ["Content-Type": "application/json"], Data(#"{"text":"hello from device"}"#.utf8))
            }
            XCTAssertEqual(request.httpMethod, "POST")
            if let body = request.httpBody {
                receivedBodies.append(body)
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buf, maxLength: buf.count)
                    if read > 0 { data.append(buf, count: read) } else { break }
                }
                receivedBodies.append(data)
            }
            return (200, ["Content-Type": "application/json"], Data(#"{"ok":true}"#.utf8))
        }
        defer { http.invalidate() }

        let text = try await http.clipboardText()
        XCTAssertEqual(text, "hello from device")

        try await http.setClipboardText("copied unicode text — привет")
        XCTAssertEqual(receivedBodies.snapshot().first, Data("copied unicode text — привет".utf8))

        // Bounds & validation checks
        do {
            try await http.setClipboardText("")
            XCTFail("Expected emptyText")
        } catch let error as DeviceClipboardError {
            XCTAssertEqual(error, .emptyText)
        }

        do {
            try await http.setClipboardText("abc\0def")
            XCTFail("Expected containsNullCharacter")
        } catch let error as DeviceClipboardError {
            XCTAssertEqual(error, .containsNullCharacter)
        }

        let oversized = String(repeating: "a", count: LocalDeviceHTTP.maximumClipboardSendBytes + 1)
        do {
            try await http.setClipboardText(oversized)
            XCTFail("Expected tooLarge")
        } catch let error as DeviceClipboardError {
            XCTAssertEqual(error, .tooLarge(limitBytes: LocalDeviceHTTP.maximumClipboardSendBytes))
        }
    }

    func testApplyQualityFormatsAndClampsConfig() async throws {
        let queries = LockedArray<String>()
        let http = makeHTTP { request in
            XCTAssertEqual(request.url?.path, "/config")
            queries.append(request.url?.query ?? "")
            return (200, ["Content-Type": "text/plain"], Data("ok".utf8))
        }
        defer { http.invalidate() }

        try await http.applyQuality(DeviceQualityConfig(preset: .smooth))
        try await http.applyQuality(DeviceQualityConfig(scale: 99, fps: 1, bitrate: 100))

        let recorded = queries.snapshot()
        XCTAssertEqual(recorded, [
            "scale=0.50&fps=60&bitrate=5000000",
            "scale=1.00&fps=5&bitrate=300000",
        ])
    }
}

private final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Element] = []

    func append(_ value: Element) {
        lock.lock(); defer { lock.unlock() }
        values.append(value)
    }

    func snapshot() -> [Element] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

private final class CameraCaptureStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (status: Int, headers: [String: String], body: Data)

    private static let lock = NSLock()
    private nonisolated(unsafe) static var nextPort: UInt16 = 18080
    private nonisolated(unsafe) static var handlersByPort: [Int: Handler] = [:]

    static func allocatePort(handler: @escaping Handler) -> Int {
        lock.lock(); defer { lock.unlock() }
        let port = Int(nextPort)
        nextPort = nextPort == 60000 ? 18080 : nextPort + 1
        handlersByPort[port] = handler
        return port
    }

    static func unregister(port: Int) {
        lock.lock(); defer { lock.unlock() }
        handlersByPort.removeValue(forKey: port)
    }

    private static func handler(for request: URLRequest) -> Handler? {
        guard let port = request.url?.port else { return nil }
        lock.lock(); defer { lock.unlock() }
        return handlersByPort[port]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler(for: request), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (status, headers, body) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
