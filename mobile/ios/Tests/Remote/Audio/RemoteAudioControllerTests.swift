import Combine
import RctlRealtime
import XCTest
@testable import Rctl

@MainActor
final class RemoteAudioControllerTests: XCTestCase {
    private var api: FakeRemoteAudioAPI!
    private var hardware: FakeRemoteAudioHardware!
    private var services: RemoteDeviceServices!
    private var notices: [String] = []
    private var noticeObservation: AnyCancellable?

    override func setUp() async throws {
        hardware = FakeRemoteAudioHardware()
        api = FakeRemoteAudioAPI()
        api.log = hardware.log
        notices = []
    }

    override func tearDown() async throws {
        services?.invalidate()
        services = nil
        noticeObservation = nil
    }

    private func makeController(_ context: RemoteFeatureContext = AudioTestContext.lan,
                                api: FakeRemoteAudioAPI?? = nil) -> RemoteAudioController {
        let services = RemoteDeviceServices(http: nil, realtime: RctlRealtimeSession { _ in }, deviceName: "Test iPad",
                                            featureContext: context)
        self.services = services
        let resolvedAPI: FakeRemoteAudioAPI? = api ?? self.api
        let controller = RemoteAudioController.controller(for: services) {
            RemoteAudioController(services: services, api: resolvedAPI, hardware: hardware, observesSystem: false)
        }
        noticeObservation = controller.stopNotices.sink { [weak self] in self?.notices.append($0) }
        return controller
    }

    private func startAll(_ controller: RemoteAudioController) async {
        controller.setListen(true)
        controller.setRoomMicrophone(true)
        let talk = await controller.startTalk(mode: .latched)
        XCTAssertEqual(talk, .started)
        await waitForAudio("lanes on") { controller.listen == .on && controller.roomMicrophone == .on }
        XCTAssertTrue(controller.isLive)
    }

    // MARK: Listen

    func testListenStartsLocalPlaybackBeforeAskingTheDevice() async {
        let controller = makeController()
        controller.setListen(true)
        XCTAssertEqual(controller.listen, .starting)
        await waitForAudio("listen on") { controller.listen == .on }
        XCTAssertEqual(hardware.log.events, ["play.audio", "api.listen=true"])
        XCTAssertTrue(hardware.active)
        XCTAssertEqual(hardware.playing, [.playback])
        XCTAssertNil(controller.message)
    }

    func testDeviceFailureRevertsListenAndReleasesCapture() async {
        api.failListen = true
        let controller = makeController()
        controller.setListen(true)
        await waitForAudio("listen reverted") { controller.listen == .off && controller.message != nil }
        XCTAssertTrue(hardware.playing.isEmpty, "local playback stops with the failed start")
        XCTAssertEqual(api.releases.count, 1, "the device may have started before failing; it is told to stop")
        XCTAssertTrue(api.releases[0].listen)
        XCTAssertTrue(controller.message?.contains("audio capture failed") == true)
        await waitForAudio("session deactivated") { !hardware.active }
    }

    func testLocalPlaybackFailureNeverAsksTheDevice() async {
        hardware.failPlayback = true
        let controller = makeController()
        controller.setListen(true)
        await waitForAudio("listen reverted") { controller.listen == .off && controller.message != nil }
        XCTAssertTrue(api.calls.isEmpty)
        XCTAssertTrue(api.releases.isEmpty)
    }

    func testStoppingWhileStartingWinsAndReleasesTheLateStart() async {
        let gate = AudioTestGate()
        api.listenGate = gate
        let controller = makeController()
        controller.setListen(true)
        await waitForAudio("device asked") { api.calls == ["listen=true"] }
        controller.setListen(false)
        XCTAssertEqual(controller.listen, .off)
        XCTAssertEqual(api.releases.count, 1)
        gate.open()
        await settleAudio()
        XCTAssertEqual(controller.listen, .off, "a late success must not turn Listen back on")
        XCTAssertEqual(api.releases.count, 2, "what started late is released again")
        XCTAssertTrue(hardware.playing.isEmpty)
    }

    func testRoomMicrophoneFailureReverts() async {
        api.failRoom = true
        let controller = makeController()
        controller.setRoomMicrophone(true)
        await waitForAudio("room reverted") { controller.roomMicrophone == .off && controller.message != nil }
        XCTAssertTrue(hardware.playing.isEmpty)
    }

    // MARK: Stopping

