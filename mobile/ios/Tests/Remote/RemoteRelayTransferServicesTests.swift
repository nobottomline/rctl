import RctlProtocol
import RctlRealtime
import XCTest
@testable import Rctl

/// The relay implementations of Files, Photos, camera stills, screenshots,
/// recording exports and System's destructive actions against an in-memory
/// device behind both controller channels: what they send, in which order,
/// and what they refuse before sending.
@MainActor
final class RemoteRelayTransferServicesTests: XCTestCase {
    private static let withoutTerminal = RemoteRelayTestContext.allScopes.subtracting(["terminal"])
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-relay-transfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func localFile(_ data: Data, name: String = "upload.bin") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func filesService(scopes: Set<String> = withoutTerminal,
                              authentication: StubDeviceOwnerAuthentication = StubDeviceOwnerAuthentication(),
                              responder: (@Sendable (RemoteFakeTransferDevice.Request) -> String?)? = nil)
        -> (RelayRemoteFilesService, RemoteFakeTransferDevice) {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make(responder)
        let services = RemoteRelayTestContext.transferServices(operations, transfers,
                                                               context: RemoteRelayTestContext.transferRelay(scopes: scopes))
        let service = RelayRemoteFilesService(services: services, operations: operations, transfers: transfers,
                                              authentication: authentication)
        retained.append(services)
        return (service, device)
    }

    private var retained: [AnyObject] = []

    // MARK: Factory

    func testFactoryUsesTheTransferChannelOnlyWhenTheSessionHasIt() throws {
        let (operations, transfers, _) = RemoteFakeTransferDevice.make()
        let relay = RemoteToolServiceFactory(services: RemoteRelayTestContext.transferServices(operations, transfers))
        XCTAssertTrue(relay.files() is RelayRemoteFilesService)
        XCTAssertTrue(relay.photos() is RelayRemotePhotosService)
        XCTAssertTrue(relay.screenshot() is RelayRemoteScreenshotService)
        XCTAssertTrue(relay.camera() is RelayRemoteCameraService)
        XCTAssertTrue(relay.audio() is RelayRemoteAudioAPI)

        let lan = RemoteToolServiceFactory(services: RemoteDeviceServices(
            http: LocalDeviceHTTP(address: try LocalDeviceAddress("10.0.1.99:8080")), operations: operations,
            transfers: transfers, realtime: RctlRealtimeSession { _ in }, deviceName: "Lab iPad", featureContext: .disconnectedLocal))
        XCTAssertNil(lan.services.transfers, "A LAN session never holds the relay transfer client")
        XCTAssertTrue(lan.files() is LiveRemoteFilesService)
        XCTAssertTrue(lan.photos() is LiveRemotePhotosService)
        XCTAssertTrue(lan.screenshot() is LiveRemoteScreenshotService)
    }

    // MARK: Files

    func testFilesListPagesAndDownloadsByTransfer() async throws {
        let (service, device) = filesService { request in
            guard request.op == "files.list" else { return nil }
            return (request.args["cursor"] as? NSNumber)?.intValue == 0
                ? #"{"items":[{"name":"Documents","directory":true,"size":96,"mtime":1},{"name":"a.txt","directory":false,"size":3,"mtime":1}],"next":2}"#
                : #"{"items":[{"name":"b.txt","directory":false,"size":4,"mtime":1}],"next":null}"#
        }
        let listing = try await service.listDirectory(at: "/var/mobile/")
        XCTAssertEqual(listing.path, "/var/mobile")
        XCTAssertEqual(listing.entries.map(\.name), ["Documents", "a.txt", "b.txt"])
        XCTAssertEqual(device.operationNames, ["files.list", "files.list"])

        device.setObject(Data("abc".utf8), for: "file:/var/mobile/a.txt")
        let destination = directory.appendingPathComponent("a.txt")
        let bytes = try await service.downloadFile(at: "/var/mobile/a.txt", to: destination, progress: nil)
        XCTAssertEqual(bytes, 3)
        XCTAssertEqual(try Data(contentsOf: destination), Data("abc".utf8))
        XCTAssertEqual(Array(device.operationNames.suffix(2)), ["files.open", "transfer.finish"])
    }

