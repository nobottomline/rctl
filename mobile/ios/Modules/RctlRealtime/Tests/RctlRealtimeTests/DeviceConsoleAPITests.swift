@preconcurrency import Foundation
import XCTest
@testable import RctlRealtime

final class DeviceConsoleAPITests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient(
        host: String,
        handler: @escaping @Sendable (URLRequest, Data?) -> (Int, Data)
    ) throws -> LocalDeviceHTTP {
        let address = try LocalDeviceAddress("\(host):8080")
        StubURLProtocol.register(host: address.host) { proto, request in
            let body = Self.readBody(from: request)
            let (status, payload) = handler(request, body)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: payload)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return LocalDeviceHTTP(address: address, configuration: config)
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n > 0 { data.append(buf, count: n) } else { break }
        }
        return data
    }

    func testDeviceInfoAndAudioOutputDecodeAndClampValues() async throws {
        let client = try makeClient(host: "10.0.2.10") { request, _ in
            if request.url?.path == "/v1/deviceinfo" {
                let json = """
                {
                  "name": "Lab Tablet",
                  "model": "iPad",
                  "model_id": "iPad13,1",
                  "ios": "14.8",
                  "build": "18H17",
                  "battery": "82%",
                  "battery_state": "charging",
                  "brightness": 1.4,
                  "cpu": "arm64e · 8 cores",
                  "memory": "8 GB",
                  "storage": "120 GB free of 256 GB",
                  "uptime": "2d 4h",
                  "udid": "00008030-0000000000000000",
                  "serial": "SYNTHETIC01",
                  "imei": ""
                }
                """
                return (200, Data(json.utf8))
            }
            XCTAssertEqual(request.url?.path, "/v1/audio_output")
            XCTAssertEqual(request.url?.query, "status=1")
            return (200, Data("{\"ok\":true,\"device\":true,\"volume\":0.625}".utf8))
        }
        defer { client.invalidate() }

        let info = try await client.deviceInfo()
        XCTAssertEqual(info.name, "Lab Tablet")
        XCTAssertEqual(info.modelID, "iPad13,1")
        XCTAssertEqual(info.brightness, 1.0, "Out-of-range brightness clamps to 1.0")
        XCTAssertNil(info.imei, "Empty strings normalize to nil")

        let audio = try await client.audioOutputInfo()
        XCTAssertEqual(audio.deviceEnabled, true)
        XCTAssertEqual(audio.volume, 0.625)
    }

    func testDiagnosticsDecodesCategoriesAndSkipsMalformedEntries() async throws {
        let client = try makeClient(host: "10.0.2.11") { _, _ in
            let json = """
            {
              "categories": [
                {
                  "title": "Jailbreak",
                  "fields": [
                    {"label": "Type", "value": "rootful"},
                    {"label": "", "value": "ignored"},
                    {"label": "SSH", "value": ""}
                  ]
                },
                { "title": "   ", "fields": [] }
              ]
            }
            """
            return (200, Data(json.utf8))
        }
        defer { client.invalidate() }

        let diag = try await client.diagnostics()
        XCTAssertEqual(diag.categories.count, 1)
        XCTAssertEqual(diag.categories[0].title, "Jailbreak")
        XCTAssertEqual(diag.categories[0].fields.map(\.label), ["Type", "SSH"])
        XCTAssertEqual(diag.categories[0].fields.map(\.value), ["rootful", "-"])
    }

    func testAppsDecodesDeduplicatesAndSkipsIncompleteRows() async throws {
        let client = try makeClient(host: "10.0.2.12") { _, _ in
            let json = """
            [
              {"id": "com.apple.Preferences", "name": "Settings"},
              {"id": "com.apple.Preferences", "name": "Duplicate"},
              {"id": "", "name": "MissingID"},
              {"id": "com.apple.mobilesafari", "name": "Safari"}
            ]
            """
            return (200, Data(json.utf8))
        }
        defer { client.invalidate() }

        let apps = try await client.apps()
        XCTAssertEqual(apps, [
            DeviceApp(id: "com.apple.Preferences", name: "Settings"),
            DeviceApp(id: "com.apple.mobilesafari", name: "Safari"),
        ])
    }

    func testBrightnessAndFXAndNotificationEndpointsEncodeExactQueries() async throws {
        let seen = LockedBox<[(String, String, String?)]>([])
        let client = try makeClient(host: "10.0.2.13") { request, _ in
            seen.modify { $0.append((request.httpMethod ?? "", request.url?.path ?? "", request.url?.query)) }
            return (200, Data("{\"ok\":true}".utf8))
        }
        defer { client.invalidate() }

        try await client.setBrightness(0.4567)
        try await client.launchApp(bundleID: "com.apple.Preferences")
        try await client.openURL("https://example.com/a?x=1&y=2")
        try await client.typeText("hi+there")
        try await client.showAlert(title: "Heads up", message: "Check screen")
        try await client.showToast("Saved")
        try await client.showBanner("Hello", seconds: 4)
        try await client.speak("Testing", pitch: 0.45, rate: 0.38)
        try await client.playSound(id: 1304)
        try await client.flashScreen(times: 8, hexColor: "#FF00AA")
        try await client.spook("Boo!")

        let queries = seen.value
        XCTAssertEqual(queries.count, 11)
        XCTAssertEqual(queries[0].1, "/v1/brightness")
        XCTAssertEqual(queries[0].2, "v=0.457")
        XCTAssertEqual(queries[1].1, "/v1/launch")
        XCTAssertEqual(queries[1].2, "bundle=com.apple.Preferences")
        XCTAssertEqual(queries[2].1, "/v1/openurl")
        XCTAssertEqual(queries[2].2, "url=https%3A%2F%2Fexample.com%2Fa%3Fx%3D1%26y%3D2")
        XCTAssertEqual(queries[3].1, "/v1/type")
        XCTAssertEqual(queries[3].2, "text=hi%2Bthere")
        XCTAssertEqual(queries[4].1, "/v1/alert")
        XCTAssertEqual(queries[4].2, "title=Heads%20up&message=Check%20screen")
        XCTAssertEqual(queries[5].1, "/v1/toast")
        XCTAssertEqual(queries[5].2, "text=Saved")
        XCTAssertEqual(queries[6].1, "/v1/banner")
        XCTAssertEqual(queries[6].2, "text=Hello&secs=4.0")
        XCTAssertEqual(queries[7].1, "/v1/say")
        XCTAssertEqual(queries[7].2, "text=Testing&pitch=0.45&rate=0.38")
        XCTAssertEqual(queries[8].1, "/v1/sound")
        XCTAssertEqual(queries[8].2, "id=1304")
        XCTAssertEqual(queries[9].1, "/v1/flash")
        XCTAssertEqual(queries[9].2, "times=8&color=ff00aa")
        XCTAssertEqual(queries[10].1, "/v1/spook")
        XCTAssertEqual(queries[10].2, "text=Boo%21")
    }

    func testURLAndScriptAndInputValidationRejectBadInputsBeforeNetwork() throws {
        XCTAssertEqual(try DeviceConsoleValidation.validateOpenURL("https://apple.com"), "https://apple.com")
        XCTAssertEqual(try DeviceConsoleValidation.validateOpenURL("prefs:root=WIFI"), "prefs:root=WIFI")

        for badURL in ["", "   ", "apple.com", "https://", "javascript:alert(1)", "data:text/html,hi", "file:///etc/passwd", "https://a.com/a\nb"] {
            XCTAssertThrowsError(try DeviceConsoleValidation.validateOpenURL(badURL), "Expected rejection for \(badURL)")
        }

        XCTAssertNoThrow(try DeviceConsoleValidation.validateScriptJSON("{\"actions\":[{\"type\":\"tap\",\"x\":0.5,\"y\":0.5}]}"))
        XCTAssertNoThrow(try DeviceConsoleValidation.validateScriptJSON("[{\"type\":\"wait\",\"ms\":100}]"))

        for badScript in ["", "not json", "{}", "{\"actions\":[]}", "[{\"x\":1}]", "{\"actions\":[{\"type\":\"\"}]}"] {
            XCTAssertThrowsError(try DeviceConsoleValidation.validateScriptJSON(badScript), "Expected rejection for \(badScript)")
        }

        XCTAssertThrowsError(try DeviceConsoleValidation.validateHexColor("zzzzzz"))
        XCTAssertThrowsError(try DeviceConsoleValidation.validateHexColor("fff"))
    }

    func testRunScriptAndRespringSendExpectedPOSTPayloads() async throws {
        let requests = LockedBox<[(String, String, [String: Any])]>( [])
        let client = try makeClient(host: "10.0.2.14") { request, body in
            let obj = (body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
            requests.modify { $0.append((request.httpMethod ?? "", request.url?.path ?? "", obj)) }
            if request.url?.path == "/v1/confirmation" {
                return (200, Data("{\"token\":\"tok_respring_1\"}".utf8))
            }
            return (200, Data("{\"ok\":true}".utf8))
        }
        defer { client.invalidate() }

        try await client.runScript("{\"actions\":[{\"type\":\"button\",\"name\":\"home\"}]}")
        try await client.respring()

        let log = requests.value
        XCTAssertEqual(log.count, 3)
        XCTAssertEqual(log[0].0, "POST")
        XCTAssertEqual(log[0].1, "/v1/script")
        XCTAssertEqual(log[1].0, "POST")
        XCTAssertEqual(log[1].1, "/v1/confirmation")
        XCTAssertEqual(log[1].2["action"] as? String, "respring")
        XCTAssertEqual(log[1].2["target"] as? String, "SpringBoard")
        XCTAssertEqual(log[2].0, "POST")
        XCTAssertEqual(log[2].1, "/v1/respring")
        XCTAssertEqual(log[2].2["token"] as? String, "tok_respring_1")
    }
}
