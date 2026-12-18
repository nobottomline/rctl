import AVFoundation
import Combine
import Foundation
import RctlRealtime
import UIKit

/// Audio for one remote session: Listen (device playback), Room microphone,
/// Talk, and the device-side audio settings (Talk route, device speaker,
/// microphone recording).
///
/// One controller per session (`controller(for:)`), outliving the Audio
/// sheet, so audio keeps flowing while the sheet is closed and the stage
/// indicator can stop it. It ends with the session (`onInvalidate`).
///
/// Rules:
/// - A lane is `.on` only when both ends confirmed it: local playback runs
///   before the device is asked to capture, and any failure reverts both,
///   so the UI never claims audio that is not flowing.
/// - Every lane stops on app background, audio interruption, loss of the
///   output route, a media-services reset, loss of the lane's channel or
///   connection, and session end. Device capture is released with a
///   request that survives backgrounding and session teardown.
/// - The audio session is active only while a lane is live and is
///   deactivated with `.notifyOthersOnDeactivation` afterwards.
/// - Relay sessions reach the device settings and capture through controller
///   operations when the device and the grant allow it; `RemoteFeatureContext`
///   decides per capability. Saving a recording still needs the LAN.
@MainActor
final class RemoteAudioController: ObservableObject {
    enum Lane: Equatable, Sendable {
        case off
        case starting
        case on
    }

    enum TalkMode: Equatable, Sendable {
        /// Talk while the button is held.
        case hold
        /// Talk until stopped.
        case latched
    }

    enum TalkStart: Equatable, Sendable {
        case started
        /// Talk was already starting or on, or a newer request replaced this one.
        case superseded
        /// Permission was just granted by a prompt that interrupted a hold;
        /// the person presses again.
        case permissionGranted
        case permissionDenied
        case unavailable
        case failed
    }

    enum StopReason: Equatable, Sendable {
        case user
        case background
        case interruption
        case routeLost
        case connectionLost
        case mediaReset
        case playbackFailed
        case talkFailed
        case sessionEnded

        var notice: String? {
            switch self {
            case .user, .sessionEnded: nil
            case .background: "Audio stopped because the app moved to the background."
            case .interruption: "Audio stopped for a call or another app."
            case .routeLost: "Audio stopped because the audio output was disconnected."
            case .connectionLost: "Audio stopped because the connection to the device closed."
            case .mediaReset: "Audio stopped because the system audio service restarted."
            case .playbackFailed: "Listening stopped because the audio output changed."
            case .talkFailed: "Talk stopped because the microphone changed."
            }
        }
    }

    @Published private(set) var listen: Lane = .off
    @Published private(set) var roomMicrophone: Lane = .off
    @Published private(set) var talk: Lane = .off
    @Published private(set) var talkMode: TalkMode = .latched
    /// Nil until read from the device.
    @Published private(set) var talkRoute: RemoteTalkRoute?
    @Published private(set) var talkRouteBusy = false
    /// Nil until read from the device.
    @Published private(set) var deviceSpeaker: Bool?
    @Published private(set) var deviceSpeakerBusy = false
    /// Nil until read from the device.
    @Published private(set) var recording: RemoteMicRecordingStatus?
    @Published private(set) var recordingBusy = false
    @Published private(set) var exportingRecording = false
    /// The latest failure or stop explanation, cleared by the next action.
    @Published private(set) var message: String?
    @Published private(set) var featureContext: RemoteFeatureContext
    /// Emits stop explanations so the session screen can show them while
    /// the Audio sheet is closed.
    let stopNotices = PassthroughSubject<String, Never>()

    var isLive: Bool { listen != .off || roomMicrophone != .off || talk != .off }

    /// Lanes that are starting or on, in display order.
    var liveSources: [RemoteAudioSource] {
        var sources: [RemoteAudioSource] = []
        if listen != .off { sources.append(.listen) }
        if roomMicrophone != .off { sources.append(.roomMicrophone) }
        if talk != .off { sources.append(.talk) }
        return sources
    }

