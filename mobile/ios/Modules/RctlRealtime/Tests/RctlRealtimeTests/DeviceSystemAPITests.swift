@preconcurrency import Foundation
import XCTest
@testable import RctlRealtime

final class DeviceSystemAPITests: XCTestCase {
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

    func testPackagesTweaksAndDylibsDecodeAndSanitizeFields() async throws {
        let client = try makeClient(host: "10.0.3.10") { request, _ in
            switch request.url?.path {
            case "/v1/packages":
                let json = """
                {
                  "count": 2,
                  "packages": [
                    {
                      "id": "com.example.tool",
                      "name": "Example Tool",
                      "version": "1.2.3",
                      "section": "Tweaks",
                      "author": "Alex <alex@example.net>",
                      "desc": "Helpful utility",
                      "size": 24576,
                      "role": "",
                      "home": "https://repo.example.net/tool",
                      "depiction": "javascript:alert(1)",
                      "icon": "file:///Applications/icon.png",
                      "installed": 1700000000
                    },
                    {
                      "id": "org.example.dev",
                      "name": "",
                      "version": "2.0",
                      "section": "Development",
                      "author": "",
                      "desc": "",
                      "size": -10,
                      "role": "developer",
                      "home": "",
                      "depiction": "",
                      "icon": "",
                      "installed": -5
                    }
                  ]
                }
                """
                return (200, Data(json.utf8))
            case "/v1/tweaks":
                let json = """
                {
                  "count": 1,
                  "tweaks": [
                    {
                      "name": "ExampleTweak",
                      "path": "/Library/MobileSubstrate/DynamicLibraries/ExampleTweak.dylib",
                      "bundles": ["com.apple.springboard"],
                      "executables": [],
                      "size": 40960,
                      "enabled": true,
                      "present": true
                    }
                  ]
                }
                """
                return (200, Data(json.utf8))
            case "/v1/dylibs":
                let json = """
                {
                  "count": 2,
                  "process": "rctld",
                  "dylibs": [
                    {"name": "ExampleTweak.dylib", "path": "/Library/MobileSubstrate/DynamicLibraries/ExampleTweak.dylib", "size": 40960, "injected": true},
                    {"name": "libSystem.B.dylib", "path": "/usr/lib/libSystem.B.dylib", "size": 8192, "injected": false}
                  ]
                }
                """
                return (200, Data(json.utf8))
            default:
                return (404, Data("{}".utf8))
            }
        }
        defer { client.invalidate() }

        let packages = try await client.packages()
        XCTAssertEqual(packages.count, 2)
        XCTAssertTrue(packages[0].isUserPackage)
        XCTAssertFalse(packages[1].isUserPackage)
        XCTAssertEqual(packages[1].name, "org.example.dev")
        XCTAssertEqual(packages[1].size, 0)
        XCTAssertEqual(packages[1].installed, 0)
        XCTAssertEqual(packages[0].safeHomepageURL?.absoluteString, "https://repo.example.net/tool")
        XCTAssertNil(packages[0].safeDepictionURL, "Non-HTTP depiction schemes must be rejected")
        XCTAssertEqual(DeviceSystemValidation.cleanAuthor(packages[0].author), "Alex")

        let tweaks = try await client.tweaks()
        XCTAssertEqual(tweaks.count, 1)
        XCTAssertEqual(tweaks[0].bundles, ["com.apple.springboard"])

        let dylibList = try await client.dylibs()
        XCTAssertEqual(dylibList.process, "rctld")
        XCTAssertEqual(dylibList.dylibs.count, 2)
        XCTAssertTrue(dylibList.dylibs[0].injected)
        XCTAssertFalse(dylibList.dylibs[1].injected)
    }

    func testPackageMetaFilesAndOwnerEndpoints() async throws {
        let client = try makeClient(host: "10.0.3.11") { request, _ in
            switch request.url?.path {
            case "/v1/pkg_meta":
                XCTAssertEqual(request.url?.query, "id=com.example.tool")
                return (200, Data("{\"depiction\":\"https://repo.example.net/dep\",\"maintainer\":\"Maint <m@example.net>\"}".utf8))
            case "/v1/pkg_files":
                XCTAssertEqual(request.url?.query, "id=com.example.tool")
                return (200, Data("{\"count\":2,\"files\":[\"/usr/bin/tool\",\"/Library/MobileSubstrate/DynamicLibraries/ExampleTweak.dylib\"]}".utf8))
            case "/v1/owner":
                if request.url?.query == "path=%2Fusr%2Fbin%2Ftool" {
                    return (200, Data("{\"package\":\"com.example.tool\"}".utf8))
                }
                return (200, Data("{\"package\":\"\"}".utf8))
            default:
                return (404, Data("{}".utf8))
            }
        }
        defer { client.invalidate() }

        let meta = try await client.packageMeta(id: "com.example.tool")
        XCTAssertEqual(meta.safeDepictionURL?.absoluteString, "https://repo.example.net/dep")
        XCTAssertEqual(DeviceSystemValidation.cleanAuthor(meta.maintainer), "Maint")

        let files = try await client.packageFiles(id: "com.example.tool")
        XCTAssertEqual(files.count, 2)

        let owner = try await client.packageOwner(path: "/usr/bin/tool")
        XCTAssertEqual(owner, "com.example.tool")

        let missing = try await client.packageOwner(path: "/tmp/unowned")
        XCTAssertNil(missing)
    }

