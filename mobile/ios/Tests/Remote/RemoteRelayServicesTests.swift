import RctlClient
import RctlRealtime
import XCTest
@testable import Rctl

/// Each tool's relay implementation against an in-memory operations peer:
/// the operations and arguments it sends, how it maps replies, and that it
/// refuses before sending when the capability is unavailable.
@MainActor
final class RemoteRelayServicesTests: XCTestCase {
    // MARK: Factory

    func testFactoryPicksTheRouteFromTheSession() throws {
        let (client, _) = RemoteFakeOperationsPeer.makeClient()
        let relay = RemoteRelayTestContext.services(client)
        let factory = RemoteToolServiceFactory(services: relay)
        guard case .relay = factory.route else { return XCTFail("Expected the relay route") }
        XCTAssertTrue(factory.console() is RelayRemoteConsoleService)
        XCTAssertTrue(factory.system() is RelayRemoteSystemService)
        XCTAssertTrue(factory.clipboard() is RelayRemoteClipboardService)
        XCTAssertTrue(factory.quality() is RelayRemoteQualityService)
        XCTAssertTrue(factory.camera() is RelayRemoteCameraService)
        XCTAssertTrue(factory.audio() is RelayRemoteAudioAPI)
        XCTAssertTrue(factory.inputDevice() is RelayRemoteInputDeviceAPI)
        XCTAssertNil(factory.screenshot(), "Full-resolution screenshots need the transfer channel")

        let lan = RemoteDeviceServices(http: LocalDeviceHTTP(address: try LocalDeviceAddress("10.0.1.99:8080")),
                                       realtime: RctlRealtimeSession { _ in }, deviceName: "Lab iPad",
                                       featureContext: .disconnectedLocal)
        let lanFactory = RemoteToolServiceFactory(services: lan)
        XCTAssertTrue(lanFactory.console() is LiveRemoteConsoleService)
        XCTAssertTrue(lanFactory.clipboard() is LiveRemoteClipboardService)
        XCTAssertTrue(lanFactory.camera() is LiveRemoteCameraService)
        XCTAssertTrue(lanFactory.audio() is LiveRemoteAudioAPI)

        let none = RemoteDeviceServices(http: nil, realtime: RctlRealtimeSession { _ in }, deviceName: "Lab iPad",
                                        featureContext: RemoteRelayTestContext.relay())
        let noneFactory = RemoteToolServiceFactory(services: none)
        XCTAssertNil(noneFactory.clipboard())
        XCTAssertNil(noneFactory.audio())
        XCTAssertNil(noneFactory.camera())
    }

    // MARK: Console