    private(set) weak var services: RemoteDeviceServices?
    let deviceName: String
    private let api: RemoteAudioAPI?
    private let hardware: RemoteAudioHardware
    private var generations: [RemoteAudioSource: Int] = [:]
    private var sessionActive = false
    private let observers = NotificationTokens()
    private var featureObservation: AnyCancellable?
    private var visible = false
    private var applicationActive = true
    private var pollTask: Task<Void, Never>?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private(set) var isShutDown = false
    private var talkRouteRequest = 0
    private var speakerRequest = 0

    init(services: RemoteDeviceServices, api: RemoteAudioAPI?, hardware: RemoteAudioHardware,
         observesSystem: Bool = true) {
        self.services = services
        deviceName = services.deviceName
        self.api = api
        self.hardware = hardware
        featureContext = services.featureContext
        hardware.onEvent = { [weak self] event in self?.handle(event) }
        featureObservation = services.$featureContext.sink { [weak self] context in
            MainActor.assumeIsolated { self?.featureContextChanged(context) }
        }
        if observesSystem { observeSystem() }
    }

    deinit {
        pollTask?.cancel()
        for task in tasks.values { task.cancel() }
    }

    // MARK: Availability

    func availability(of capability: RemoteCapability) -> RemoteFeatureAvailability {
        guard !isShutDown, let services, !services.isInvalidated else { return .unavailable(.notConnected) }
        let base = featureContext.availability(of: capability)
        // The device HTTP lanes need the LAN client (or the demo).
        if base.isAvailable, capability != .talk, api == nil { return .unavailable(.localNetworkOnly) }
        return base
    }

    func level(of source: RemoteAudioSource) -> Float {
        state(of: source) == .on ? hardware.level(of: source) : 0
    }

    func state(of source: RemoteAudioSource) -> Lane {
        switch source {
        case .listen: listen
        case .roomMicrophone: roomMicrophone
        case .talk: talk
        }
    }

    // MARK: Listen and Room microphone

    func setListen(_ on: Bool) {
        on ? startPlayback(.listen) : stopPlayback(.listen)
    }

    func setRoomMicrophone(_ on: Bool) {
        on ? startPlayback(.roomMicrophone) : stopPlayback(.roomMicrophone)
    }

    private func startPlayback(_ source: RemoteAudioSource) {
        guard state(of: source) == .off, let lane = PlaybackLane(source) else { return }
        if case let .unavailable(block) = availability(of: lane.capability) {
            message = block.message
            return
        }
        guard let api else { return }
        message = nil
        setState(source, .starting)
        let generation = bump(source)
        run { [weak self] in await self?.completeStart(lane, generation: generation, api: api) }
    }

    private func completeStart(_ lane: PlaybackLane, generation: Int, api: RemoteAudioAPI) async {
        do {
            try ensureSessionActive()
            try await hardware.startPlayback(lane.stream)
        } catch {
            guard isCurrent(lane.source, generation) else { return }
            hardware.stopPlayback(lane.stream)
            setState(lane.source, .off)
            message = lane.localFailure
            updateSessionActivation()
            return
        }
        guard isCurrent(lane.source, generation) else {
            // Stopped while the player was starting; the stop may have run first.
            hardware.stopPlayback(lane.stream)
            return
        }
        do {
            // Capture starts only once local playback is ready for it.
            try await lane.request(api, true)
        } catch {
            guard isCurrent(lane.source, generation) else { return }
            hardware.stopPlayback(lane.stream)
            setState(lane.source, .off)
            // The device may have started before failing to answer.
            releaseDeviceCapture(lane.source)
            message = "\(lane.title) did not start. \(Self.describe(error))"
            updateSessionActivation()
            return
        }
        guard isCurrent(lane.source, generation) else {
            // Stopped while the device was starting: release what just started.
            releaseDeviceCapture(lane.source)
            return
        }
        setState(lane.source, .on)
    }

    private func stopPlayback(_ source: RemoteAudioSource, reason: StopReason = .user) {
        guard state(of: source) != .off, let lane = PlaybackLane(source) else { return }
        bump(source)
        setState(source, .off)
        hardware.stopPlayback(lane.stream)
        releaseDeviceCapture(source)
        if reason == .user { message = nil }
        updateSessionActivation()
    }

