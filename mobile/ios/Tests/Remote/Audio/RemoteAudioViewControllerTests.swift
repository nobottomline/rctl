import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RemoteAudioViewControllerTests: XCTestCase {
    private var services: RemoteDeviceServices?

    override func tearDown() async throws {
        services?.invalidate()
        services = nil
    }

    private func makeController(_ context: RemoteFeatureContext, api: FakeRemoteAudioAPI?) -> RemoteAudioController {
        let services = RemoteDeviceServices(http: nil, realtime: RctlRealtimeSession { _ in }, deviceName: "Test iPad",
                                            featureContext: context)
        self.services = services
        return RemoteAudioController.controller(for: services) {
            RemoteAudioController(services: services, api: api, hardware: FakeRemoteAudioHardware(), observesSystem: false)
        }
    }

    private func allSubviews(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + allSubviews(of: $0) }
    }

    func testNothingOverflowsSidewaysAtPhoneAndTabletWidths() {
        let controller = makeController(AudioTestContext.lan, api: FakeRemoteAudioAPI())
        let sheet = RemoteAudioViewController(controller: controller,
                                              shareFiles: TemporaryShareFiles(root: FileManager.default.temporaryDirectory
                                                  .appendingPathComponent("rctl-audio-ui-\(UUID().uuidString)")))
        for width in [320.0, 390.0, 768.0] {
            sheet.view.frame = CGRect(x: 0, y: 0, width: width, height: 900)
            sheet.view.setNeedsLayout()
            sheet.view.layoutIfNeeded()
            for view in allSubviews(of: sheet.view) where !view.isHidden && view.bounds.width > 0 {
                let frame = view.convert(view.bounds, to: sheet.view)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(type(of: view)) at \(width)")
                XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(type(of: view)) at \(width)")
            }
            XCTAssertGreaterThan(sheet.preferredContentSize.height, 400)
        }
    }

    func testClosingAudioCancelsExportAndRemovesThePartialFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-audio-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = TemporaryShareFiles(root: root)
        let api = FakeRemoteAudioAPI()
        let gate = AudioTestGate()
        api.downloadGate = gate
        api.status = RemoteMicRecordingStatus(recording: false, seconds: 8, bytes: 64_000,
                                              path: "/var/mobile/rctl/mic-recording.m4a")
        let controller = makeController(AudioTestContext.lan, api: api)
        let sheet = RemoteAudioViewController(controller: controller, shareFiles: files)
        sheet.loadViewIfNeeded()
        controller.setVisible(true)
        await waitForAudio("recording") { controller.recording?.hasFile == true }
        let row = try XCTUnwrap(allSubviews(of: sheet.view).compactMap { $0 as? RemoteAudioRecordingView }.first)
        row.onAction?(.save)
        await waitForAudio("download") { api.calls.contains { $0.hasPrefix("download ") } }
        sheet.cancelExport()
        gate.open()
        await waitForAudio("export released") { !controller.exportingRecording }
        XCTAssertTrue(api.downloadCancelled)
        XCTAssertEqual(files.outstandingCount, 0)
    }

    func testCancelledTalkPressNeverLatchesTheMicrophone() async {
        let controller = makeController(AudioTestContext.lan, api: FakeRemoteAudioAPI())
        let sheet = RemoteAudioViewController(controller: controller,
                                              shareFiles: TemporaryShareFiles(root: FileManager.default.temporaryDirectory
                                                  .appendingPathComponent("rctl-audio-ui-\(UUID().uuidString)")))
        sheet.loadViewIfNeeded()

        // A press that starts Talk, then a scroll or sheet drag takes the touch
        // within the tap threshold: Talk stops instead of latching on.
        sheet.talkPressBegan()
        await waitForAudio("talk on") { controller.talk == .on }
        sheet.talkPressCancelled()
        await waitForAudio("talk off") { controller.talk == .off }
        XCTAssertNotEqual(controller.talkMode, .latched)

        // Talk that was latched before the press keeps running.
        _ = await controller.startTalk(mode: .latched)
        XCTAssertEqual(controller.talk, .on)
        sheet.talkPressBegan()
        sheet.talkPressCancelled()
        XCTAssertEqual(controller.talk, .on)
        XCTAssertEqual(controller.talkMode, .latched)
        controller.stopTalk()
    }

    func testRelayPresentationExplainsLocalOnlyLanes() {
        let controller = makeController(AudioTestContext.relay, api: nil)
        let presentation = RemoteAudioPresentation(controller)
        XCTAssertEqual(presentation.listen.detail, "Local network only")
        XCTAssertFalse(presentation.listen.isEnabled)
        XCTAssertFalse(presentation.room.isEnabled)
        XCTAssertFalse(presentation.speaker.isEnabled)
        XCTAssertFalse(presentation.speaker.isOn, "an unknown speaker state is never shown as on")
        XCTAssertFalse(presentation.routeEnabled)
        XCTAssertFalse(presentation.recording.isEnabled)
        XCTAssertTrue(presentation.talkEnabled)
        XCTAssertEqual(presentation.talkPhase, .idle)
    }

    func testRecordingStatesKeepOneCardHeight() {
        let view = RemoteAudioRecordingView()
        view.reservedTexts = RemoteAudioPresentation.recordingTexts
        let states: [RemoteAudioRecordingView.Content] = [
            .init(title: "Record room audio", detail: RemoteAudioPresentation.idleRecordingDetail, glyph: .mic,
                  live: false, actions: [.record], busy: nil, isEnabled: true),
            .init(title: "Recording on the device", detail: "0:04 · 32 KB", glyph: .circleDot,
                  live: true, actions: [.stop], busy: nil, isEnabled: true),
            .init(title: "Recording ready", detail: "1:02:10 · 29.8 MB" + RemoteAudioPresentation.readyRecordingSuffix,
                  glyph: .fileAudio, live: false, actions: [.save, .delete], busy: nil, isEnabled: true),
            .init(title: "Recording ready", detail: "1:02:10 · 29.8 MB" + RemoteAudioPresentation.unsavableRecordingSuffix,
                  glyph: .fileAudio, live: false, actions: [.delete], busy: nil, isEnabled: true),
        ]
        let heights = states.map { state -> CGFloat in
            view.configure(state)
            return view.sizeThatFits(CGSize(width: 343, height: CGFloat.greatestFiniteMagnitude)).height
        }
        XCTAssertEqual(Set(heights).count, 1, "heights: \(heights)")
    }

    func testRecordingSummaryFormatsLongRecordings() {
        let short = RemoteMicRecordingStatus(recording: false, seconds: 74, bytes: 1_000, path: nil)
        let long = RemoteMicRecordingStatus(recording: false, seconds: 3_725, bytes: 1_000, path: nil)
        XCTAssertTrue(RemoteAudioPresentation.recordingSummary(short).hasPrefix("1:14 · "))
        XCTAssertTrue(RemoteAudioPresentation.recordingSummary(long).hasPrefix("1:02:05 · "))
    }
}