    func testFilesListSkipsControlCharacterNamesAndRejectsTraversal() async throws {
        let (service, _) = filesService { request in
            guard request.op == "files.list" else { return nil }
            return #"{"items":[{"name":"Icon\r","directory":false,"size":0,"mtime":1},{"name":"good.txt","directory":false,"size":5,"mtime":1}],"next":null}"#
        }
        let listing = try await service.listDirectory(at: "/var/mobile")
        XCTAssertEqual(listing.entries.map(\.name), ["good.txt"])

        let (badService, _) = filesService { request in
            guard request.op == "files.list" else { return nil }
            return #"{"items":[{"name":"..","directory":true,"size":0,"mtime":1}],"next":null}"#
        }
        do {
            _ = try await badService.listDirectory(at: "/var/mobile")
            XCTFail("Path traversal entry must still fail the page")
        } catch {}
    }

    func testUploadInsideTheUserAreaNeedsNoToken() async throws {
        let auth = StubDeviceOwnerAuthentication()
        let (service, device) = filesService(authentication: auth)
        let data = Data("notes".utf8)
        let result = try await service.uploadFile(from: try localFile(data), to: "/var/mobile/Documents/notes.txt", progress: nil)
        XCTAssertEqual(result.bytes, 5)
        XCTAssertEqual(device.committed["/var/mobile/Documents/notes.txt"], data)
        XCTAssertEqual(device.operationNames, ["files.upload.begin", "files.upload.commit"])
        XCTAssertNil(device.requests[0].args["token"])
        XCTAssertTrue(auth.reasons.isEmpty)
    }