    private func releaseDeviceCapture(_ source: RemoteAudioSource) {
        api?.releaseCapture(listen: source == .listen, roomMicrophone: source == .roomMicrophone)
    }

    // MARK: Talk

    /// Starts Talk. Asks for microphone permission the first time; a hold
    /// that the permission prompt interrupted does not start on its own.
    @discardableResult
    func startTalk(mode: TalkMode) async -> TalkStart {
        if case let .unavailable(block) = availability(of: .talk) {
            message = block.message
            return .unavailable
        }
        guard talk == .off else {
            if mode == .latched { talkMode = .latched }
            return .superseded
        }
        switch hardware.microphonePermission {
        case .denied:
            return .permissionDenied
        case .undetermined:
            let granted = await hardware.requestMicrophonePermission()
            guard granted else { return .permissionDenied }
            if mode == .hold { return .permissionGranted }
            guard availability(of: .talk).isAvailable, talk == .off else { return .superseded }
        case .granted:
            break
        }
        message = nil
        talkMode = mode
        setState(.talk, .starting)
        let generation = bump(.talk)
        do {
            try ensureSessionActive()
            try await hardware.startTalk()
        } catch {
            guard isCurrent(.talk, generation) else { return .superseded }
            hardware.stopTalk()
            setState(.talk, .off)
            message = error as? RctlAudioPipelineError == .microphoneUnavailable
                ? "No microphone is available. Check that no other app is recording."
                : "Talk could not start the microphone."
            updateSessionActivation()
            return .failed
        }
        guard isCurrent(.talk, generation) else {
            hardware.stopTalk()
            return .superseded
        }
        setState(.talk, .on)
        return .started
    }

    /// A tap that began a hold keeps Talk on until the next stop.
    func latchTalk() {
        guard talk != .off, talkMode != .latched else { return }
        talkMode = .latched
    }

    func stopTalk() {
        guard talk != .off else { return }
        bump(.talk)
        setState(.talk, .off)
        hardware.stopTalk()
        updateSessionActivation()
    }

    // MARK: Stop everything

    /// Stops Listen, Room microphone and Talk and releases device capture.
    func stopAll(reason: StopReason = .user) {
        let wasLive = isLive
        let releaseListen = listen != .off
        let releaseRoom = roomMicrophone != .off
        for source in [RemoteAudioSource.listen, .roomMicrophone, .talk] where state(of: source) != .off {
            bump(source)
            setState(source, .off)
        }
        if releaseListen { hardware.stopPlayback(.playback) }
        if releaseRoom { hardware.stopPlayback(.roomMicrophone) }
        hardware.stopTalk()
        api?.releaseCapture(listen: releaseListen, roomMicrophone: releaseRoom)
        updateSessionActivation()
        guard wasLive, let notice = reason.notice else {
            if reason == .user { message = nil }
            return
        }
        message = notice
        stopNotices.send(notice)
    }

    // MARK: Device settings

    /// Reads the Talk route, speaker state and recording status (LAN).
    func refresh() {
        guard !isShutDown, let api else { return }
        if availability(of: .talkRoute).isAvailable, !talkRouteBusy {
            let request = talkRouteRequest
            run { [weak self] in
                guard let route = try? await api.talkRoute() else { return }
                guard let self, self.talkRouteRequest == request, !self.talkRouteBusy else { return }
                if self.talkRoute != route { self.talkRoute = route }
            }
        }
        if availability(of: .deviceSpeaker).isAvailable, !deviceSpeakerBusy {
            let request = speakerRequest
            run { [weak self] in
                guard let on = try? await api.deviceSpeaker() else { return }
                guard let self, self.speakerRequest == request, !self.deviceSpeakerBusy else { return }
                if self.deviceSpeaker != on { self.deviceSpeaker = on }
            }
        }
        if availability(of: .microphoneRecording).isAvailable {
            run { [weak self] in await self?.reloadRecording() }
        }
    }