    func testConsoleSplitsInformationFromActions() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            switch request.op {
            case "device.info": #"{"name":"Lab iPad","ios":"14.8","brightness":0.5}"#
            case "device.diagnostics": #"{"categories":[{"title":"Storage","fields":[{"label":"Data","value":"1 GB"}]}]}"#
            default: #"{"ok":true}"#
            }
        }
        let services = RemoteRelayTestContext.services(client, context: RemoteRelayTestContext.relay(scopes: ["screen.view"]))
        let console = RelayRemoteConsoleService(services: services, operations: client)
        let info = try await console.deviceInfo()
        XCTAssertEqual(info.name, "Lab iPad")
        let diagnostics = try await console.diagnostics()
        XCTAssertEqual(diagnostics.categories.first?.title, "Storage")
        do { try await console.launchApp(bundleID: "com.example.a"); XCTFail() } catch {
            XCTAssertEqual(error as? RemoteConsoleError, .unavailable(.missingScope("device.control")))
        }
        do { try await console.runScript(#"{"actions":[{"type":"wait"}]}"#); XCTFail() } catch {
            XCTAssertEqual(error as? RemoteConsoleError, .unavailable(.localNetworkOnly))
        }
        XCTAssertEqual(peer.operations, ["device.info", "device.diagnostics"])
    }

    func testConsoleActionsMapToOperations() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            request.op == "input.text" ? #"{"typed":2}"# : #"{"ok":true}"#
        }
        let console = RelayRemoteConsoleService(services: RemoteRelayTestContext.services(client), operations: client)
        try await console.typeText("hi")
        try await console.speak("Hello", pitch: 0.45, rate: 0.38)
        try await console.showBanner("Note", seconds: 4)
        try await console.flashScreen(times: 8, hexColor: "ff0000")
        try await console.setBrightness(0.3)
        do { try await console.typeText("\u{4F60}\u{597D}"); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceConsoleInputError, .unsupportedText)
        }
        XCTAssertEqual(peer.operations, ["input.text", "device.fx", "device.fx", "device.fx", "device.brightness"])
        XCTAssertEqual(peer.requests[1].args["effect"] as? String, "say")
        XCTAssertEqual(peer.requests[2].args["effect"] as? String, "banner")
    }

    // MARK: Clipboard and quality

    func testClipboardTruncationAndRelayLimit() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            request.op == "clipboard.read" ? #"{"text":"head","truncated":true,"bytes":90000}"# : #"{"ok":true}"#
        }
        let clipboard = RelayRemoteClipboardService(operations: client)
        let content = try await clipboard.fetchClipboardContent()
        XCTAssertEqual(content, RemoteClipboardContent(text: "head", truncated: true))
        XCTAssertEqual(clipboard.maximumSendBytes, 32_768)
        do { try await clipboard.sendClipboard(String(repeating: "a", count: 40_000)); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceClipboardError, .tooLarge(limitBytes: 32_768))
        }
        try await clipboard.sendClipboard("caf\u{e9}")
        XCTAssertEqual(peer.operations, ["clipboard.read", "clipboard.write"])
        XCTAssertEqual(peer.requests[1].args["text"] as? String, "caf\u{e9}")
    }

    func testClipboardViewModelUsesThePathLimitAndReportsTruncation() async throws {
        let (client, _) = RemoteFakeOperationsPeer.makeClient { request in
            request.op == "clipboard.read" ? #"{"text":"head","truncated":true,"bytes":90000}"# : #"{"ok":true}"#
        }
        let services = RemoteRelayTestContext.services(client)
        let vm = RemoteClipboardViewModel(services: services, clipboardService: RelayRemoteClipboardService(operations: client))
        XCTAssertEqual(vm.sendLimitBytes, 32_768)
        vm.draftText = String(repeating: "a", count: 40_000)
        XCTAssertTrue(vm.isOverLimit)
        vm.refresh()
        try await waitUntil { !vm.isLoading && vm.deviceText == "head" }
        XCTAssertTrue(vm.errorMessage?.contains("32 KB") == true)
    }

    func testQualityReadsTheEncoderAndReportsALocalViewer() async throws {
        let (client, _) = RemoteFakeOperationsPeer.makeClient { request in
            request.op == "screen.quality.get"
                ? #"{"scale":0.5,"fps":30,"bitrate":2500000,"stream_viewer_active":true}"#
                : "error:stream_viewer_active"
        }
        let service = RelayRemoteQualityService(operations: client)
        let reading = try await service.currentQuality()
        XCTAssertEqual(reading?.config.matchingPreset, .balanced)
        XCTAssertEqual(reading?.localViewerActive, true)

        let services = RemoteRelayTestContext.services(client)
        let vm = RemoteQualityViewModel(services: services, qualityService: service, initialPreset: nil,
                                        initialDiagnostics: RctlRealtimeDiagnostics())
        vm.loadCurrentQuality()
        try await waitUntil { vm.lockedByLocalViewer }
        XCTAssertEqual(vm.selectedPreset, .balanced)
        XCTAssertFalse(vm.canSelectPresets)
        let applied = await vm.selectPreset(.smooth)
        XCTAssertFalse(applied, "Presets wait for the local viewer")
    }

    // MARK: Orientation and paste

    func testInputDeviceOrientationAndPaste() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            switch request.op {
            case "device.orientation.get": #"{"supported":true,"locked":true,"orientation":3}"#
            case "device.orientation.set": #"{"supported":true,"locked":false,"orientation":0}"#
            default: #"{"ok":true}"#
            }
        }
        let api = RelayRemoteInputDeviceAPI(operations: client)
        let status = try await api.orientation()
        XCTAssertEqual(status, RemoteOrientationStatus(supported: true, choice: .landscapeLeft))
        try await api.setOrientation(.automatic)
        try await api.setClipboard("\u{1F44B} hello")
        XCTAssertEqual(peer.operations, ["device.orientation.get", "device.orientation.set", "clipboard.write"])
        XCTAssertEqual(peer.requests[1].args["orientation"] as? Int, 0)
    }

    // MARK: Audio

    func testAudioMapsListenRouteSpeakerAndRecording() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            switch request.op {
            case "audio.playback.start", "audio.microphone.start": #"{"listening":true,"capturing":true,"listeners":1}"#
            case "audio.playback.stop", "audio.microphone.stop": #"{"listening":false,"capturing":false,"listeners":0}"#
            case "talk.route.get": #"{"mode":"mic","session":false}"#
            case "talk.route.set": #"{"mode":"both","session":true}"#
            case "audio.output.get": #"{"device":true,"volume":0.5,"saved":0.5}"#
            case "audio.output.set": #"{"device":false,"volume":0.5,"saved":0.5}"#
            case "audio.record.status": #"{"owned":true,"recording":false,"seconds":12,"bytes":96000}"#
            case "audio.record.discard": #"{"ok":true}"#
            default: #"{"owned":true,"recording":true,"seconds":0,"bytes":0}"#
            }
        }
        let api = RelayRemoteAudioAPI(operations: client)
        try await api.setListen(true)
        try await api.setRoomMicrophone(true)
        let route = try await api.talkRoute()
        XCTAssertEqual(route, .microphone)
        let newRoute = try await api.setTalkRoute(.both)
        XCTAssertEqual(newRoute, .both)
        let speaker = try await api.deviceSpeaker()
        XCTAssertTrue(speaker)
        let muted = try await api.setDeviceSpeaker(false)
        XCTAssertFalse(muted)
        try await api.setRecording(true)
        let status = try await api.recordingStatus()
        XCTAssertEqual(status, RemoteMicRecordingStatus(recording: false, seconds: 12, bytes: 96_000, path: nil))
        XCTAssertTrue(status.hasArtifact)
        XCTAssertFalse(status.hasFile, "A relay recording has no device path to download from")
        try await api.discardRecording()
        do {
            _ = try await api.downloadRecording(path: "/var/mobile/a.m4a", to: URL(fileURLWithPath: "/dev/null"), progress: nil)
            XCTFail()
        } catch {}
        api.releaseCapture(listen: true, roomMicrophone: true)
        try await peer.waitForRequests(11)
        XCTAssertEqual(peer.operations, [
            "audio.playback.start", "audio.microphone.start", "talk.route.get", "talk.route.set", "audio.output.get",
            "audio.output.set", "audio.record.start", "audio.record.status", "audio.record.discard",
            "audio.playback.stop", "audio.microphone.stop",
        ])
    }

    func testAudioSheetOffersOnlyDeleteForARecordingItCannotSave() async throws {
        let (client, _) = RemoteFakeOperationsPeer.makeClient { request in
            switch request.op {
            case "audio.record.status": #"{"owned":true,"recording":false,"seconds":74,"bytes":592000}"#
            case "talk.route.get": #"{"mode":"speaker","session":false}"#
            default: #"{"device":true,"volume":0.5,"saved":0.5}"#
            }
        }
        let services = RemoteRelayTestContext.services(client)
        let controller = RemoteAudioController(services: services, api: RelayRemoteAudioAPI(operations: client),
                                               hardware: FakeRemoteAudioHardware(), observesSystem: false)
        controller.setVisible(true)
        try await waitUntil { controller.recording != nil && controller.talkRoute != nil && controller.deviceSpeaker != nil }
        let presentation = RemoteAudioPresentation(controller)
        XCTAssertEqual(presentation.recording.title, "Recording ready")
        XCTAssertEqual(presentation.recording.actions, [.delete])
        XCTAssertTrue(presentation.recording.detail.hasSuffix(RemoteAudioPresentation.unsavableRecordingSuffix))
        XCTAssertTrue(presentation.listen.isEnabled, "Listen works over the relay with audio.listen")
        XCTAssertTrue(presentation.routeEnabled)
        XCTAssertTrue(presentation.speaker.isOn)
        do {
            _ = try await controller.exportRecording(into: TemporaryShareFiles(
                root: FileManager.default.temporaryDirectory.appendingPathComponent("rctl-relay-audio-\(UUID().uuidString)")))
            XCTFail("A relay recording cannot be saved yet")
        } catch {}
        controller.setVisible(false)
        controller.shutdown()
    }

    // MARK: Camera

    func testCameraNeverStartsTheCameraAndHidesDevicePaths() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            switch request.op {
            case "camera.record.discard": #"{"ok":true}"#
            default:
                #"{"enabled":true,"state":"live","position":"front","record_path":"/tmp/c.ts","recording":false,"record_ms":8000,"record_bytes":90000,"controlled":true,"available":true,"recording_owned":true}"#
            }
        }
        let camera = RelayRemoteCameraService(operations: client)
        XCTAssertFalse(camera.startsLiveCapture)
        let switched = try await camera.setLive(enabled: true, position: .front, fps: 10, bitrate: 1_500_000)
        XCTAssertEqual(switched.position, .front)
        XCTAssertNil(switched.recordPath)
        XCTAssertFalse(switched.hasDownloadableRecording)
        do { _ = try await camera.setLive(enabled: false, position: .back, fps: 10, bitrate: 1_500_000); XCTFail() } catch {
            XCTAssertEqual(error as? RemoteCameraServiceError, .relayLiveIsMediaSwitch)
        }
        _ = try await camera.discardRecording()
        do { _ = try await camera.captureStill(position: .back); XCTFail() } catch {}
        XCTAssertEqual(peer.operations, ["camera.live.position", "camera.record.discard", "camera.live.status"])
        XCTAssertEqual(peer.requests[0].args["position"] as? String, "front")
    }

    func testCameraLiveToggleIsAMediaSwitchOverTheRelay() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { _ in
            #"{"enabled":false,"state":"off","position":"back","controlled":false,"available":true,"recording_owned":false}"#
        }
        let services = RemoteRelayTestContext.services(client)
        var selected: [ControllerMediaRole] = []
        let vm = RemoteCameraViewModel(services: services, cameraService: RelayRemoteCameraService(operations: client),
                                       leaseController: nil, currentMedia: .screen, photoSaver: DemoRemotePhotoLibrarySaver(),
                                       onSelectMedia: { selected.append($0) })
        XCTAssertTrue(vm.isLocalCameraControlAvailable)
        XCTAssertFalse(vm.controlsLiveCapture)
        // This device does not advertise the transfer feature.
        XCTAssertEqual(vm.recordingExportAvailability, .unavailable(.localNetworkOnly))
        XCTAssertEqual(vm.stillAvailability, .unavailable(.localNetworkOnly))
        vm.toggleLiveCamera()
        XCTAssertEqual(selected, [.camera])
        XCTAssertTrue(peer.requests.isEmpty, "Watching the camera is the media switch, not an operation")

        // The camera peer replaces the screen peer: control and its status go.
        vm.onAppear()
        try await waitUntil { vm.status != nil }
        services.updateFeatureContext(RemoteRelayTestContext.relay(showsCamera: true, operationsChannelOpen: false))
        XCTAssertEqual(vm.switchAvailability, .unavailable(.screenViewOnly))
        XCTAssertNil(vm.status)
        vm.cleanup()
    }

    func testCameraShowsAFinishedRelayRecordingWithoutExport() async throws {
        let (client, _) = RemoteFakeOperationsPeer.makeClient { _ in
            #"{"enabled":true,"state":"live","position":"back","recording":false,"record_ms":8000,"record_bytes":90000,"controlled":true,"available":true,"recording_owned":true}"#
        }
        let services = RemoteRelayTestContext.services(client)
        let vm = RemoteCameraViewModel(services: services, cameraService: RelayRemoteCameraService(operations: client),
                                       leaseController: nil, currentMedia: .screen, photoSaver: DemoRemotePhotoLibrarySaver(),
                                       onSelectMedia: { _ in })
        vm.onAppear()
        try await waitUntil { vm.status != nil }
        XCTAssertTrue(vm.hasFinishedRecording)
        let exported = await vm.prepareRecordingExport()
        XCTAssertNil(exported)
        vm.cleanup()
    }

    /// With controller identity the camera peer records: start and stop
    /// travel on that peer's operations channel. Export is capture.download
    /// on the screen peer's transfer channel, which this device does not
    /// advertise (RemoteCameraExportTests covers one that does), and an older
    /// relay offers no recording there.
    func testCameraRecordsOnTheCameraPeerWithControllerIdentity() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            let recording = request.op == "camera.record.start"
            return #"{"enabled":true,"state":"live","position":"back","recording":\#(recording),"record_ms":0,"record_bytes":0,"controlled":true,"available":true,"recording_owned":\#(recording)}"#
        }
        let services = RemoteRelayTestContext.services(client, context: RemoteRelayTestContext.relay(showsCamera: true, controllerIdentity: true))
        let vm = RemoteCameraViewModel(services: services, cameraService: RelayRemoteCameraService(operations: client),
                                       leaseController: nil, currentMedia: .camera, photoSaver: DemoRemotePhotoLibrarySaver(),
                                       onSelectMedia: { _ in })
        XCTAssertEqual(vm.recordingAvailability, .available)
        XCTAssertEqual(vm.recordingExportAvailability, .unavailable(.localNetworkOnly))
        vm.onAppear()
        try await waitUntil { vm.status != nil }
        vm.toggleRecording()
        try await waitUntil { vm.status?.recording == true }
        XCTAssertTrue(peer.operations.contains("camera.record.start"))
        services.updateFeatureContext(RemoteRelayTestContext.relay(showsCamera: true))
        XCTAssertEqual(vm.recordingAvailability, .unavailable(.relayLater))
        vm.cleanup()
    }

    // MARK: System

    func testSystemReadsInventoryAndRefusesDestructiveActions() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient { request in
            switch request.args["kind"] as? String {
            case "packages"?: #"{"items":[{"id":"com.example.tool","name":"Tool"}],"total":1,"next":null}"#
            case "tweaks"?: #"{"items":[],"total":0,"next":null}"#
            default: #"{"items":[],"total":0,"next":null}"#
            }
        }
        let system = RelayRemoteSystemService(services: RemoteRelayTestContext.services(client), operations: client)
        let packages = try await system.packages()
        XCTAssertEqual(packages.map(\.id), ["com.example.tool"])
        _ = try await system.tweaks()
        _ = try await system.dylibs()
        do { _ = try await system.removePackage(id: "com.example.tool"); XCTFail() } catch {
            XCTAssertEqual(error as? RemoteSystemError, .unavailable(.localNetworkOnly))
        }
        do { try await system.respring(); XCTFail() } catch {}
        XCTAssertEqual(peer.operations, ["system.inventory", "system.inventory", "system.inventory"])
    }

    func testUnavailableCapabilitySendsNothing() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient()
        let services = RemoteRelayTestContext.services(client, context: RemoteRelayTestContext.relay(showsCamera: true, operationsChannelOpen: false))
        let system = RelayRemoteSystemService(services: services, operations: client)
        do { _ = try await system.packages(); XCTFail() } catch {
            XCTAssertEqual(error as? RemoteSystemError, .unavailable(.screenViewOnly))
        }
        XCTAssertTrue(peer.requests.isEmpty)
    }

    // MARK: Helpers

    private func waitUntil(timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}