    func testBackgroundStopsEverythingAndReleasesDeviceCapture() async {
        let controller = makeController()
        await startAll(controller)
        controller.applicationDidEnterBackground()
        XCTAssertEqual(controller.listen, .off)
        XCTAssertEqual(controller.roomMicrophone, .off)
        XCTAssertEqual(controller.talk, .off)
        XCTAssertFalse(hardware.talking)
        XCTAssertTrue(hardware.playing.isEmpty)
        XCTAssertEqual(api.releases.last?.listen, true)
        XCTAssertEqual(api.releases.last?.room, true)
        XCTAssertEqual(notices, [RemoteAudioController.StopReason.background.notice!])
        await waitForAudio("session deactivated") { !hardware.active }
    }

    func testSessionInvalidationStopsEverythingWithoutANotice() async {
        let controller = makeController()
        await startAll(controller)
        services.invalidate()
        XCTAssertTrue(controller.isShutDown)
        XCTAssertFalse(controller.isLive)
        XCTAssertFalse(hardware.talking)
        XCTAssertTrue(hardware.playing.isEmpty)
        XCTAssertEqual(api.releases.last?.listen, true)
        XCTAssertTrue(notices.isEmpty)
        XCTAssertNil(RemoteAudioController.existingController(for: services))
        // Nothing starts after the session ended.
        controller.setListen(true)
        XCTAssertEqual(controller.listen, .off)
        let talk = await controller.startTalk(mode: .latched)
        XCTAssertEqual(talk, .unavailable)
    }

    func testInterruptionRouteLossAndMediaResetEachStopEverything() async {
        let controller = makeController()
        for (trigger, reason) in [
            ({ controller.audioInterruptionBegan() }, RemoteAudioController.StopReason.interruption),
            ({ controller.audioRouteLost() }, .routeLost),
            ({ controller.mediaServicesWereReset() }, .mediaReset),
        ] as [(() -> Void, RemoteAudioController.StopReason)] {
            notices = []
            await startAll(controller)
            trigger()
            XCTAssertFalse(controller.isLive, "\(reason)")
            XCTAssertFalse(hardware.talking)
            XCTAssertEqual(notices, [reason.notice!])
        }
        XCTAssertEqual(hardware.resets, 1)
    }

    func testClosedChannelStopsOnlyItsLane() async {
        let controller = makeController()
        await startAll(controller)
        var context = AudioTestContext.lan
        context.channels["mic-in"] = .closed
        services.updateFeatureContext(context)
        XCTAssertEqual(controller.talk, .off)
        XCTAssertFalse(hardware.talking)
        XCTAssertEqual(controller.listen, .on)
        XCTAssertEqual(notices, [RemoteAudioController.StopReason.connectionLost.notice!])

        context.connected = false
        context.channels = [:]
        services.updateFeatureContext(context)
        XCTAssertFalse(controller.isLive)
        XCTAssertEqual(api.releases.last?.listen, true)
        XCTAssertEqual(api.releases.last?.room, true)
    }

    func testPlaybackEngineFailureStopsListening() async {
        let controller = makeController()
        controller.setListen(true)
        await waitForAudio("listen on") { controller.listen == .on }
        hardware.onEvent?(.playbackFailed)
        XCTAssertEqual(controller.listen, .off)
        XCTAssertEqual(notices, [RemoteAudioController.StopReason.playbackFailed.notice!])
    }

    // MARK: Relay