    func testReplacingAFileAsksForATokenBoundToTheExactUpload() async throws {
        let auth = StubDeviceOwnerAuthentication()
        let (service, device) = filesService(authentication: auth)
        _ = try await service.uploadFile(from: try localFile(Data("v2".utf8)), to: "/var/mobile/a.txt", replacing: true, progress: nil)
        XCTAssertEqual(device.operationNames, ["confirmation.issue", "files.upload.begin", "files.upload.commit"])
        let issue = device.requests[0]
        XCTAssertEqual(issue.args["operation"] as? String, "files.upload.begin")
        let bound = try XCTUnwrap(issue.args["args"] as? [String: Any])
        XCTAssertEqual(bound["path"] as? String, "/var/mobile/a.txt")
        XCTAssertEqual((bound["size"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(bound["overwrite"] as? Bool, true)
        XCTAssertEqual(device.requests[1].args["token"] as? String, "tok-1")
        XCTAssertEqual(device.requests[1].args["overwrite"] as? Bool, true)
        XCTAssertTrue(auth.reasons.isEmpty, "Without terminal the device never writes outside /var/mobile")
    }

    func testWritesOutsideTheUserAreaWithoutTerminalAreExplainedBeforeSending() async throws {
        let (service, device) = filesService()
        for path in ["/etc/hosts", "/var/mobile", "/var/root/a", "/private/var/mobileX/a"] {
            do {
                _ = try await service.uploadFile(from: try localFile(Data("x".utf8)), to: path, progress: nil)
                XCTFail(path)
            } catch {
                XCTAssertEqual(error as? RemoteFilesError, .outsideUserArea, path)
            }
            do {
                try await service.deleteFile(at: path)
                XCTFail(path)
            } catch {
                XCTAssertEqual(error as? RemoteFilesError, .outsideUserArea, path)
            }
        }
        XCTAssertTrue(device.requests.isEmpty)
        XCTAssertTrue(RemoteFilesError.outsideUserArea.localizedDescription.contains("/var/mobile"))
    }

    func testTheDeviceVerdictOnALinkIsExplainedToo() async throws {
        let (service, device) = filesService()
        device.beginRefusals = ["outside_user_area"]
        do {
            _ = try await service.uploadFile(from: try localFile(Data("x".utf8)), to: "/var/mobile/link/a", progress: nil)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? RemoteFilesError, .outsideUserArea)
        }
    }

    func testTerminalHoldersConfirmTheirIdentityBeforeASystemToken() async throws {
        let auth = StubDeviceOwnerAuthentication()
        let (service, device) = filesService(scopes: RemoteRelayTestContext.allScopes, authentication: auth)
        _ = try await service.uploadFile(from: try localFile(Data("conf".utf8)), to: "/etc/rctl-example.conf", progress: nil)
        XCTAssertEqual(auth.reasons.count, 1)
        XCTAssertTrue(auth.reasons[0].contains("rctl-example.conf"))
        XCTAssertEqual(auth.requiredPasscode, [true], "Root-equivalent writes need a phone passcode")
        XCTAssertEqual(device.operationNames, ["confirmation.issue", "files.upload.begin", "files.upload.commit"])
        XCTAssertEqual(device.requests[1].args["token"] as? String, "tok-1")
        XCTAssertEqual(device.requests[1].args["overwrite"] as? Bool, false)

        try await service.deleteFile(at: "/var/mobile/Documents/old.txt")
        XCTAssertEqual(auth.reasons.count, 2, "With terminal every token for a write is confirmed on the phone")
        XCTAssertEqual(Array(device.operationNames.suffix(2)), ["confirmation.issue", "files.delete"])
    }

    func testACancelledOrFailedIdentityCheckSendsNothing() async throws {
        let cancelled = StubDeviceOwnerAuthentication(result: .cancelled)
        let (service, device) = filesService(scopes: RemoteRelayTestContext.allScopes, authentication: cancelled)
        do {
            _ = try await service.uploadFile(from: try localFile(Data("x".utf8)), to: "/etc/a", progress: nil)
            XCTFail()
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let failed = StubDeviceOwnerAuthentication(result: .failed("Face ID is locked."))
        let (other, otherDevice) = filesService(scopes: RemoteRelayTestContext.allScopes, authentication: failed)
        do {
            try await other.deleteFile(at: "/etc/a")
            XCTFail()
        } catch {
            XCTAssertEqual(error as? RemoteFilesError, .authentication("Face ID is locked."))
        }
        XCTAssertTrue(device.requests.isEmpty)
        XCTAssertTrue(otherDevice.requests.isEmpty)
    }

    func testALinkOutOfTheUserAreaAsksForIdentityThenRetriesWithAToken() async throws {
        let auth = StubDeviceOwnerAuthentication()
        let (service, device) = filesService(scopes: RemoteRelayTestContext.allScopes, authentication: auth)
        device.beginRefusals = ["confirmation_required"]
        _ = try await service.uploadFile(from: try localFile(Data("x".utf8)), to: "/var/mobile/link/a", progress: nil)
        XCTAssertEqual(device.operationNames, ["files.upload.begin", "confirmation.issue", "files.upload.begin", "files.upload.commit"])
        XCTAssertNil(device.requests[0].args["token"])
        XCTAssertEqual(device.requests[2].args["token"] as? String, "tok-1")
        XCTAssertEqual(auth.reasons.count, 1)
    }

    func testDeleteWithoutTerminalIsAConfirmedOperationWithoutAPrompt() async throws {
        let auth = StubDeviceOwnerAuthentication()
        let (service, device) = filesService(authentication: auth)
        try await service.deleteFile(at: "/var/mobile/Documents/old.txt")
        XCTAssertEqual(device.operationNames, ["confirmation.issue", "files.delete"])
        XCTAssertEqual(device.requests[1].args["path"] as? String, "/var/mobile/Documents/old.txt")
        XCTAssertEqual(device.requests[1].args["token"] as? String, "tok-1")
        XCTAssertTrue(auth.reasons.isEmpty)
    }

    func testFilesRefuseBeforeSendingWithoutTheScopeOrTheTransferChannel() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make()
        for context in [RemoteRelayTestContext.transferRelay(scopes: ["screen.view"]),
                        RemoteRelayTestContext.transferRelay(transferOpen: false),
                        RemoteRelayTestContext.transferRelay(showsCamera: true)] {
            let services = RemoteRelayTestContext.transferServices(operations, transfers, context: context)
            let service = RelayRemoteFilesService(services: services, operations: operations, transfers: transfers,
                                                  authentication: StubDeviceOwnerAuthentication())
            do {
                _ = try await service.listDirectory(at: "/")
                XCTFail()
            } catch {
                guard case .unavailable? = error as? RemoteFilesError else { return XCTFail("\(error)") }
            }
        }
        XCTAssertTrue(device.requests.isEmpty)
    }

    // MARK: Photos

    private nonisolated static func asset(_ id: String, _ name: String) -> String {
        #"{"id":"\#(id)","name":"\#(name)","path":"/var/mobile/Media/DCIM/100APPLE/\#(name)","type":"photo","size":10,"created":1}"#
    }

    func testPhotosBrowsePreviewOriginalMotionAndDelete() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make { request in
            guard request.op == "media.browse" else { return nil }
            return #"{"items":[\#(Self.asset("A1", "IMG_0001.HEIC"))],"total":1,"next":null}"#
        }
        let services = RemoteRelayTestContext.transferServices(operations, transfers)
        let photos = RelayRemotePhotosService(services: services, operations: operations, transfers: transfers)
        let page = try await photos.listMedia(filter: .photo, query: "", cursor: 0, limit: 60, refresh: false)
        XCTAssertEqual(page.items.map(\.id), ["A1"])
        XCTAssertEqual(device.requests[0].args["type"] as? String, "photo")

        device.setObject(Data("thumb".utf8), for: "thumb:A1")
        device.setObject(Data("preview".utf8), for: "preview:A1")
        device.setObject(Data("original".utf8), for: "original:A1")
        device.setObject(Data("motion".utf8), for: "file:/var/mobile/Media/DCIM/100APPLE/IMG_0001.MOV")
        let thumbnail = try await photos.thumbnailData(id: "A1")
        XCTAssertEqual(thumbnail, Data("thumb".utf8))
        let preview = try await photos.previewData(id: "A1")
        XCTAssertEqual(preview, Data("preview".utf8))
        let asset = try DeviceMediaAsset(id: "A1", name: "IMG_0001.HEIC", path: "/var/mobile/Media/DCIM/100APPLE/IMG_0001.HEIC",
                                         kind: .photo, size: 8, created: 1, isLivePhoto: true,
                                         motionPath: "/var/mobile/Media/DCIM/100APPLE/IMG_0001.MOV", motionName: "IMG_0001.MOV",
                                         motionSize: 6, isDeletable: true)
        let original = directory.appendingPathComponent("original")
        let originalBytes = try await photos.downloadOriginal(asset: asset, motionResource: false, to: original, maxBytes: 100, progress: nil)
        XCTAssertEqual(originalBytes, 8)
        let motion = directory.appendingPathComponent("motion")
        _ = try await photos.downloadOriginal(asset: asset, motionResource: true, to: motion, maxBytes: 100, progress: nil)
        XCTAssertEqual(try Data(contentsOf: motion), Data("motion".utf8))
        do {
            _ = try await photos.downloadOriginal(asset: asset, motionResource: false, to: original, maxBytes: 4, progress: nil)
            XCTFail("The caller's size bound applies")
        } catch {
            XCTAssertEqual(error as? LocalDeviceAPIError, .responseTooLarge)
        }
        try await photos.deleteAsset(id: "A1")
        let opens = device.requests.filter { $0.op != "transfer.finish" && $0.op != "transfer.cancel" }.map(\.op)
        XCTAssertEqual(opens, ["media.browse", "media.preview", "media.preview", "media.original", "files.open", "media.original",
                               "confirmation.issue", "media.delete"])
        XCTAssertEqual(device.requests.first { $0.op == "media.preview" }?.args["rendition"] as? String, "thumb")
        XCTAssertEqual(device.requests.last?.args["token"] as? String, "tok-1")
    }

    func testPhotosSearchMatchesNamesAcrossDevicePages() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make { request in
            guard request.op == "media.browse" else { return nil }
            switch (request.args["cursor"] as? NSNumber)?.intValue ?? 0 {
            case 0: return #"{"items":[\#(Self.asset("A1", "IMG_0001.HEIC")),\#(Self.asset("A2", "CLIP_0002.MOV"))],"total":4,"next":2}"#
            default: return #"{"items":[\#(Self.asset("A3", "IMG_0003.HEIC")),\#(Self.asset("A4", "clip_0004.MOV"))],"total":4,"next":null}"#
            }
        }
        let services = RemoteRelayTestContext.transferServices(operations, transfers)
        let photos = RelayRemotePhotosService(services: services, operations: operations, transfers: transfers)
        let first = try await photos.listMedia(filter: .all, query: "clip", cursor: 0, limit: 1, refresh: false)
        XCTAssertEqual(first.items.map(\.id), ["A2"])
        XCTAssertEqual(first.next, 2, "The next call continues after the last asset looked at")
        let second = try await photos.listMedia(filter: .all, query: "clip", cursor: first.next ?? 0, limit: 10, refresh: false)
        XCTAssertEqual(second.items.map(\.id), ["A4"])
        XCTAssertNil(second.next)
        XCTAssertEqual(second.total, 2)
        XCTAssertEqual(device.operationNames, ["media.browse", "media.browse"])
    }