    func setTalkRoute(_ route: RemoteTalkRoute) {
        guard !talkRouteBusy, route != talkRoute, let api else { return }
        if case let .unavailable(block) = availability(of: .talkRoute) {
            message = block.message
            return
        }
        talkRouteRequest += 1
        talkRouteBusy = true
        message = nil
        run { [weak self] in
            do {
                let confirmed = try await api.setTalkRoute(route)
                guard let self else { return }
                self.talkRoute = confirmed
            } catch {
                guard let self else { return }
                self.message = "The Talk route did not change. \(Self.describe(error))"
                // Re-read so the control shows the device's actual route.
                self.talkRoute = try? await api.talkRoute()
            }
            self?.talkRouteBusy = false
        }
    }

    func setDeviceSpeaker(_ on: Bool) {
        guard !deviceSpeakerBusy, let api else { return }
        if case let .unavailable(block) = availability(of: .deviceSpeaker) {
            message = block.message
            return
        }
        speakerRequest += 1
        deviceSpeakerBusy = true
        message = nil
        run { [weak self] in
            do {
                let confirmed = try await api.setDeviceSpeaker(on)
                self?.deviceSpeaker = confirmed
            } catch {
                guard let self else { return }
                self.message = "The device speaker did not change. \(Self.describe(error))"
                self.deviceSpeaker = try? await api.deviceSpeaker()
            }
            self?.deviceSpeakerBusy = false
        }
    }

    // MARK: Recording

    func startRecording() { mutateRecording { try await $0.setRecording(true) } }
    func stopRecording() { mutateRecording { try await $0.setRecording(false) } }
    func discardRecording() { mutateRecording { try await $0.discardRecording() } }

    private func mutateRecording(_ change: @escaping @MainActor (RemoteAudioAPI) async throws -> Void) {
        guard !recordingBusy, !exportingRecording, let api else { return }
        if case let .unavailable(block) = availability(of: .microphoneRecording) {
            message = block.message
            return
        }
        recordingBusy = true
        message = nil
        run { [weak self] in
            do {
                try await change(api)
                let status = try await api.recordingStatus()
                self?.recording = status
            } catch {
                self?.message = "The recording did not change. \(Self.describe(error))"
                await self?.reloadRecording()
            }
            self?.recordingBusy = false
            self?.updatePolling()
        }
    }

    private func reloadRecording() async {
        guard let api, let status = try? await api.recordingStatus() else { return }
        guard !recordingBusy || recording == nil else { return }
        if recording != status { recording = status }
        updatePolling()
    }

    /// Downloads the finished recording into an owner-only share file. The
    /// caller presents and removes it; on failure nothing is left behind.
    func exportRecording(into files: TemporaryShareFiles,
                         progress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws -> TemporaryShareFile {
        guard !exportingRecording, !recordingBusy, let api,
              let status = recording, status.hasFile, let path = status.path else {
            throw RemoteAudioAPIError.invalidRecording
        }
        if case .unavailable = availability(of: .microphoneRecording) { throw RemoteAudioAPIError.invalidRecording }
        if case .unavailable = availability(of: .microphoneRecordingExport) { throw RemoteAudioAPIError.invalidRecording }
        exportingRecording = true
        defer { exportingRecording = false }
        let file = try files.makeFile(named: "Microphone Recording.m4a")
        do {
            let bytes = try await api.downloadRecording(path: path, to: file.url, progress: progress)
            guard bytes > 0, Self.looksLikeMPEG4(file.url) else { throw RemoteAudioAPIError.invalidRecording }
            return file
        } catch {
            files.remove(file)
            throw error
        }
    }

    /// An ISO base media file starts with a box whose type is `ftyp`.
    static func looksLikeMPEG4(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let header = handle.readData(ofLength: 12)
        return header.count == 12 && header.subdata(in: 4..<8) == Data("ftyp".utf8)
    }

    // MARK: Visibility and polling

    /// The Audio sheet is on screen. Recording status is polled every second
    /// only while it is visible, the app is active, and a recording runs.
    func setVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible
        if visible { refresh() }
        updatePolling()
    }

    var isPolling: Bool { pollTask != nil }

    /// The Audio sheet is on screen (its toasts replace the stage's).
    var isSheetVisible: Bool { visible }