    func testRelayOffersTalkOnly() async {
        let controller = makeController(AudioTestContext.relay, api: .some(nil))
        XCTAssertEqual(controller.availability(of: .listen), .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertEqual(controller.availability(of: .roomMicrophone), .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertEqual(controller.availability(of: .talkRoute), .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertEqual(controller.availability(of: .deviceSpeaker), .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertEqual(controller.availability(of: .microphoneRecording), .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        controller.setListen(true)
        XCTAssertEqual(controller.listen, .off)
        XCTAssertEqual(controller.message, RemoteFeatureBlock.deviceUpdateRequired("controller.operations_v1").message)
        XCTAssertTrue(hardware.playing.isEmpty)

        let result = await controller.startTalk(mode: .latched)
        XCTAssertEqual(result, .started)
        XCTAssertEqual(controller.talk, .on)
        XCTAssertTrue(hardware.talking)
    }

    func testRelayWithoutTalkScopeRefusesTalk() async {
        var context = AudioTestContext.relay
        context.scopes = ["screen.view"]
        let controller = makeController(context, api: .some(nil))
        let result = await controller.startTalk(mode: .hold)
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(controller.talk, .off)
        XCTAssertEqual(hardware.activations, 0)
    }

    // MARK: Talk

    func testHoldReleasedBeforeTheMicrophoneOpensLeavesTalkOff() async {
        let gate = AudioTestGate()
        hardware.talkGate = gate
        let controller = makeController()
        let start = Task { await controller.startTalk(mode: .hold) }
        await waitForAudio("talk starting") { controller.talk == .starting }
        controller.stopTalk()
        gate.open()
        let result = await start.value
        XCTAssertEqual(result, .superseded)
        XCTAssertEqual(controller.talk, .off)
        XCTAssertFalse(hardware.talking)
        await waitForAudio("session deactivated") { !hardware.active }
    }

    func testTapLatchesTalk() async {
        let controller = makeController()
        _ = await controller.startTalk(mode: .hold)
        controller.latchTalk()
        XCTAssertEqual(controller.talkMode, .latched)
        XCTAssertEqual(controller.talk, .on)
    }

    func testFirstHoldOnlyAsksForPermission() async {
        hardware.microphonePermission = .undetermined
        let controller = makeController()
        let result = await controller.startTalk(mode: .hold)
        XCTAssertEqual(result, .permissionGranted)
        XCTAssertEqual(hardware.permissionRequests, 1)
        XCTAssertEqual(controller.talk, .off, "the prompt interrupted the hold; nothing is sent")
    }

    func testFirstTapStartsAfterPermission() async {
        hardware.microphonePermission = .undetermined
        let controller = makeController()
        let result = await controller.startTalk(mode: .latched)
        XCTAssertEqual(result, .started)
        XCTAssertEqual(controller.talk, .on)
    }

    func testDeniedPermissionNeverOpensTheMicrophone() async {
        hardware.microphonePermission = .denied
        let controller = makeController()
        let result = await controller.startTalk(mode: .latched)
        XCTAssertEqual(result, .permissionDenied)
        XCTAssertEqual(hardware.activations, 0)
        XCTAssertFalse(hardware.talking)
    }

    func testMicrophoneFailureRevertsTalk() async {
        hardware.failTalk = true
        let controller = makeController()
        let result = await controller.startTalk(mode: .latched)
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(controller.talk, .off)
        XCTAssertNotNil(controller.message)
    }

    func testTalkRouteFailureShowsTheDeviceRoute() async {
        api.route = .both
        api.failRoute = true
        let controller = makeController()
        controller.setVisible(true)
        await waitForAudio("route read") { controller.talkRoute == .both }
        controller.setTalkRoute(.microphone)
        XCTAssertTrue(controller.talkRouteBusy)
        await waitForAudio("route settled") { !controller.talkRouteBusy }
        XCTAssertEqual(controller.talkRoute, .both)
        XCTAssertNotNil(controller.message)
    }

    func testDeviceSpeakerFollowsTheConfirmedState() async {
        let controller = makeController()
        controller.setVisible(true)
        await waitForAudio("speaker read") { controller.deviceSpeaker == true }
        controller.setDeviceSpeaker(false)
        await waitForAudio("speaker settled") { !controller.deviceSpeakerBusy }
        XCTAssertEqual(controller.deviceSpeaker, false)
        api.failSpeaker = true
        controller.setDeviceSpeaker(true)
        await waitForAudio("speaker settled") { !controller.deviceSpeakerBusy }
        XCTAssertEqual(controller.deviceSpeaker, false, "a refused change shows the device's state")
    }

    // MARK: Recording

    func testRecordingStatusIsPolledOnlyWhileVisibleAndRecording() async {
        api.status = RemoteMicRecordingStatus(recording: true, seconds: 3, bytes: 24_000, path: "/var/mobile/rctl/mic-recording.m4a")
        let controller = makeController()
        XCTAssertFalse(controller.isPolling)
        controller.setVisible(true)
        await waitForAudio("polling") { controller.isPolling }
        controller.setVisible(false)
        XCTAssertFalse(controller.isPolling)
        controller.setVisible(true)
        await waitForAudio("polling") { controller.isPolling }
        controller.applicationDidEnterBackground()
        XCTAssertFalse(controller.isPolling)
        controller.applicationWillEnterForeground()
        await waitForAudio("polling") { controller.isPolling }
        services.invalidate()
        XCTAssertFalse(controller.isPolling)
    }

    func testStoppingARecordingStopsPolling() async {
        api.status = RemoteMicRecordingStatus(recording: true, seconds: 3, bytes: 24_000, path: "/var/mobile/rctl/mic-recording.m4a")
        let controller = makeController()
        controller.setVisible(true)
        await waitForAudio("polling") { controller.isPolling }
        controller.stopRecording()
        await waitForAudio("stopped") { controller.recording?.recording == false && !controller.recordingBusy }
        XCTAssertFalse(controller.isPolling)
        XCTAssertEqual(controller.recording?.hasFile, true)
    }

    func testExportKeepsOnlyARealAudioFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-audio-tests-\(UUID().uuidString)")
        let files = TemporaryShareFiles(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        api.status = RemoteMicRecordingStatus(recording: false, seconds: 8, bytes: 64_000, path: "/var/mobile/rctl/mic-recording.m4a")
        let controller = makeController()
        controller.setVisible(true)
        await waitForAudio("status") { controller.recording?.hasFile == true }

        api.download = Data("<html>not audio</html>".utf8)
        do {
            _ = try await controller.exportRecording(into: files)
            XCTFail("an HTML body is not a recording")
        } catch {
            XCTAssertEqual(error as? RemoteAudioAPIError, .invalidRecording)
        }
        XCTAssertEqual(files.outstandingCount, 0, "a rejected download leaves no file behind")

        var m4a = Data([0, 0, 0, 0x18])
        m4a.append(Data("ftypM4A ".utf8))
        m4a.append(Data(repeating: 0, count: 16))
        api.download = m4a
        let file = try await controller.exportRecording(into: files)
        XCTAssertEqual(try Data(contentsOf: file.url), m4a)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        files.remove(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }
}

@MainActor
final class RemoteAudioParsingTests: XCTestCase {
    func testRecordingStatusParsesTheDeviceShape() {
        let data = Data(#"{"recording":true,"seconds":12,"bytes":96000,"path":"/var/mobile/rctl/mic-recording.m4a"}"#.utf8)
        XCTAssertEqual(RemoteMicRecordingStatus.parse(data),
                       RemoteMicRecordingStatus(recording: true, seconds: 12, bytes: 96_000,
                                                path: "/var/mobile/rctl/mic-recording.m4a"))
    }

    func testMalformedRecordingStatusIsRejected() {
        for body in [
            "", "[]", "{}", #"{"recording":"yes"}"#, #"{"recording":true,"seconds":-1}"#,
            #"{"recording":false,"bytes":99999999999999}"#, "not json",
        ] {
            XCTAssertNil(RemoteMicRecordingStatus.parse(Data(body.utf8)), body)
        }
        XCTAssertNil(RemoteMicRecordingStatus.parse(Data(repeating: 0x20, count: 8_000)))
    }

    func testRecordingPathIsDataNotALocalPath() {
        XCTAssertEqual(RemoteMicRecordingStatus.validatedPath("/var/mobile/rctl/mic-recording.m4a"),
                       "/var/mobile/rctl/mic-recording.m4a")
        for path in [
            "var/mobile/rec.m4a", "/var/mobile/../etc/passwd.m4a", "/var/mobile/rec.wav", "/var//rec.m4a",
            "/var/mobile/./rec.m4a", "/var/mobile/re c.m4a", "/var/mobile/rec\n.m4a", "/var/mobile/r\\ec.m4a",
            "/var/mobile/réc.m4a", "/" + String(repeating: "a", count: 1_100) + ".m4a", "/.m4a/",
        ] {
            XCTAssertNil(RemoteMicRecordingStatus.validatedPath(path), path)
        }
        let status = RemoteMicRecordingStatus.parse(Data(#"{"recording":false,"seconds":1,"bytes":10,"path":"/tmp/../x.m4a"}"#.utf8))
        XCTAssertNotNil(status)
        XCTAssertNil(status?.path)
        XCTAssertEqual(status?.hasFile, false, "an invalid path is never downloadable")
    }

    func testMPEG4SniffingNeedsAnFtypBox() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-sniff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("0000ftypM4A ".utf8).write(to: url)
        XCTAssertTrue(RemoteAudioController.looksLikeMPEG4(url))
        try Data("0000moovM4A ".utf8).write(to: url)
        XCTAssertFalse(RemoteAudioController.looksLikeMPEG4(url))
        try Data("ftyp".utf8).write(to: url)
        XCTAssertFalse(RemoteAudioController.looksLikeMPEG4(url))
    }
}
