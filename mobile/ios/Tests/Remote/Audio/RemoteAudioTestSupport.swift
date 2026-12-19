import Foundation
import RctlRealtime
import XCTest
@testable import Rctl

/// Holds async work until a test releases it.
@MainActor
final class AudioTestGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

struct AudioTestFailure: Error, LocalizedError {
    var errorDescription: String? { "Test failure." }
}

@MainActor
final class FakeRemoteAudioAPI: RemoteAudioAPI {
    var calls: [String] = []
    var releases: [(listen: Bool, room: Bool)] = []
    var listenGate: AudioTestGate?
    var failListen = false
    var failRoom = false
    var route: RemoteTalkRoute = .speaker
    var failRoute = false
    var speaker = true
    var failSpeaker = false
    var status = RemoteMicRecordingStatus.idle
    var download: Data?
    var downloadGate: AudioTestGate?
    private(set) var downloadCancelled = false
    /// Appended to by the shared hardware fake, so order across both is visible.
    var log: AudioEventLog?

    func setListen(_ on: Bool) async throws {
        calls.append("listen=\(on)")
        log?.events.append("api.listen=\(on)")
        await listenGate?.wait()
        if failListen { throw LocalDeviceAPIError.http(status: 500, message: "audio capture failed") }
    }

    func setRoomMicrophone(_ on: Bool) async throws {
        calls.append("room=\(on)")
        if failRoom { throw RemoteAudioAPIError.unconfirmed }
    }

    func talkRoute() async throws -> RemoteTalkRoute {
        calls.append("route?")
        return route
    }

    func setTalkRoute(_ route: RemoteTalkRoute) async throws -> RemoteTalkRoute {
        calls.append("route=\(route.rawValue)")
        if failRoute { throw RemoteAudioAPIError.unconfirmed }
        self.route = route
        return route
    }

    func deviceSpeaker() async throws -> Bool {
        calls.append("speaker?")
        return speaker
    }

    func setDeviceSpeaker(_ on: Bool) async throws -> Bool {
        calls.append("speaker=\(on)")
        if failSpeaker { throw LocalDeviceAPIError.invalidResponse }
        speaker = on
        return on
    }

    func recordingStatus() async throws -> RemoteMicRecordingStatus {
        calls.append("record?")
        return status
    }

    func setRecording(_ on: Bool) async throws {
        calls.append("record=\(on)")
        status.recording = on
        if !on { status.bytes = 64_000; status.seconds = 8; status.path = "/var/mobile/rctl/mic-recording.m4a" }
    }

    func discardRecording() async throws {
        calls.append("discard")
        status = .idle
    }

    func downloadRecording(path: String?, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        calls.append("download \(path ?? "")")
        if let downloadGate {
            await downloadGate.wait()
            downloadCancelled = Task.isCancelled
            try Task.checkCancellation()
        }
        let data = download ?? Data()
        let handle = try FileHandle(forWritingTo: destination)
        handle.write(data)
        try handle.close()
        return Int64(data.count)
    }

    func releaseCapture(listen: Bool, roomMicrophone: Bool) {
        guard listen || roomMicrophone else { return }
        releases.append((listen, roomMicrophone))
    }
}

@MainActor
final class AudioEventLog {
    var events: [String] = []
}

@MainActor
final class FakeRemoteAudioHardware: RemoteAudioHardware {
    var onEvent: ((RemoteAudioHardwareEvent) -> Void)?
    var microphonePermission: RemoteMicrophonePermission = .granted
    var grantsPermission = true
    var permissionRequests = 0
    var failPlayback = false
    var failTalk = false
    var talkGate: AudioTestGate?
    var active = false
    var activations = 0
    var deactivations = 0
    var playing: Set<RctlAudioStream> = []
    var talking = false
    var resets = 0
    let log: AudioEventLog

    init(log: AudioEventLog = AudioEventLog()) {
        self.log = log
    }

    func activate() throws {
        activations += 1
        active = true
    }

    func deactivate() async {
        deactivations += 1
        active = false
    }

    func startPlayback(_ stream: RctlAudioStream) async throws {
        log.events.append("play.\(stream.rawValue)")
        if failPlayback { throw RctlAudioPipelineError.engineUnavailable }
        playing.insert(stream)
    }

    func stopPlayback(_ stream: RctlAudioStream) {
        playing.remove(stream)
    }

    func requestMicrophonePermission() async -> Bool {
        permissionRequests += 1
        microphonePermission = grantsPermission ? .granted : .denied
        return grantsPermission
    }

    func startTalk() async throws {
        await talkGate?.wait()
        if failTalk { throw RctlAudioPipelineError.microphoneUnavailable }
        talking = true
    }

    func stopTalk() {
        talking = false
    }

    func level(of source: RemoteAudioSource) -> Float { 0.5 }

    func reset() {
        resets += 1
        playing.removeAll()
        talking = false
        active = false
    }
}

enum AudioTestContext {
    static let open: RctlRealtimeChannelState = .open

    static let lan = RemoteFeatureContext(
        isLocal: true, scopes: nil,
        deviceFeatures: ["audio.playback", "audio.room_mic", "audio.virtual_mic"],
        channels: ["audio": open, "room-mic": open, "mic-in": open, "control": open],
        connected: true
    )

    static let relay = RemoteFeatureContext(
        isLocal: false, scopes: ["screen.view", "microphone.talk", "audio.listen"],
        deviceFeatures: ["audio.playback", "audio.room_mic", "audio.virtual_mic"],
        channels: ["audio": open, "room-mic": open, "mic-in": open],
        connected: true
    )
}

@MainActor
extension XCTestCase {
    /// Lets queued main-actor tasks run until `condition` holds (2 s at most).
    func waitForAudio(_ message: String = "condition", _ condition: () -> Bool,
                   file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for \(message)", file: file, line: line)
    }

    /// Lets every immediately runnable main-actor task finish.
    func settleAudio() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}
