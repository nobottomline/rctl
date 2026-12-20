import XCTest
@testable import Rctl

final class RemoteMacroRecorderTests: XCTestCase {
    func testRecordsTimingRelativeToStartAndFreezesWhilePaused() {
        var recorder = RemoteMacroRecorder()
        recorder.start(now: 100)
        XCTAssertEqual(recorder.record(.touch(phase: 0, finger: 0, x: 0.2, y: 0.3), now: 100.5), .recorded)
        recorder.pause(now: 101)
        XCTAssertEqual(recorder.record(.key(usage: 4, down: 2), now: 103), .ignored, "Nothing is recorded while paused")
        XCTAssertEqual(recorder.elapsed(now: 104), 1, "The clock stops while paused")
        recorder.resume(now: 105)
        XCTAssertEqual(recorder.record(.touch(phase: 2, finger: 0, x: 0.4, y: 0.3), now: 105.5), .recorded)
        let events = recorder.stop()
        XCTAssertEqual(events.map(\.time), [0.5, 1.5], "The paused gap does not appear in playback")
        XCTAssertFalse(recorder.isRecording)
    }

    func testStopReleasesInputsStillHeld() {
        var recorder = RemoteMacroRecorder()
        recorder.start(now: 0)
        _ = recorder.record(.touch(phase: 0, finger: 1, x: 0.1, y: 0.1), now: 0.1)
        _ = recorder.record(.touch(phase: 1, finger: 1, x: 0.2, y: 0.2), now: 0.2)
        _ = recorder.record(.key(usage: 0xe1, down: 1), now: 0.3)
        let events = recorder.stop()
        XCTAssertEqual(Array(events.suffix(2)).map(\.input), [.touch(phase: 2, finger: 1, x: 0.2, y: 0.2), .key(usage: 0xe1, down: 0)])
        XCTAssertEqual(events.last?.time, 0.3)
    }

    func testInvalidInputIsIgnoredAndBoundsStopRecording() {
        var recorder = RemoteMacroRecorder()
        recorder.start(now: 0)
        XCTAssertEqual(recorder.record(.touch(phase: 0, finger: 11, x: 0.5, y: 0.5), now: 0.1), .ignored)
        XCTAssertEqual(recorder.record(.touch(phase: 0, finger: 0, x: 1.5, y: 0.5), now: 0.1), .ignored)
        XCTAssertEqual(recorder.record(.key(usage: 4, down: 3), now: 0.1), .ignored)
        XCTAssertEqual(recorder.record(.key(usage: 4, down: 2), now: RemoteMacro.maximumDuration + 1), .full)
        var long = RemoteMacroRecorder()
        long.start(now: 0)
        var last: RemoteMacroRecorder.Outcome = .recorded
        for index in 0..<RemoteMacro.maximumEvents { last = long.record(.key(usage: 4, down: 2), now: Double(index) * 0.001) }
        XCTAssertEqual(last, .full, "The last allowed event reports the bound")
        XCTAssertEqual(long.events.count, RemoteMacro.maximumEvents)
    }
}

final class RemoteMacroTimelineTests: XCTestCase {
    private let tap = RemoteMacroEvent(time: 0, input: .key(usage: 4, down: 2))

    func testEventsPlayAtTheirRecordedTimes() {
        let events = [
            RemoteMacroEvent(time: 0, input: .touch(phase: 0, finger: 0, x: 0.2, y: 0.2)),
            RemoteMacroEvent(time: 0.05, input: .touch(phase: 2, finger: 0, x: 0.2, y: 0.2)),
            RemoteMacroEvent(time: 0.5, input: .key(usage: 5, down: 2)),
        ]
        var timeline = RemoteMacroTimeline(events: events, now: 10)
        XCTAssertEqual(timeline.advance(now: 10), [events[0].input])
        XCTAssertEqual(timeline.nextDeadline(now: 10), 10.05)
        XCTAssertEqual(timeline.advance(now: 10.02), [])
        XCTAssertEqual(timeline.advance(now: 10.06), [events[1].input])
        XCTAssertEqual(timeline.progress(now: 10.25), 0.5, accuracy: 0.001)
        XCTAssertEqual(timeline.advance(now: 10.5), [events[2].input])
        XCTAssertEqual(timeline.state, .finished)
        XCTAssertNil(timeline.nextDeadline(now: 10.5))
    }