    func testDestructiveToggleTweakAndRemovePackageUseConfirmationTokens() async throws {
        let calls = LockedBox<[(String, String, [String: Any])]>([])
        let client = try makeClient(host: "10.0.3.12") { request, body in
            let obj = (body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
            calls.modify { $0.append((request.httpMethod ?? "", request.url?.path ?? "", obj)) }
            switch request.url?.path {
            case "/v1/confirmation":
                let action = obj["action"] as? String ?? ""
                return (200, Data("{\"token\":\"tok_\(action)\"}".utf8))
            case "/v1/tweak_toggle":
                return (200, Data("{\"ok\":true,\"enabled\":false}".utf8))
            case "/v1/pkg_remove":
                return (200, Data("{\"ok\":true,\"output\":\"Removing com.example.tool\"}".utf8))
            default:
                return (404, Data("{}".utf8))
            }
        }
        defer { client.invalidate() }

        let tweakPath = "/Library/MobileSubstrate/DynamicLibraries/ExampleTweak.dylib"
        let toggleResult = try await client.toggleTweak(path: tweakPath, enabled: false)
        XCTAssertTrue(toggleResult.ok)
        XCTAssertFalse(toggleResult.enabled)

        let removeResult = try await client.removePackage(id: "com.example.tool")
        XCTAssertTrue(removeResult.ok)
        XCTAssertEqual(removeResult.output, "Removing com.example.tool")

        let log = calls.value
        XCTAssertEqual(log.count, 4)
        XCTAssertEqual(log[0].1, "/v1/confirmation")
        XCTAssertEqual(log[0].2["action"] as? String, "tweak_toggle")
        XCTAssertEqual(log[0].2["target"] as? String, tweakPath)
        XCTAssertEqual(log[1].1, "/v1/tweak_toggle")
        XCTAssertEqual(log[1].2["token"] as? String, "tok_tweak_toggle")
        XCTAssertEqual(log[1].2["enabled"] as? Bool, false)
        XCTAssertEqual(log[2].1, "/v1/confirmation")
        XCTAssertEqual(log[2].2["action"] as? String, "package_remove")
        XCTAssertEqual(log[2].2["target"] as? String, "com.example.tool")
        XCTAssertEqual(log[3].1, "/v1/pkg_remove")
        XCTAssertEqual(log[3].2["token"] as? String, "tok_package_remove")
        XCTAssertEqual(log[3].2["id"] as? String, "com.example.tool")
    }

    func testValidationRejectsUnsafePackageIDsAndPaths() {
        XCTAssertEqual(try DeviceSystemValidation.validatePackageID("com.example.pkg+1_2-a"), "com.example.pkg+1_2-a")
        for badID in ["", "a b", "../etc", "pkg;rm", "pkg/sub"] {
            XCTAssertThrowsError(try DeviceSystemValidation.validatePackageID(badID)) { error in
                XCTAssertEqual(error as? DeviceSystemInputError, .invalidPackageID)
            }
        }

        XCTAssertNoThrow(try DeviceSystemValidation.validateTweakPath("/Library/MobileSubstrate/DynamicLibraries/A.dylib"))
        XCTAssertNoThrow(try DeviceSystemValidation.validateTweakPath("/var/jb/usr/lib/TweakInject/A.dylib.disabled"))
        for badTweak in ["/usr/lib/libSystem.B.dylib", "/Library/MobileSubstrate/DynamicLibraries/A.plist", "relative/DynamicLibraries/A.dylib", "/Library/MobileSubstrate/DynamicLibraries/../A.dylib"] {
            XCTAssertThrowsError(try DeviceSystemValidation.validateTweakPath(badTweak))
        }

        for badPath in ["", "relative/path", "/a/../b", "/a\nb"] {
            XCTAssertThrowsError(try DeviceSystemValidation.validateDevicePath(badPath)) { error in
                XCTAssertEqual(error as? DeviceSystemInputError, .invalidFilePath)
            }
        }
    }
}
