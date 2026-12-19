#if DEBUG
import Foundation

/// In-memory device for the debug demo (`--rctl-remote-demo`). Requests take
/// a moment like the real device; the recording grows while it runs.
@MainActor
final class DemoRemoteAudioAPI: RemoteAudioAPI {
    private var listen = false
    private var roomMicrophone = false
    private var route: RemoteTalkRoute = .speaker
    private var speaker = true
    private var recordingStartedAt: Date?
    private var recordedSeconds = 0
    private var hasRecording = false
    private static let path = "/var/mobile/rctl/mic-recording.m4a"

    init() {
        // A finished recording already waits, so the export controls show.
        if DebugLaunch.argument("rctl-remote-audio") == "recording" {
            recordingStartedAt = Date().addingTimeInterval(-42)
        } else {
            recordedSeconds = 74
            hasRecording = true
        }
    }

    private func pause(_ milliseconds: UInt64 = 300) async {
        try? await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    }

    func setListen(_ on: Bool) async throws {
        await pause(on ? 600 : 150)
        listen = on
    }

    func setRoomMicrophone(_ on: Bool) async throws {
        await pause()
        roomMicrophone = on
    }

    func talkRoute() async throws -> RemoteTalkRoute {
        await pause(120)
        return route
    }

    func setTalkRoute(_ route: RemoteTalkRoute) async throws -> RemoteTalkRoute {
        await pause()
        self.route = route
        return route
    }

    func deviceSpeaker() async throws -> Bool {
        await pause(120)
        return speaker
    }

    func setDeviceSpeaker(_ on: Bool) async throws -> Bool {
        await pause()
        speaker = on
        return on
    }

    private var currentSeconds: Int {
        guard let recordingStartedAt else { return recordedSeconds }
        return recordedSeconds + Int(Date().timeIntervalSince(recordingStartedAt))
    }

    func recordingStatus() async throws -> RemoteMicRecordingStatus {
        await pause(80)
        let seconds = currentSeconds
        // AAC at about 64 kbit/s.
        let bytes = Int64(seconds) * 8_000
        let exists = hasRecording || recordingStartedAt != nil
        return RemoteMicRecordingStatus(recording: recordingStartedAt != nil, seconds: exists ? seconds : 0,
                                        bytes: exists ? bytes : 0, path: Self.path)
    }

    func setRecording(_ on: Bool) async throws {
        await pause()
        if on, recordingStartedAt == nil {
            recordedSeconds = 0
            recordingStartedAt = Date()
        } else if !on, recordingStartedAt != nil {
            recordedSeconds = currentSeconds
            recordingStartedAt = nil
            hasRecording = true
        }
    }

    func discardRecording() async throws {
        await pause()
        recordingStartedAt = nil
        recordedSeconds = 0
        hasRecording = false
    }

    func downloadRecording(path: String?, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        await pause(700)
        // A minimal ISO media header; enough for the share sheet in the demo.
        var data = Data([0, 0, 0, 0x18])
        data.append(contentsOf: Array("ftypM4A ".utf8))
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(contentsOf: Array("M4A isom".utf8))
        // Written into the owner-only file the caller created.
        let handle = try FileHandle(forWritingTo: destination)
        handle.write(data)
        try handle.close()
        progress?(Int64(data.count), Int64(data.count))
        return Int64(data.count)
    }

    func releaseCapture(listen: Bool, roomMicrophone: Bool) {
        if listen { self.listen = false }
        if roomMicrophone { self.roomMicrophone = false }
    }
}
#endif