    func testPauseWaitsForANeutralBoundaryAndResumesWithoutReplaying() {
        let events = [
            RemoteMacroEvent(time: 0, input: .touch(phase: 0, finger: 0, x: 0.2, y: 0.3)),
            RemoteMacroEvent(time: 0.04, input: .touch(phase: 2, finger: 0, x: 0.3, y: 0.3)),
            RemoteMacroEvent(time: 0.1, input: .key(usage: 4, down: 2)),
        ]
        var timeline = RemoteMacroTimeline(events: events, now: 0)
        _ = timeline.advance(now: 0)
        timeline.pause(now: 0.01)
        XCTAssertEqual(timeline.state, .pausing, "A finger is down: finish the gesture first")
        XCTAssertEqual(timeline.advance(now: 0.05), [events[1].input])
        XCTAssertEqual(timeline.advance(now: 0.06), [])
        XCTAssertEqual(timeline.state, .paused)
        XCTAssertEqual(timeline.advance(now: 5), [], "Nothing plays while paused")
        timeline.resume(now: 5)
        XCTAssertEqual(timeline.advance(now: 5.03), [], "The timeline shifted by the paused span")
        XCTAssertEqual(timeline.advance(now: 5.1), [events[2].input])
        XCTAssertEqual(timeline.state, .finished)
    }

    func testStopReleasesHeldInputsAndCancelsTheRest() {
        let events = [
            RemoteMacroEvent(time: 0, input: .key(usage: 225, down: 1)),
            RemoteMacroEvent(time: 1, input: .key(usage: 4, down: 2)),
        ]
        var timeline = RemoteMacroTimeline(events: events, now: 0)
        XCTAssertEqual(timeline.advance(now: 0), [.key(usage: 225, down: 1)])
        XCTAssertEqual(timeline.stop(), [.key(usage: 225, down: 0)])
        XCTAssertEqual(timeline.advance(now: 2), [], "Pending events are cancelled")
        XCTAssertEqual(timeline.stop(), [], "Released once")
    }

    func testEndOfPassReleasesAnythingStillHeld() {
        let events = [RemoteMacroEvent(time: 0, input: .touch(phase: 0, finger: 3, x: 0.5, y: 0.5))]
        var timeline = RemoteMacroTimeline(events: events, now: 0)
        XCTAssertEqual(timeline.advance(now: 0), [.touch(phase: 0, finger: 3, x: 0.5, y: 0.5), .touch(phase: 2, finger: 3, x: 0.5, y: 0.5)])
        XCTAssertEqual(timeline.state, .finished)
    }

    func testLoopRestartsAfterAGapOnlyWhenAskedTo() {
        var once = RemoteMacroTimeline(events: [tap], loops: false, now: 0)
        _ = once.advance(now: 0)
        XCTAssertEqual(once.state, .finished, "Loop is off by default")
        var looping = RemoteMacroTimeline(events: [tap], loops: true, now: 0)
        XCTAssertEqual(looping.advance(now: 0), [tap.input])
        XCTAssertEqual(looping.state, .playing)
        XCTAssertEqual(looping.nextDeadline(now: 0), RemoteMacroTimeline.loopGap)
        XCTAssertEqual(looping.advance(now: 0.1), [])
        XCTAssertEqual(looping.advance(now: RemoteMacroTimeline.loopGap), [tap.input])
        XCTAssertEqual(looping.completedLoops, 2)
        _ = looping.stop()
        XCTAssertEqual(looping.state, .finished)
    }

    func testEmptyTimelineIsFinished() {
        let timeline = RemoteMacroTimeline(events: [], now: 0)
        XCTAssertEqual(timeline.state, .finished)
        XCTAssertNil(timeline.nextDeadline(now: 0))
    }
}

final class RemoteMacroStoreTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "rctl.tests.macros.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    private func macro(_ name: String = "Invented", events: Int = 3) -> RemoteMacro {
        RemoteMacro(name: name, events: (0..<events).map {
            RemoteMacroEvent(time: Double($0) * 0.1, input: $0 % 2 == 0 ? .touch(phase: 0, finger: 0, x: 0.12345, y: 0.5) : .touch(phase: 2, finger: 0, x: 0.5, y: 0.5))
        })
    }

    func testSaveAndLoadRoundTrip() throws {
        let store = RemoteMacroStore(defaults: defaults)
        let saved = try store.save(macro(), into: [])
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].id, saved[0].id)
        XCTAssertEqual(loaded[0].name, "Invented")
        XCTAssertEqual(loaded[0].events.count, 3)
        XCTAssertEqual(loaded[0].events[1].time, 0.1, accuracy: 0.0005)
        if case let .touch(_, _, x, _) = loaded[0].events[0].input { XCTAssertEqual(x, 0.12345, accuracy: 0.0001) } else { XCTFail() }
    }

    func testCountIsBoundedAndReplacingKeepsTheSlot() throws {
        let store = RemoteMacroStore(defaults: defaults)
        var all: [RemoteMacro] = []
        for index in 0..<RemoteMacroStore.maximumSaved { all = try store.save(macro("M\(index)"), into: all) }
        XCTAssertThrowsError(try store.save(macro("extra"), into: all)) { XCTAssertEqual($0 as? RemoteMacroStore.SaveError, .tooMany) }
        let renamed = RemoteMacro(id: all[0].id, name: "Renamed", events: all[0].events)
        all = try store.save(renamed, into: all)
        XCTAssertEqual(all.count, RemoteMacroStore.maximumSaved)
        XCTAssertEqual(store.load().first?.name, "Renamed")
        all = store.delete(all[0].id, from: all)
        XCTAssertEqual(store.load().count, RemoteMacroStore.maximumSaved - 1)
    }

    func testCorruptOrInvalidDataIsDropped() {
        let store = RemoteMacroStore(defaults: defaults)
        defaults.set(Data("not json".utf8), forKey: RemoteMacroStore.defaultsKey)
        XCTAssertEqual(store.load(), [])
        let badTouch = "[{\"id\":\"\(UUID().uuidString)\",\"name\":\"x\",\"events\":[[0,0,0,0,2.5,0.5]]}]"
        defaults.set(Data(badTouch.utf8), forKey: RemoteMacroStore.defaultsKey)
        XCTAssertEqual(store.load(), [], "Coordinates outside 0…1 are rejected")
        let backwards = "[{\"id\":\"\(UUID().uuidString)\",\"name\":\"x\",\"events\":[[500,1,4,2],[100,1,4,2]]}]"
        defaults.set(Data(backwards.utf8), forKey: RemoteMacroStore.defaultsKey)
        XCTAssertEqual(store.load(), [], "Time never goes backwards")
        let unknownKind = "[{\"id\":\"\(UUID().uuidString)\",\"name\":\"x\",\"events\":[[0,7,4,2]]}]"
        defaults.set(Data(unknownKind.utf8), forKey: RemoteMacroStore.defaultsKey)
        XCTAssertEqual(store.load(), [])
        defaults.set(Data(repeating: 0x20, count: RemoteMacroStore.maximumBytes + 1), forKey: RemoteMacroStore.defaultsKey)
        XCTAssertEqual(store.load(), [], "Oversized data is not parsed")
    }

    func testInvalidMacroIsNotSaved() {
        let store = RemoteMacroStore(defaults: defaults)
        XCTAssertThrowsError(try store.save(RemoteMacro(name: "empty", events: []), into: []))
    }
}