    private func updatePolling() {
        let wanted = visible && applicationActive && !isShutDown && recording?.recording == true &&
            availability(of: .microphoneRecording).isAvailable
        if !wanted {
            pollTask?.cancel()
            pollTask = nil
            return
        }
        guard pollTask == nil, let api else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, !Task.isCancelled else { return }
                guard !self.recordingBusy else { continue }
                if let status = try? await api.recordingStatus(), !Task.isCancelled, !self.recordingBusy {
                    if self.recording != status { self.recording = status }
                    if !status.recording {
                        self.pollTask = nil
                        return
                    }
                }
            }
        }
    }

    // MARK: Lifecycle

    /// Ends everything for good (the session closed).
    func shutdown() {
        guard !isShutDown else { return }
        stopAll(reason: .sessionEnded)
        isShutDown = true
        pollTask?.cancel()
        pollTask = nil
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        featureObservation = nil
        observers.removeAll()
        hardware.onEvent = nil
    }

    func applicationDidEnterBackground() {
        applicationActive = false
        stopAll(reason: .background)
        updatePolling()
    }

    func applicationWillEnterForeground() {
        applicationActive = true
        if visible { refresh() }
        updatePolling()
    }

    func audioInterruptionBegan() {
        stopAll(reason: .interruption)
    }

    func audioRouteLost() {
        stopAll(reason: .routeLost)
    }

    func mediaServicesWereReset() {
        // The system tore down every audio object; nothing can be reused.
        let wasLive = isLive
        stopAll(reason: .mediaReset)
        hardware.reset()
        sessionActive = false
        if !wasLive { message = nil }
    }

    private func handle(_ event: RemoteAudioHardwareEvent) {
        switch event {
        case .playbackFailed:
            guard listen != .off || roomMicrophone != .off else { return }
            let notice = StopReason.playbackFailed.notice
            stopPlayback(.listen, reason: .playbackFailed)
            stopPlayback(.roomMicrophone, reason: .playbackFailed)
            if let notice {
                message = notice
                stopNotices.send(notice)
            }
        case .talkFailed:
            guard talk != .off else { return }
            stopTalk()
            if let notice = StopReason.talkFailed.notice {
                message = notice
                stopNotices.send(notice)
            }
        }
    }

    private func featureContextChanged(_ context: RemoteFeatureContext) {
        guard !isShutDown, context != featureContext else { return }
        featureContext = context
        let lost = [RemoteAudioSource.listen, .roomMicrophone, .talk].filter { source in
            state(of: source) != .off && !availability(of: Self.capability(of: source)).isAvailable
        }
        guard !lost.isEmpty else {
            updatePolling()
            return
        }
        let releaseListen = lost.contains(.listen)
        let releaseRoom = lost.contains(.roomMicrophone)
        for source in lost {
            bump(source)
            setState(source, .off)
        }
        if releaseListen { hardware.stopPlayback(.playback) }
        if releaseRoom { hardware.stopPlayback(.roomMicrophone) }
        if lost.contains(.talk) { hardware.stopTalk() }
        api?.releaseCapture(listen: releaseListen, roomMicrophone: releaseRoom)
        updateSessionActivation()
        updatePolling()
        if let notice = StopReason.connectionLost.notice {
            message = notice
            stopNotices.send(notice)
        }
    }

    private func observeSystem() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
                                            queue: .main) { [weak self] note in
            let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            guard raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { self?.audioInterruptionBegan() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session,
                                            queue: .main) { [weak self] note in
            let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            guard raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            MainActor.assumeIsolated { self?.audioRouteLost() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mediaServicesWereReset() }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applicationDidEnterBackground() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applicationWillEnterForeground() }
        })
    }

    // MARK: Helpers

    private func ensureSessionActive() throws {
        guard !sessionActive else { return }
        try hardware.activate()
        sessionActive = true
    }

    private func updateSessionActivation() {
        guard sessionActive, !isLive else { return }
        sessionActive = false
        let hardware = hardware
        run { await hardware.deactivate() }
    }

    private func setState(_ source: RemoteAudioSource, _ lane: Lane) {
        switch source {
        case .listen: if listen != lane { listen = lane }
        case .roomMicrophone: if roomMicrophone != lane { roomMicrophone = lane }
        case .talk: if talk != lane { talk = lane }
        }
    }

    @discardableResult
    private func bump(_ source: RemoteAudioSource) -> Int {
        let next = (generations[source] ?? 0) &+ 1
        generations[source] = next
        return next
    }

    private func isCurrent(_ source: RemoteAudioSource, _ generation: Int) -> Bool {
        !isShutDown && generations[source] == generation
    }

    /// Tracks a task so shutdown can cancel it.
    private func run(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        tasks[id] = Task { [weak self] in
            await work()
            self?.tasks[id] = nil
        }
    }

    static func capability(of source: RemoteAudioSource) -> RemoteCapability {
        switch source {
        case .listen: .listen
        case .roomMicrophone: .roomMicrophone
        case .talk: .talk
        }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? LocalizedError, let text = error.errorDescription { return text }
        if error is URLError { return "The device did not answer." }
        return "Try again."
    }

    /// The two playback lanes and their device requests.
    private struct PlaybackLane {
        let source: RemoteAudioSource
        let stream: RctlAudioStream
        let capability: RemoteCapability
        let title: String

        init?(_ source: RemoteAudioSource) {
            switch source {
            case .listen:
                self.source = source
                stream = .playback
                capability = .listen
                title = "Device audio"
            case .roomMicrophone:
                self.source = source
                stream = .roomMicrophone
                capability = .roomMicrophone
                title = "Room microphone"
            case .talk:
                return nil
            }
        }

        var localFailure: String { "Audio playback could not start on this phone or tablet." }

        @MainActor
        func request(_ api: RemoteAudioAPI, _ on: Bool) async throws {
            switch source {
            case .listen: try await api.setListen(on)
            case .roomMicrophone: try await api.setRoomMicrophone(on)
            case .talk: break
            }
        }
    }
}