    func testPhotosSearchUsesServerFilteringAndRefreshWhenSupported() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make { request in
            guard request.op == "media.browse" else { return nil }
            return #"{"items":[\#(Self.asset("A4", "clip_0004.MOV"))],"total":1,"next":null,"filtered":true}"#
        }
        let services = RemoteRelayTestContext.transferServices(operations, transfers)
        let photos = RelayRemotePhotosService(services: services, operations: operations, transfers: transfers)
        let page = try await photos.listMedia(filter: .video, query: "  clip  ", cursor: 0, limit: 60, refresh: true)
        XCTAssertEqual(page.items.map(\.id), ["A4"])
        XCTAssertEqual(page.total, 1)
        XCTAssertNil(page.next)
        XCTAssertEqual(device.operationNames, ["media.browse"])
        XCTAssertEqual(device.requests[0].args["q"] as? String, "clip")
        XCTAssertEqual(device.requests[0].args["refresh"] as? Bool, true)
    }

    // MARK: Camera, screenshot and recordings

    func testCameraStillAndRecordingExportTravelOnTheTransferChannel() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make()
        device.setObject(Data([0xFF, 0xD8, 0xFF, 0xD9]), for: "camera.snapshot:front")
        device.setObject(Data(repeating: 0x47, count: 188 * 4), for: "capture:camera")
        let camera = RelayRemoteCameraService(operations: operations, transfers: transfers)
        let still = try await camera.captureStill(position: .front)
        XCTAssertEqual(still, Data([0xFF, 0xD8, 0xFF, 0xD9]))
        let destination = directory.appendingPathComponent("camera.ts")
        let bytes = try await camera.downloadRecording(remotePath: "/ignored", to: destination, progress: nil)
        XCTAssertEqual(bytes, 188 * 4)
        XCTAssertEqual(device.requests.first { $0.op == "capture.download" }?.args["kind"] as? String, "camera")
        XCTAssertNil(device.requests.first { $0.op == "capture.download" }?.args["path"], "Never a device path")
    }

    func testScreenshotUsesScreenSnapshot() async throws {
        let (_, transfers, device) = RemoteFakeTransferDevice.make()
        device.setObject(Data("png".utf8), for: "screen.snapshot")
        let screenshot = RelayRemoteScreenshotService(transfers: transfers)
        let png = try await screenshot.captureFullResolutionPNG()
        XCTAssertEqual(png, Data("png".utf8))
        XCTAssertEqual(device.operationNames, ["screen.snapshot", "transfer.finish"])
    }

    func testMicrophoneRecordingIsSavedWithoutADevicePath() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make { request in
            switch request.op {
            case "audio.record.status": #"{"owned":true,"recording":false,"seconds":12,"bytes":96000}"#
            case "talk.route.get": #"{"mode":"speaker","session":false}"#
            default: #"{"device":true,"volume":0.5,"saved":0.5}"#
            }
        }
        var m4a = Data([0, 0, 0, 0x18])
        m4a.append(contentsOf: Array("ftypM4A ".utf8))
        m4a.append(contentsOf: [0, 0, 0, 0])
        m4a.append(contentsOf: Array("M4A isom".utf8))
        device.setObject(m4a, for: "capture:microphone")
        let services = RemoteRelayTestContext.transferServices(operations, transfers)
        let api = RelayRemoteAudioAPI(operations: operations, transfers: transfers)
        let status = try await api.recordingStatus()
        XCTAssertTrue(status.hasFile, "The relay exports this session's recording by ownership")
        XCTAssertNil(status.path)
        let controller = RemoteAudioController(services: services, api: api, hardware: FakeRemoteAudioHardware(), observesSystem: false)
        controller.setVisible(true)
        try await waitUntilTrue { controller.recording != nil }
        XCTAssertTrue(controller.availability(of: .microphoneRecordingExport).isAvailable)
        let files = TemporaryShareFiles(root: directory.appendingPathComponent("share"))
        let file = try await controller.exportRecording(into: files)
        XCTAssertEqual(try Data(contentsOf: file.url), m4a)
        XCTAssertEqual(device.requests.first { $0.op == "capture.download" }?.args["kind"] as? String, "microphone")
        controller.setVisible(false)
        controller.shutdown()
    }

    // MARK: System

    func testSystemDestructiveActionsAreConfirmedOperations() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make { request in
            request.op == "system.package_remove" ? #"{"ok":false,"output":"dpkg: dependency problems","truncated":true}"# : nil
        }
        let services = RemoteRelayTestContext.transferServices(operations, transfers)
        let system = RelayRemoteSystemService(services: services, operations: operations)
        let toggled = try await system.toggleTweak(path: "/Library/MobileSubstrate/DynamicLibraries/SpringGrid.dylib.disabled", enabled: true)
        XCTAssertEqual(toggled, DeviceTweakToggleResult(ok: true, enabled: true))
        let removal = try await system.removePackage(id: "com.example.tool")
        XCTAssertFalse(removal.ok)
        XCTAssertTrue(removal.output.hasPrefix("dpkg: dependency problems"))
        try await system.respring()
        XCTAssertEqual(device.operationNames, ["confirmation.issue", "system.tweak_toggle", "confirmation.issue",
                                               "system.package_remove", "confirmation.issue", "system.respring"])
        let toggle = device.requests[1]
        XCTAssertEqual(toggle.args["name"] as? String, "SpringGrid")
        XCTAssertEqual(toggle.args["enabled"] as? Bool, true)
        XCTAssertEqual(toggle.args["token"] as? String, "tok-1")
        let issued = try XCTUnwrap(device.requests[2].args["args"] as? [String: Any])
        XCTAssertEqual(issued["id"] as? String, "com.example.tool")
        XCTAssertNil(issued["token"])
    }

    func testTweakNamesTheDeviceWouldRefuseStayLocal() async throws {
        XCTAssertEqual(RelayRemoteSystemService.tweakName(fromPath: "/usr/lib/TweakInject/Foo-Bar_2.dylib"), "Foo-Bar_2")
        XCTAssertNil(RelayRemoteSystemService.tweakName(fromPath: "/usr/lib/TweakInject/Foo Bar.dylib"))
        XCTAssertNil(RelayRemoteSystemService.tweakName(fromPath: "/usr/lib/TweakInject/Foo.plist"))
        let (operations, transfers, device) = RemoteFakeTransferDevice.make()
        let system = RelayRemoteSystemService(services: RemoteRelayTestContext.transferServices(operations, transfers),
                                              operations: operations)
        do {
            _ = try await system.toggleTweak(path: "/Library/MobileSubstrate/DynamicLibraries/My Tweak.dylib", enabled: false)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? RemoteSystemError, .unsupportedTweakName("My Tweak.dylib"))
        }
        XCTAssertTrue(device.requests.isEmpty)
    }

    func testDestructiveActionsNeedTheScope() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make()
        let services = RemoteRelayTestContext.transferServices(
            operations, transfers, context: RemoteRelayTestContext.transferRelay(scopes: ["screen.view", "device.control"]))
        let system = RelayRemoteSystemService(services: services, operations: operations)
        do {
            try await system.respring()
            XCTFail()
        } catch {
            XCTAssertEqual(error as? RemoteSystemError, .unavailable(.missingScope("system.destructive")))
        }
        let console = RelayRemoteConsoleService(services: services, operations: operations)
        do {
            try await console.respring()
            XCTFail()
        } catch {
            XCTAssertEqual(error as? RemoteConsoleError, .unavailable(.missingScope("system.destructive")))
        }
        XCTAssertTrue(device.requests.isEmpty)
    }

    // MARK: Lifecycle

    func testEndingTheSessionCancelsRunningTransfers() async throws {
        let (operations, transfers, device) = RemoteFakeTransferDevice.make()
        _ = device
        let services = RemoteRelayTestContext.transferServices(operations, transfers)
        let service = RelayRemoteFilesService(services: services, operations: operations, transfers: transfers,
                                              authentication: StubDeviceOwnerAuthentication())
        // Nothing is stored for this path, so the open stays pending until the session ends.
        device.responder = { _ in nil }
        let destination = directory.appendingPathComponent("pending")
        let task = Task { try await service.downloadFile(at: "/var/mobile/pending", to: destination, progress: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        services.invalidate()
        do {
            _ = try await task.value
            XCTFail()
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private func waitUntilTrue(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
