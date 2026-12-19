import Foundation
import RctlRealtime
import UIKit

/// Where Talk audio plays on the device (`/v1/talk_route`).
enum RemoteTalkRoute: String, CaseIterable, Sendable {
    /// The iPad speaker.
    case speaker
    /// The foreground app's microphone input (virtual microphone).
    case microphone = "mic"
    case both

    var title: String {
        switch self {
        case .speaker: "Speaker"
        case .microphone: "App mic"
        case .both: "Both"
        }
    }

    var detail: String {
        switch self {
        case .speaker: "Your voice plays from the device speaker."
        case .microphone: "Your voice replaces the device microphone in the app that is using it."
        case .both: "Your voice plays from the speaker and goes to the app using the microphone."
        }
    }
}

/// Device-side microphone recording (`/v1/mic_record`). The file lives on the
/// device and keeps growing after this app leaves; the app only reads status
/// and downloads the finished file.
struct RemoteMicRecordingStatus: Equatable, Sendable {
    var recording: Bool
    var seconds: Int
    var bytes: Int64
    /// The device path of the recording, validated as data (never a local path).
    var path: String?
    /// The relay exports the session's own recording without a path.
    var exportableWithoutPath = false

    static let idle = RemoteMicRecordingStatus(recording: false, seconds: 0, bytes: 0, path: nil)

    /// A finished recording that can be downloaded: by its device path (LAN)
    /// or as this session's recording (relay).
    var hasFile: Bool { !recording && bytes > 0 && (path != nil || exportableWithoutPath) }
    /// A finished recording exists on the device, downloadable or not.
    var hasArtifact: Bool { !recording && bytes > 0 }

    /// Status from the device's JSON, or nil when it is not the expected shape.
    static func parse(_ data: Data) -> RemoteMicRecordingStatus? {
        guard data.count <= 4_096,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let recording = object["recording"] as? Bool else { return nil }
        let seconds = (object["seconds"] as? NSNumber)?.intValue ?? 0
        let bytes = (object["bytes"] as? NSNumber)?.int64Value ?? 0
        guard (0...(7 * 24 * 3_600)).contains(seconds), (0...Self.maximumBytes).contains(bytes) else { return nil }
        let path = (object["path"] as? String).flatMap(validatedPath)
        return RemoteMicRecordingStatus(recording: recording, seconds: seconds, bytes: bytes, path: path)
    }

    /// Recordings larger than this are refused for download (days of AAC).
    static let maximumBytes: Int64 = 1 << 30

    /// An absolute device path to an `.m4a` file without traversal, control
    /// characters or empty components. Anything else is not downloaded.
    static func validatedPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 1_024, path.lowercased().hasSuffix(".m4a"),
              path.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F && $0 != "\\" }) else {
            return nil
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return path
    }
}

/// The device calls behind the Audio tool. LAN sessions use
/// `LiveRemoteAudioAPI`, relay sessions `RelayRemoteAudioAPI`; the debug
/// demo and tests use fakes. `RemoteToolServiceFactory` picks one.
@MainActor
protocol RemoteAudioAPI: AnyObject {
    /// Starts or stops playback capture in `mediaserverd`. Throws unless the
    /// device confirms the requested state.
    func setListen(_ on: Bool) async throws
    func setRoomMicrophone(_ on: Bool) async throws
    func talkRoute() async throws -> RemoteTalkRoute
    func setTalkRoute(_ route: RemoteTalkRoute) async throws -> RemoteTalkRoute
    /// Whether the iPad's own speaker plays audio.
    func deviceSpeaker() async throws -> Bool
    func setDeviceSpeaker(_ on: Bool) async throws -> Bool
    func recordingStatus() async throws -> RemoteMicRecordingStatus
    func setRecording(_ on: Bool) async throws
    func discardRecording() async throws
    /// Streams the recording into `destination`. Returns its size. LAN
    /// downloads the device file at `path`; the relay needs none.
    func downloadRecording(path: String?, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64
    /// Fire-and-forget stop of device capture that must finish even while
    /// the session closes or the app moves to the background.
    func releaseCapture(listen: Bool, roomMicrophone: Bool)
}

enum RemoteAudioAPIError: LocalizedError, Equatable {
    case unconfirmed
    case invalidRecording

    var errorDescription: String? {
        switch self {
        case .unconfirmed: "The device did not confirm the change."
        case .invalidRecording: "The recording on the device is not a readable audio file."
        }
    }
}

/// `/v1/audio_capture`, `/v1/mic_capture`, `/v1/talk_route`, `/v1/audio_output`
/// and `/v1/mic_record` over the trusted-LAN client. Every response is
/// decoded strictly; a reply that does not confirm the requested state is an
/// error, so the UI reverts instead of claiming a state the device lacks.
@MainActor
final class LiveRemoteAudioAPI: RemoteAudioAPI {
    private let http: LocalDeviceHTTP
    private static let replyLimit = 16 * 1_024

    init(http: LocalDeviceHTTP) {
        self.http = http
    }

    private struct CaptureReply: Decodable, Sendable {
        let ok: Bool?
        let desired: Bool?
    }

    private struct OkReply: Decodable, Sendable {
        let ok: Bool?
    }