/// Notification observer tokens, removed when the controller shuts down or
/// is released. Unchecked: tokens are added and removed on the main actor
/// only; `deinit` runs when nothing else can reach the bag.
private final class NotificationTokens: @unchecked Sendable {
    private var tokens: [NSObjectProtocol] = []

    func append(_ token: NSObjectProtocol) {
        tokens.append(token)
    }

    func removeAll() {
        let center = NotificationCenter.default
        for token in tokens { center.removeObserver(token) }
        tokens.removeAll()
    }

    deinit { removeAll() }
}

// MARK: - One controller per session

extension RemoteAudioController {
    private struct Entry {
        weak var services: RemoteDeviceServices?
        let controller: RemoteAudioController
    }

    private static var registry: [ObjectIdentifier: Entry] = [:]

    /// The session's controller, created on first use and shut down when the
    /// session ends.
    static func controller(for services: RemoteDeviceServices) -> RemoteAudioController {
        controller(for: services) {
            let api = RemoteToolServiceFactory(services: services).audio()
#if DEBUG
            if services.isDemo {
                return RemoteAudioController(services: services, api: api, hardware: DemoRemoteAudioHardware())
            }
#endif
            return RemoteAudioController(services: services, api: api,
                                         hardware: LiveRemoteAudioHardware(realtime: services.realtime))
        }
    }

    /// Registry core; `make` builds the controller on first use (tests pass fakes).
    static func controller(for services: RemoteDeviceServices,
                           make: () -> RemoteAudioController) -> RemoteAudioController {
        pruneDeadRegistryEntries()
        let key = ObjectIdentifier(services)
        if let entry = registry[key], entry.services === services { return entry.controller }
        let controller = make()
        registry[key] = Entry(services: services, controller: controller)
        services.onInvalidate { [weak controller] in
            controller?.shutdown()
            if registry[key]?.controller === controller { registry[key] = nil }
        }
        return controller
    }

    /// The existing controller, without creating one.
    static func existingController(for services: RemoteDeviceServices) -> RemoteAudioController? {
        pruneDeadRegistryEntries()
        guard let entry = registry[ObjectIdentifier(services)], entry.services === services else { return nil }
        return entry.controller
    }

    private static func pruneDeadRegistryEntries() {
        for (key, entry) in registry where entry.services == nil {
            entry.controller.shutdown()
            registry.removeValue(forKey: key)
        }
    }
}
