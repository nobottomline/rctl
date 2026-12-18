import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

/// Lifecycle and gating of the stage input tools: nothing starts without
/// Control, and every end (Control lost, backgrounding, session end) stops
/// what runs and releases what is held.
@MainActor
final class RemoteInputControllerTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var control = true
    private var notices: [String] = []

    override func setUp() async throws {
        suite = "rctl.tests.input.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        control = true
        notices = []
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    private func demoServices(local: Bool = true) -> RemoteDeviceServices {
        let open: RctlRealtimeChannelState = .open
        let context = RemoteFeatureContext(
            isLocal: local, scopes: local ? nil : ["screen.view", "device.control"], deviceFeatures: ["screen.webrtc"],
            channels: ["control": open, "pointer": open, "pointer-motion": open, "state": open], connected: true
        )
        return RemoteDeviceServices(http: nil, realtime: RctlRealtimeSession { _ in }, deviceName: "Test device",
                                    featureContext: context, isDemo: true)
    }

    private func makeDemoController(local: Bool = true) -> RemoteInputController {
        let controller = RemoteInputController(services: demoServices(local: local), model: nil,
                                               demoControl: { [unowned self] in self.control },
                                               store: RemoteMacroStore(defaults: defaults))
        controller.onNotice = { [unowned self] message, _ in self.notices.append(message) }
        return controller
    }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 2) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private var isTrackpadActive: (RemoteInputController) -> Bool {
        { controller in
            if case let .trackpad(status) = controller.activity { return status.mode == .active }
            return false
        }
    }

    func testTrackpadNeedsControl() {
        let controller = makeDemoController()
        control = false
        controller.toggleTrackpad()
        XCTAssertFalse(controller.trackpadEnabled)
        XCTAssertEqual(notices, ["Select Control to use the trackpad."])
        XCTAssertEqual(controller.activity, .none)
    }

    func testTrackpadAcquiresThenStopsCleanly() {
        let controller = makeDemoController()
        controller.toggleTrackpad()
        XCTAssertTrue(controller.trackpadEnabled)
        XCTAssertFalse(controller.stageTouchesEnabled, "The trackpad owns the stage while on")
        spin { isTrackpadActive(controller) }
        XCTAssertTrue(isTrackpadActive(controller))
        controller.toggleTrackpad()
        XCTAssertFalse(controller.trackpadEnabled)
        XCTAssertEqual(controller.activity, .none)
        XCTAssertTrue(controller.stageTouchesEnabled)
    }

    func testTrackpadUnavailableWithoutPointerChannel() {
        let open: RctlRealtimeChannelState = .open
        let services = RemoteDeviceServices(
            http: nil, realtime: RctlRealtimeSession { _ in }, deviceName: "Test device",
            featureContext: RemoteFeatureContext(isLocal: false, scopes: ["screen.view", "device.control"], deviceFeatures: nil,
                                                 channels: ["control": open], connected: true),
            isDemo: true
        )
        let controller = RemoteInputController(services: services, model: nil, demoControl: { true },
                                               store: RemoteMacroStore(defaults: defaults))
        controller.onNotice = { [unowned self] message, _ in self.notices.append(message) }
        controller.toggleTrackpad()
        XCTAssertFalse(controller.trackpadEnabled)
        XCTAssertEqual(notices, [RemoteFeatureBlock.notConnected.message])
    }

    func testBackgroundingStopsEverything() {
        let controller = makeDemoController()
        controller.toggleTrackpad()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(controller.trackpadEnabled)
        controller.startRecording()
        XCTAssertTrue(controller.isRecording)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(controller.isRecording)
    }

    func testSessionEndInvalidatesAndRefusesNewWork() {
        let services = demoServices()
        let controller = RemoteInputController(services: services, model: nil, demoControl: { true },
                                               store: RemoteMacroStore(defaults: defaults))
        controller.toggleTrackpad()
        services.invalidate()
        XCTAssertFalse(controller.trackpadEnabled)
        XCTAssertFalse(controller.controlAllowed)
        controller.toggleTrackpad()
        XCTAssertFalse(controller.trackpadEnabled, "Nothing starts after the session ended")
    }

    func testRecordingCapturesStageInputAndKeepsTheResult() {
        let controller = makeDemoController()
        controller.startRecording()
        guard case .recording(_, false, 0) = controller.activity else { return XCTFail("Recording pill expected") }
        controller.recordDemo(.touch(phase: 0, finger: 0, x: 0.3, y: 0.4))
        controller.recordDemo(.touch(phase: 2, finger: 0, x: 0.3, y: 0.4))
        XCTAssertTrue(controller.keyPressed(usage: 0x04), "Physical keys are recorded too")
        controller.toggleRecordingPause()
        guard case .recording(_, true, 3) = controller.activity else { return XCTFail("Paused recording expected") }
        controller.stopRecording()
        XCTAssertEqual(controller.activity, .none)
        XCTAssertEqual(controller.recentRecording?.events.count, 3)
        XCTAssertNil(controller.save(controller.recentRecording!, name: "  Morning check  "))
        XCTAssertNil(controller.recentRecording, "Saving moves the recording to the saved list")
        XCTAssertEqual(controller.savedMacros.first?.name, "Morning check")
        XCTAssertEqual(RemoteMacroStore(defaults: defaults).load().count, 1)
    }

    func testPlaybackNeedsControlAndStopsWhenItIsLost() {
        let controller = makeDemoController()
        let macro = RemoteMacro(name: "Invented", events: [
            RemoteMacroEvent(time: 0, input: .key(usage: 4, down: 2)),
            RemoteMacroEvent(time: 0.3, input: .key(usage: 5, down: 2)),
        ])
        control = false
        controller.play(macro)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(notices.last, "Select Control to play a macro.")
        control = true
        controller.play(macro)
        XCTAssertTrue(controller.isPlaying)
        XCTAssertFalse(controller.stageTouchesEnabled, "Live touches cannot interleave with playback")
        guard case .playing("Invented", _, 0.3, false, false) = controller.activity else { return XCTFail("Playing pill expected") }
        control = false
        spin(until: { !controller.isPlaying }, timeout: 2)
        XCTAssertFalse(controller.isPlaying, "Playback stops when Control is lost")
        XCTAssertEqual(notices.last, "Playback stopped: Control ended.")
    }

    func testRecordingAndPlaybackTurnTheTrackpadOff() {
        let controller = makeDemoController()
        controller.toggleTrackpad()
        controller.startRecording()
        XCTAssertFalse(controller.trackpadEnabled)
        controller.toggleTrackpad()
        XCTAssertFalse(controller.trackpadEnabled, "No trackpad while recording")
        XCTAssertEqual(notices.last, "The trackpad is unavailable while a macro records or plays.")
    }

    func testControlEndedFromTheModelStopsRecordingAndReleasesKeys() throws {
        let appModel = makeIsolatedControllerAppModel()
        let model = RemoteSessionModel(appModel: appModel, target: .local(try LocalDeviceAddress("10.255.255.1")))
        defer { model.endSession() }
        let controller = RemoteInputController(services: model.services, model: model, demoControl: { [unowned self] in self.control },
                                               store: RemoteMacroStore(defaults: defaults))
        // Stand in for a connected peer with an open control channel.
        model.services.updateFeatureContext(RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: ["screen.webrtc"],
                                                                 channels: ["control": .open], connected: true))
        controller.startRecording()
        XCTAssertTrue(controller.isRecording)
        model.disconnect()
        XCTAssertFalse(controller.isRecording, "Control ending stops the recording")
        XCTAssertNil(model.onInputSent, "The recording hook is removed")
    }

    func testUnicodeTextIsPastedOnLANOnly() {
        let relay = RemoteInputController(services: demoServices(local: false), model: nil, demoControl: { true },
                                          store: RemoteMacroStore(defaults: defaults))
        XCTAssertFalse(relay.acceptsUnicodeText, "Relay has no device pasteboard route")
        let lan = makeDemoController(local: true)
        XCTAssertTrue(lan.acceptsUnicodeText)
        XCTAssertEqual(lan.sendText("plain") { _ in XCTFail("ASCII completes at once") }, .sent(characterCount: 5))
        var completed: RemoteTextInputResult?
        XCTAssertEqual(lan.sendText("Grüße") { completed = $0 }, .pending)
        XCTAssertEqual(lan.sendText("Ünïcode") { _ in }, .rejected(message: "Wait for the previous text to finish."),
                       "One paste at a time")
        spin { completed != nil }
        XCTAssertEqual(completed, .sent(characterCount: 5))
        control = false
        XCTAssertEqual(lan.sendText("Grüße") { _ in }, .rejected(message: "Control mode is required for keyboard input."))
    }
}
