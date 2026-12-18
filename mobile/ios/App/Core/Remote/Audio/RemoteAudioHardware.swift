import AVFoundation
import Foundation
import RctlRealtime

/// A live audio lane, for levels and the stage indicator.
enum RemoteAudioSource: Sendable {
    case listen
    case roomMicrophone
    case talk
}

enum RemoteMicrophonePermission: Equatable, Sendable {
    case undetermined
    case denied
    case granted
}

/// Something the audio system did on its own.
enum RemoteAudioHardwareEvent: Equatable, Sendable {
    /// A playback engine stopped and could not restart (route or format change).
    case playbackFailed
    /// Talk capture stopped because the input route or format changed.
    case talkFailed
}

/// The controller-side audio system: the shared `AVAudioSession`, playback of
/// the device streams and Talk capture. `RemoteAudioController` owns the
/// policy; this protocol keeps the hardware out of its tests and the demo.
@MainActor
protocol RemoteAudioHardware: AnyObject {
    var onEvent: ((RemoteAudioHardwareEvent) -> Void)? { get set }
    /// Configures and activates the audio session. Called before any lane starts.
    func activate() throws
    /// Deactivates the session once every lane's engine has stopped.
    func deactivate() async
    func startPlayback(_ stream: RctlAudioStream) async throws
    func stopPlayback(_ stream: RctlAudioStream)
    var microphonePermission: RemoteMicrophonePermission { get }
    func requestMicrophonePermission() async -> Bool
    func startTalk() async throws
    func stopTalk()
    /// Recent peak in 0...1.
    func level(of source: RemoteAudioSource) -> Float
    /// Rebuilds the pipelines after the media services were reset.
    func reset()
}

/// AVAudioSession + `RctlAudioPlayback` + `RctlTalkCapture` for one session.
///
/// Session configuration (chosen once, never switched while running, because
/// changing category or mode reconfigures running engines):
/// - `.playAndRecord`: Listen and Talk can run together without a category
///   switch. Output alone does not open the microphone or show the privacy
///   indicator; only Talk's input engine does.
/// - mode `.default`: not `.voiceChat`/`.videoChat`, which enable voice
///   processing (echo cancellation, AGC, noise suppression). Talk stays raw
///   because the calling app on the iPad processes after injection
///   (docs/MOBILE.md). `.measurement` would also disable processing but
///   lowers the built-in speaker level, which Listen needs.
/// - `.defaultToSpeaker`: plays from the speaker, not the earpiece.
/// - `.allowBluetoothA2DP` and `.allowAirPlay`: high-quality output to
///   headphones and speakers. HFP (`.allowBluetooth`) is left out on purpose:
///   it would drop Listen to telephone quality whenever headphones connect.
/// - not mixable: Listen is the audio the person came for, so other apps'
///   audio pauses while it runs and resumes after deactivation
///   (`.notifyOthersOnDeactivation`).
@MainActor
final class LiveRemoteAudioHardware: RemoteAudioHardware {
    var onEvent: ((RemoteAudioHardwareEvent) -> Void)?

    private let realtime: RctlRealtimeSession
    private var playback = RctlAudioPlayback()
    private var talk: RctlTalkCapture
    /// The session is active as far as this object knows.
    private var active = false
    /// Bumped by every activation, so a deactivation that waited for the
    /// engines to drain does not undo a newer activation.
    private var activationRevision = 0

    init(realtime: RctlRealtimeSession) {
        self.realtime = realtime
        talk = Self.makeTalk(realtime)
        wirePipelines()
    }

    private static func makeTalk(_ realtime: RctlRealtimeSession) -> RctlTalkCapture {
        RctlTalkCapture { [weak realtime] packet in
            realtime?.sendMicrophonePacket(packet) ?? false
        }
    }

    private func wirePipelines() {
        realtime.setAudioReceiver(playback)
        playback.onFailure = { [weak self] _ in
            Task { @MainActor in self?.onEvent?(.playbackFailed) }
        }
        talk.onFailure = { [weak self] _ in
            Task { @MainActor in self?.onEvent?(.talkFailed) }
        }
    }

    func activate() throws {
        activationRevision &+= 1
        guard !active else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay])
        try session.setPreferredSampleRate(RctlOpus.sampleRate)
        // 10 ms I/O keeps Talk's capture latency low; the system may round it.
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
        active = true
    }

    func deactivate() async {
        guard active else { return }
        let revision = activationRevision
        // Engines stop on their own queues; deactivating while one still runs fails.
        await playback.drain()
        await talk.drain()
        guard active, revision == activationRevision else { return }
        active = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func startPlayback(_ stream: RctlAudioStream) async throws {
        try await playback.start(stream)
    }

    func stopPlayback(_ stream: RctlAudioStream) {
        playback.stop(stream)
    }

    var microphonePermission: RemoteMicrophonePermission {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: .granted
        case .denied: .denied
        default: .undetermined
        }
    }

    func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    func startTalk() async throws {
        try await talk.start()
    }

    func stopTalk() {
        talk.stop()
    }

    func level(of source: RemoteAudioSource) -> Float {
        switch source {
        case .listen: playback.level(of: .playback)
        case .roomMicrophone: playback.level(of: .roomMicrophone)
        case .talk: talk.level
        }
    }

    func reset() {
        playback.stopAll()
        talk.stop()
        playback = RctlAudioPlayback()
        talk = Self.makeTalk(realtime)
        wirePipelines()
        active = false
        activationRevision &+= 1
    }

    deinit {
        // The receiver is weak in the session; stopping here ends the engines.
        let playback = playback
        let talk = talk
        playback.stopAll()
        talk.stop()
    }
}

#if DEBUG
/// Demo audio: no session, no engines. Levels move so the meters can be
/// reviewed in screenshots.
@MainActor
final class DemoRemoteAudioHardware: RemoteAudioHardware {
    var onEvent: ((RemoteAudioHardwareEvent) -> Void)?
    private var live: Set<RemoteAudioSource> = []
    var microphonePermission: RemoteMicrophonePermission = .granted

    func activate() throws {}
    func deactivate() async {}

    func startPlayback(_ stream: RctlAudioStream) async throws {
        try? await Task.sleep(nanoseconds: 250_000_000)
        live.insert(stream == .playback ? .listen : .roomMicrophone)
    }

    func stopPlayback(_ stream: RctlAudioStream) {
        live.remove(stream == .playback ? .listen : .roomMicrophone)
    }

    func requestMicrophonePermission() async -> Bool { true }

    func startTalk() async throws { live.insert(.talk) }
    func stopTalk() { live.remove(.talk) }

    func level(of source: RemoteAudioSource) -> Float {
        guard live.contains(source) else { return 0 }
        let time = ProcessInfo.processInfo.systemUptime
        let phase: Double = switch source {
        case .listen: 0
        case .roomMicrophone: 1.3
        case .talk: 2.1
        }
        let wave = 0.5 + 0.35 * sin(time * 5.1 + phase) + 0.15 * sin(time * 13.7 + phase * 2)
        return Float(min(1, max(0.05, wave)))
    }

    func reset() { live.removeAll() }
}
#endif