final class RemoteInputGatingTests: XCTestCase {
    private func context(local: Bool, scopes: Set<String>? = nil, channels: [String] = ["control", "pointer", "pointer-motion"]) -> RemoteFeatureContext {
        RemoteFeatureContext(isLocal: local, scopes: local ? nil : scopes, deviceFeatures: ["screen.webrtc"],
                             channels: Dictionary(uniqueKeysWithValues: channels.map { ($0, .open) }), connected: true)
    }

    func testTrackpadAndMacrosWorkOnLANAndOnRelayWithDeviceControl() {
        for capability in [RemoteCapability.pointer, .macros, .keyboard] {
            XCTAssertEqual(context(local: true).availability(of: capability), .available)
            XCTAssertEqual(context(local: false, scopes: ["screen.view", "device.control"]).availability(of: capability), .available)
            XCTAssertEqual(context(local: false, scopes: ["screen.view"]).availability(of: capability), .unavailable(.missingScope("device.control")))
        }
        XCTAssertEqual(context(local: true, channels: ["control"]).availability(of: RemoteCapability.pointer), .unavailable(.notConnected),
                       "An older device without the pointer channel has no trackpad")
    }

    func testOrientationRequestsDeviceUpdateWithoutControllerOperations() {
        XCTAssertEqual(context(local: true).availability(of: .orientation), .available)
        XCTAssertEqual(context(local: false, scopes: ["screen.view", "device.control"]).availability(of: .orientation),
                       .unavailable(.deviceUpdateRequired("controller.operations_v1")))
    }

    func testPasteTextIsBounded() {
        XCTAssertEqual(RemotePasteText.validate(""), .empty)
        XCTAssertNil(RemotePasteText.validate("Grüße 👋"))
        XCTAssertEqual(RemotePasteText.validate(String(repeating: "é", count: RemotePasteText.maximumCharacters + 1)), .tooLong)
        XCTAssertEqual(RemotePasteText.validate(String(repeating: "👨‍👩‍👧‍👦", count: 100)), .tooLong, "Byte bound, not only characters")
        XCTAssertEqual(RemotePasteText.validate("a\u{0}b"), .tooLong)
    }

    func testOrientationRepliesAreValidated() throws {
        XCTAssertEqual(try RemoteOrientationStatus.parse(Data("{\"ok\":true,\"supported\":true,\"locked\":false,\"orientation\":3}".utf8)),
                       RemoteOrientationStatus(supported: true, choice: .automatic))
        XCTAssertEqual(try RemoteOrientationStatus.parse(Data("{\"ok\":true,\"supported\":true,\"locked\":true,\"orientation\":4}".utf8)),
                       RemoteOrientationStatus(supported: true, choice: .landscapeRight))
        XCTAssertThrowsError(try RemoteOrientationStatus.parse(Data("{\"orientation\":9,\"locked\":true}".utf8)))
        XCTAssertThrowsError(try RemoteOrientationStatus.parse(Data("{\"error\":\"orientation_control_unavailable\"}".utf8)))
        XCTAssertThrowsError(try RemoteOrientationStatus.parse(Data("[]".utf8)))
    }
}