    private struct RouteReply: Decodable, Sendable {
        let mode: String?
    }

    private struct OutputReply: Decodable, Sendable {
        let device: Bool?
    }

    private func request(_ path: String, _ query: [(String, String)] = []) -> LocalDeviceRequest {
        LocalDeviceRequest(.get, path, query: query, responseLimit: Self.replyLimit, timeout: 12)
    }

    func setListen(_ on: Bool) async throws {
        // Enabling restarts mediaserverd on the device, which takes a moment.
        var request = request("/v1/audio_capture", [("on", on ? "1" : "0")])
        request.timeout = 20
        let reply = try await http.json(CaptureReply.self, request)
        guard reply.ok == true, reply.desired == on else { throw RemoteAudioAPIError.unconfirmed }
    }

    func setRoomMicrophone(_ on: Bool) async throws {
        let reply = try await http.json(OkReply.self, request("/v1/mic_capture", [("on", on ? "1" : "0")]))
        guard reply.ok == true else { throw RemoteAudioAPIError.unconfirmed }
    }

    func talkRoute() async throws -> RemoteTalkRoute {
        try Self.route(from: await http.json(RouteReply.self, request("/v1/talk_route")))
    }

    func setTalkRoute(_ route: RemoteTalkRoute) async throws -> RemoteTalkRoute {
        let confirmed = try Self.route(from: await http.json(RouteReply.self, request("/v1/talk_route", [("mode", route.rawValue)])))
        guard confirmed == route else { throw RemoteAudioAPIError.unconfirmed }
        return confirmed
    }

    private static func route(from reply: RouteReply) throws -> RemoteTalkRoute {
        guard let mode = reply.mode, let route = RemoteTalkRoute(rawValue: mode) else {
            throw LocalDeviceAPIError.invalidResponse
        }
        return route
    }

    func deviceSpeaker() async throws -> Bool {
        guard let device = try await http.json(OutputReply.self, request("/v1/audio_output", [("status", "1")])).device else {
            throw LocalDeviceAPIError.invalidResponse
        }
        return device
    }

    func setDeviceSpeaker(_ on: Bool) async throws -> Bool {
        let reply = try await http.json(OutputReply.self, request("/v1/audio_output", [("device", on ? "1" : "0")]))
        guard let device = reply.device else { throw LocalDeviceAPIError.invalidResponse }
        guard device == on else { throw RemoteAudioAPIError.unconfirmed }
        return device
    }

    func recordingStatus() async throws -> RemoteMicRecordingStatus {
        let data = try await http.data(request("/v1/mic_record"))
        guard let status = RemoteMicRecordingStatus.parse(data) else { throw LocalDeviceAPIError.invalidResponse }
        return status
    }

    func setRecording(_ on: Bool) async throws {
        try await http.perform(request("/v1/mic_record", [("on", on ? "1" : "0")]))
    }

    func discardRecording() async throws {
        try await http.perform(request("/v1/mic_record", [("discard", "1")]))
    }

    func downloadRecording(path: String?, to destination: URL,
                           progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        guard let path = path.flatMap(RemoteMicRecordingStatus.validatedPath) else { throw RemoteAudioAPIError.invalidRecording }
        let request = LocalDeviceRequest(.get, "/v1/pull_stream", query: [("path", path)],
                                         responseLimit: Int(RemoteMicRecordingStatus.maximumBytes), timeout: 30)
        return try await http.download(request, to: destination, progress: progress)
    }

    func releaseCapture(listen: Bool, roomMicrophone: Bool) {
        guard listen || roomMicrophone else { return }
        // The session's client is invalidated as the session closes, so the
        // stop requests use their own short-lived client to the same address.
        let client = LocalDeviceHTTP(address: http.address)
        var requests: [LocalDeviceRequest] = []
        if listen { requests.append(request("/v1/audio_capture", [("on", "0")])) }
        if roomMicrophone { requests.append(request("/v1/mic_capture", [("on", "0")])) }
        let pending = requests
        RemoteAudioBackgroundWork.run(named: "Stop device audio") {
            for request in pending {
                try? await client.perform(request)
            }
            client.invalidate()
        }
    }
}

/// Runs a short async job under a background-task assertion, so stop
/// requests sent while the app moves to the background still reach the
/// device. The assertion ends with the job or when the system expires it.
@MainActor
enum RemoteAudioBackgroundWork {
    static func run(named name: String, _ work: @escaping @Sendable () async -> Void) {
        let application = UIApplication.shared
        let task = Task.detached(priority: .userInitiated) { await work() }
        let assertion = Assertion()
        assertion.identifier = application.beginBackgroundTask(withName: name) {
            // UIKit calls this on the main thread when time runs out.
            MainActor.assumeIsolated {
                task.cancel()
                assertion.end(in: application)
            }
        }
        Task { @MainActor in
            await task.value
            assertion.end(in: application)
        }
    }

    @MainActor
    private final class Assertion {
        var identifier = UIBackgroundTaskIdentifier.invalid

        func end(in application: UIApplication) {
            guard identifier != .invalid else { return }
            application.endBackgroundTask(identifier)
            identifier = .invalid
        }
    }
}
