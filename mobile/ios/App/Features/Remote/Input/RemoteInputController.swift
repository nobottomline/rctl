import Combine
import RctlProtocol
import RctlRealtime
import UIKit

/// What the stage shows above the video while an input tool runs.
enum RemoteStageActivity: Equatable {
    case none
    case trackpad(RemotePointerStatus)
    case recording(elapsed: TimeInterval, paused: Bool, events: Int)
    case playing(name: String, elapsed: TimeInterval, duration: TimeInterval, paused: Bool, loops: Bool)
}

/// Stage-side input for one session screen: the trackpad over the pointer
/// channels, physical keyboard passthrough, non-ASCII text through the
/// device pasteboard (LAN), and macro recording and playback.
///
/// Everything here is input, so it follows Control mode: nothing starts
/// without Control, and the model's `controlEnded` (mode change, connection
/// change, stalled video, suspension, rejected input) stops the trackpad,
/// recording and playback. The transport already released held touches and
/// keys by then. Timers run only while something is active; `invalidate()`
/// (session end) and backgrounding stop them.
@MainActor
final class RemoteInputController {
    let services: RemoteDeviceServices
    private weak var model: RemoteSessionModel?
    /// Debug demo: Control as the demo snapshot shows it.
    private let demoControl: (() -> Bool)?
    let deviceAPI: (any RemoteInputDeviceAPI)?

    var onChange: (() -> Void)?
    /// A short message for the person (pointer errors, refused actions).
    var onNotice: ((String, RCIconGlyph) -> Void)?

    private(set) var activity: RemoteStageActivity = .none
    private(set) var savedMacros: [RemoteMacro]
    /// The last recording, until saved or replaced.
    private(set) var recentRecording: RemoteMacro?
    var loopPlayback = false

    private let pointerTransport: any RemotePointerTransport
    private let pointer: RemotePointerClient
    private var replyRelay: RemotePointerReplyRelay?
    private var trackpad = RemoteTrackpadGestures()
    private(set) var trackpadEnabled = false
    private var keyboard = RemoteHardwareKeyboard()
    private var recorder = RemoteMacroRecorder()
    private var timeline: RemoteMacroTimeline?
    private var playingName = ""
    private let store: RemoteMacroStore

    private enum TickMode: Equatable {
        case stopped
        case fast
        case idle
    }

    private let timers = InputTimersHolder()
    private var tickMode: TickMode = .stopped
    private var cancellables: Set<AnyCancellable> = []
    private var invalidated = false

    var isTickTimerRunningForTesting: Bool { tickMode != .stopped }
    var isTickTimerFastForTesting: Bool { tickMode == .fast }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(services: RemoteDeviceServices, model: RemoteSessionModel?, demoControl: (() -> Bool)? = nil,
         store: RemoteMacroStore = RemoteMacroStore()) {
        self.services = services
        self.model = model
        self.demoControl = demoControl
        self.store = store
        savedMacros = store.load()
        if services.isDemo {
            let demo = DemoPointerTransport()
            pointerTransport = demo
        } else {
            pointerTransport = RemoteSessionPointerTransport(session: services.realtime)
        }
        deviceAPI = RemoteToolServiceFactory(services: services).inputDevice()
        pointer = RemotePointerClient(transport: pointerTransport)
        pointer.onStatusChange = { [weak self] status in self?.pointerStatusChanged(status) }
        if let demo = pointerTransport as? DemoPointerTransport {
            demo.onReply = { [weak self] data in
                guard let self else { return }
                self.pointer.receive(data, now: Self.now)
                self.updateTicking(rescheduleIdle: true)
            }
        } else {
            let relay = RemotePointerReplyRelay { [weak self] data in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.pointer.receive(data, now: Self.now)
                        self.updateTicking(rescheduleIdle: true)
                    }
                }
            }
            replyRelay = relay
            services.realtime.setPointerReceiver(relay)
        }
        model?.controlEnded
            .sink { [weak self] in MainActor.assumeIsolated { self?.controlEnded() } }
            .store(in: &cancellables)
        services.$featureContext
            .removeDuplicates()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.pointer.refreshAvailability(now: Self.now) }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.stopAll() } }
            .store(in: &cancellables)
        services.onInvalidate { [weak self] in self?.invalidate() }
    }

    var controlAllowed: Bool {
        guard !invalidated else { return false }
        if let demoControl { return demoControl() }
        return model?.acceptsInput ?? false
    }

    var isLocal: Bool { services.featureContext.isLocal }

    /// Live touches on the stage go to the device directly (not while the
    /// trackpad owns the stage or a macro plays).
    var stageTouchesEnabled: Bool {
        if trackpadEnabled { return false }
        if case .playing = activity { return false }
        return true
    }

    deinit {
        timers.cancelAll()
    }

    func invalidate() {
        guard !invalidated else { return }
        stopAll()
        invalidated = true
        cancellables.removeAll()
        if replyRelay != nil { services.realtime.setPointerReceiver(nil) }
        replyRelay = nil
        onChange = nil
        onNotice = nil
    }

    /// Stops every input tool and releases what this controller holds.
    func stopAll() {
        setTrackpad(false)
        releaseKeyboard()
        if recorder.isRecording { stopRecording() }
        stopPlayback()
        timers.cancelPasteTask()
    }

    private func controlEnded() {
        // The transport released touches and keys already; local state follows.
        _ = keyboard.releaseAll()
        if trackpadEnabled {
            setTrackpad(false)
        }
        if recorder.isRecording { stopRecording() }
        if timeline != nil { finishPlayback(sendReleases: false) }
        timers.cancelPasteTask()
    }

    // MARK: Trackpad

    var pointerAvailability: RemoteFeatureAvailability { services.availability(of: RemoteCapability.pointer) }

    func toggleTrackpad() {
        if trackpadEnabled { setTrackpad(false); return }
        if case let .unavailable(block) = pointerAvailability {
            onNotice?(block.message, .mousePointer)
            return
        }
        guard controlAllowed else {
            onNotice?("Select Control to use the trackpad.", .mousePointer)
            return
        }
        if recorder.isRecording || timeline != nil {
            onNotice?("The trackpad is unavailable while a macro records or plays.", .mousePointer)
            return
        }
        setTrackpad(true)
    }

    func setTrackpad(_ enabled: Bool) {
        guard enabled != trackpadEnabled else { return }
        let now = Self.now
        if enabled {
            guard controlAllowed, !invalidated else { return }
            trackpadEnabled = true
            trackpad = RemoteTrackpadGestures()
            pointer.start(now: now)
        } else {
            trackpadEnabled = false
            for action in trackpad.cancelAll() { apply(action, now: now) }
            pointer.stop(now: now)
        }
        updateTicking()
        refreshActivity()
    }

    private func pointerStatusChanged(_ status: RemotePointerStatus) {
        if trackpadEnabled, status.mode == .error {
            let message = status.message ?? "The mouse stopped."
            trackpadEnabled = false
            _ = trackpad.cancelAll()
            onNotice?(message, .mousePointer)
        }
        updateTicking()
        refreshActivity()
    }

    func trackpadTouchBegan(_ id: Int, at point: CGPoint, time: TimeInterval) {
        guard trackpadEnabled else { return }
        for action in trackpad.began(id, at: point, time: time) { apply(action, now: Self.now) }
        updateTicking()
    }

    func trackpadTouchMoved(_ id: Int, to point: CGPoint, time: TimeInterval) {
        guard trackpadEnabled else { return }
        for action in trackpad.moved(id, to: point, time: time) { apply(action, now: Self.now) }
        if tickMode != .fast { updateTicking() }
    }

    func trackpadTouchEnded(_ id: Int, at point: CGPoint, time: TimeInterval) {
        guard trackpadEnabled else { return }
        for action in trackpad.ended(id, at: point, time: time) { apply(action, now: Self.now) }
        updateTicking()
    }

    func trackpadTouchesCancelled() {
        let now = Self.now
        for action in trackpad.cancelAll() { apply(action, now: now) }
        updateTicking()
    }

    /// A mouse or trackpad attached to this iPad, hovering: relative motion.
    func indirectMove(dx: Double, dy: Double) {
        guard trackpadEnabled else { return }
        pointer.move(dx: dx, dy: dy, now: Self.now)
        if tickMode != .fast { updateTicking() }
    }

    func indirectButton(_ button: RemotePointerButton, down: Bool) {
        guard trackpadEnabled else { return }
        pointer.button(button, down: down, now: Self.now)
        updateTicking()
    }

    /// Scroll from an attached pointing device, in points (natural direction).
    func indirectScroll(dy: Double) {
        guard trackpadEnabled, dy != 0 else { return }
        pointer.move(dx: 0, dy: 0, wheel: -dy / trackpad.tuning.scrollPointsPerUnit, now: Self.now)
        if tickMode != .fast { updateTicking() }
    }

    func indirectReleaseButtons() {
        pointer.releaseButtons(now: Self.now)
        updateTicking()
    }

    private func apply(_ action: RemoteTrackpadGestures.Action, now: TimeInterval) {
        switch action {
        case let .move(dx, dy): pointer.move(dx: dx, dy: dy, now: now)
        case let .scroll(wheel): pointer.move(dx: 0, dy: 0, wheel: wheel, now: now)
        case let .button(button, down): pointer.button(button, down: down, now: now)
        }
    }

    private func updateTicking(rescheduleIdle: Bool = false) {
        let needed = pointer.needsTicks || (trackpadEnabled && !invalidated)
        guard needed else {
            timers.cancelTickTimer()
            tickMode = .stopped
            return
        }
        let needsFast = pointer.hasPendingMotionOrQueue || trackpad.needsHoldTick || pointer.status.mode == .connecting
        if needsFast {
            guard tickMode != .fast else { return }
            let timer = timers.ensureTickTimer { [weak self] in MainActor.assumeIsolated { self?.tick() } }
            timer.schedule(deadline: .now() + RemotePointerClient.tickInterval,
                           repeating: RemotePointerClient.tickInterval,
                           leeway: .milliseconds(2))
            tickMode = .fast
        } else {
            guard tickMode != .idle || rescheduleIdle else { return }
            let delay = pointer.nextTickDelay(now: Self.now) ?? RemotePointerClient.keepaliveInterval
            let timer = timers.ensureTickTimer { [weak self] in MainActor.assumeIsolated { self?.tick() } }
            timer.schedule(deadline: .now() + delay, repeating: .never, leeway: .milliseconds(15))
            tickMode = .idle
        }
    }

    private func tick() {
        let now = Self.now
        if trackpadEnabled {
            for action in trackpad.tick(now: now) { apply(action, now: now) }
        }
        pointer.tick(now: now)
        updateTicking(rescheduleIdle: true)
    }

    // MARK: Keyboard

    /// A physical key on this device. Returns true when it was forwarded.
    func keyPressed(usage: Int) -> Bool {
        guard controlAllowed, let event = keyboard.press(usage) else { return false }
        guard send(event) else {
            // Not delivered: forget it so no release is sent for it later.
            _ = keyboard.release(usage)
            return false
        }
        return true
    }

    func keyReleased(usage: Int) -> Bool {
        guard let event = keyboard.release(usage) else { return false }
        return send(event)
    }

    /// Focus left the stage: modifiers this controller pressed come up.
    func releaseKeyboard() {
        for event in keyboard.releaseAll() { _ = send(event) }
    }

    private func send(_ event: RemoteHardwareKeyboard.Event) -> Bool {
        if services.isDemo {
            recordDemo(.key(usage: event.usage, down: event.wireDown))
            return true
        }
        return model?.sendKey(usage: event.usage, down: event.wireDown) ?? false
    }

    // MARK: Text

    /// Unicode text reaches the device only through its pasteboard: the LAN
    /// API, or `clipboard.write` over the relay when the grant allows it.
    var acceptsUnicodeText: Bool { deviceAPI != nil && services.availability(of: RemoteCapability.clipboard).isAvailable }

    /// ASCII goes out as key presses. Anything else is pasted through the
    /// device pasteboard when the session can write it; otherwise the
    /// model's refusal explains why it cannot be sent.
    func sendText(_ text: String, completion: @escaping @MainActor (RemoteTextInputResult) -> Void) -> RemoteTextInputResult {
        let needsPaste: Bool
        do {
            _ = try HIDKeyboard.strokes(for: text)
            needsPaste = false
        } catch HIDKeyboardMappingError.unsupportedCharacter {
            needsPaste = true
        } catch {
            needsPaste = false
        }
        if services.isDemo, !needsPaste { return .sent(characterCount: text.count) }
        guard needsPaste, acceptsUnicodeText, let deviceAPI else {
            return model?.sendText(text) ?? .rejected(message: "Control mode is required for keyboard input.")
        }
        guard controlAllowed else { return .rejected(message: "Control mode is required for keyboard input.") }
        switch RemotePasteText.validate(text) {
        case .empty: return .rejected(message: "Enter text before sending.")
        case .tooLong: return .rejected(message: "Text is limited to \(RemotePasteText.maximumCharacters) characters per send.")
        case nil: break
        }
        guard !timers.hasPasteTask else { return .rejected(message: "Wait for the previous text to finish.") }
        let count = text.count
        timers.setPasteTask(Task { [weak self] in
            let result: RemoteTextInputResult
            do {
                try await deviceAPI.setClipboard(text)
                try Task.checkCancellation()
                guard let self, self.controlAllowed else {
                    result = .rejected(message: "Control ended before the text was pasted.")
                    self?.timers.clearPasteTask()
                    completion(result)
                    return
                }
                let sent = self.services.isDemo || (self.model?.sendPasteShortcut() ?? false)
                result = sent ? .sent(characterCount: count) : .rejected(message: "The paste keystroke could not be queued.")
            } catch is CancellationError {
                result = .rejected(message: "Control ended before the text was pasted.")
            } catch {
                result = .rejected(message: "The device clipboard did not accept the text.")
            }
            self?.timers.clearPasteTask()
            completion(result)
        })
        return .pending
    }

    // MARK: Macros

    var isRecording: Bool { recorder.isRecording }
    var isPlaying: Bool { timeline != nil }
    var macroAvailability: RemoteFeatureAvailability { services.availability(of: RemoteCapability.macros) }

    func startRecording() {
        if case let .unavailable(block) = macroAvailability {
            onNotice?(block.message, .repeat)
            return
        }
        guard controlAllowed else {
            onNotice?("Select Control to record a macro.", .repeat)
            return
        }
        setTrackpad(false)
        stopPlayback()
        recorder.start(now: Self.now)
        model?.onInputSent = { [weak self] input in self?.record(input) }
        startClock()
        refreshActivity()
    }

    func toggleRecordingPause() {
        guard recorder.isRecording else { return }
        if recorder.isPaused { recorder.resume(now: Self.now) } else { recorder.pause(now: Self.now) }
        refreshActivity()
    }

    func stopRecording() {
        guard recorder.isRecording else { return }
        model?.onInputSent = nil
        let events = recorder.stop()
        stopClock()
        if !events.isEmpty {
            recentRecording = RemoteMacro(name: "New recording", events: events)
        }
        refreshActivity()
    }

    private func record(_ input: RemoteMacroInput) {
        switch recorder.record(input, now: Self.now) {
        case .recorded, .ignored: break
        case .full:
            stopRecording()
            onNotice?("Recording stopped at its length limit.", .repeat)
        }
    }

    /// Demo screens have no model; stage touches are recorded directly.
    func recordDemo(_ input: RemoteMacroInput) {
        guard services.isDemo, recorder.isRecording else { return }
        record(input)
    }

    func play(_ macro: RemoteMacro) {
        if case let .unavailable(block) = macroAvailability {
            onNotice?(block.message, .repeat)
            return
        }
        guard controlAllowed else {
            onNotice?("Select Control to play a macro.", .repeat)
            return
        }
        guard macro.isValid else { return }
        setTrackpad(false)
        if recorder.isRecording { stopRecording() }
        stopPlayback()
        playingName = macro.name
        timeline = RemoteMacroTimeline(events: macro.events, loops: loopPlayback, now: Self.now)
        startClock()
        runPlayback(forceActivityRefresh: true)
    }

    func togglePlaybackPause() {
        guard var current = timeline else { return }
        if current.state == .playing { current.pause(now: Self.now) } else { current.resume(now: Self.now) }
        timeline = current
        runPlayback(forceActivityRefresh: true)
    }

    func stopPlayback() {
        guard timeline != nil else { return }
        finishPlayback(sendReleases: true)
    }

    private func finishPlayback(sendReleases: Bool) {
        guard var current = timeline else { return }
        let releases = current.stop()
        timeline = nil
        timers.cancelMacroTimer()
        if sendReleases { for input in releases { _ = deliver(input) } }
        stopClock()
        refreshActivity()
    }

    private func runPlayback(forceActivityRefresh: Bool = false) {
        guard var current = timeline else { return }
        let previousState = current.state
        let now = Self.now
        for input in current.advance(now: now) {
            guard deliver(input) else {
                timeline = current
                finishPlayback(sendReleases: false)
                onNotice?("Playback stopped: Control ended.", .repeat)
                return
            }
        }
        timeline = current
        if current.state == .finished {
            timeline = nil
            timers.cancelMacroTimer()
            stopClock()
            refreshActivity()
            return
        }
        scheduleMacroTimer(at: current.nextDeadline(now: now))
        // Let the 4 Hz clockTimer drive progress updates during steady playback
        // so 60–120 Hz recorded drag events do not re-layout the stage pill per event.
        if forceActivityRefresh || current.state != previousState {
            refreshActivity()
        }
    }

    private func scheduleMacroTimer(at deadline: TimeInterval?) {
        guard let deadline else {
            timers.cancelMacroTimer()
            return
        }
        let delay = max(0, deadline - Self.now)
        let timer = timers.ensureMacroTimer { [weak self] in MainActor.assumeIsolated { self?.runPlayback() } }
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(1))
    }

    /// Sends one macro input through the same model paths as live input.
    private func deliver(_ input: RemoteMacroInput) -> Bool {
        if services.isDemo { return demoControl?() ?? true }
        guard let model else { return false }
        switch input {
        case let .touch(phase, finger, x, y):
            if phase != 2, !model.acceptsInput { return false }
            model.sendTouch(phase: phase, finger: finger, x: x, y: y)
            return phase == 2 || model.acceptsInput
        case let .key(usage, down):
            if down != 0, !model.acceptsInput { return false }
            return model.sendKey(usage: usage, down: down) || down == 0
        }
    }

    // MARK: Saved macros

    func save(_ macro: RemoteMacro, name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let named = RemoteMacro(id: macro.id, name: trimmed.isEmpty ? macro.name : trimmed, events: macro.events)
        do {
            savedMacros = try store.save(named, into: savedMacros)
            if recentRecording?.id == macro.id { recentRecording = nil }
            onChange?()
            return nil
        } catch RemoteMacroStore.SaveError.tooMany {
            return "Up to \(RemoteMacroStore.maximumSaved) macros can be saved. Delete one first."
        } catch RemoteMacroStore.SaveError.tooLarge {
            return "This macro is too long to save. It can still be played in this session."
        } catch {
            return "This macro could not be saved."
        }
    }

    func delete(_ macro: RemoteMacro) {
        if recentRecording?.id == macro.id {
            recentRecording = nil
        } else {
            savedMacros = store.delete(macro.id, from: savedMacros)
        }
        onChange?()
    }

    // MARK: Activity

    private func startClock() {
        timers.startClockTimer { [weak self] in MainActor.assumeIsolated { self?.refreshActivity() } }
    }

    private func stopClock() {
        guard !recorder.isRecording, timeline == nil else { return }
        timers.cancelClockTimer()
    }

    private func refreshActivity() {
        let now = Self.now
        let next: RemoteStageActivity
        if recorder.isRecording {
            next = .recording(elapsed: recorder.elapsed(now: now), paused: recorder.isPaused, events: recorder.events.count)
        } else if let timeline {
            next = .playing(name: playingName, elapsed: timeline.progress(now: now) * timeline.duration,
                            duration: timeline.duration, paused: timeline.state == .paused || timeline.state == .pausing,
                            loops: timeline.loops)
        } else if trackpadEnabled {
            next = .trackpad(pointer.status)
        } else {
            next = .none
        }
        guard next != activity else { return }
        activity = next
        onChange?()
    }

    // MARK: Orientation

    var orientationAvailability: RemoteFeatureAvailability {
        services.isDemo ? .available : services.availability(of: .orientation)
    }
}

/// Owns `RemoteInputController`'s timers and paste task so `deinit` always
/// cancels them cleanly even if `invalidate()` was skipped.
private final class InputTimersHolder: @unchecked Sendable {
    // Only mutated on @MainActor; cancelled on deinit when no other references exist.
    private var tickTimer: DispatchSourceTimer?
    private var macroTimer: DispatchSourceTimer?
    private var clockTimer: DispatchSourceTimer?
    private var pasteTask: Task<Void, Never>?

    var hasPasteTask: Bool { pasteTask != nil }

    func setPasteTask(_ task: Task<Void, Never>) {
        pasteTask?.cancel()
        pasteTask = task
    }

    func clearPasteTask() {
        pasteTask = nil
    }

    func cancelPasteTask() {
        pasteTask?.cancel()
        pasteTask = nil
    }

    func ensureTickTimer(handler: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        if let tickTimer { return tickTimer }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler(handler: handler)
        tickTimer = timer
        timer.resume()
        return timer
    }

    func cancelTickTimer() {
        tickTimer?.cancel()
        tickTimer = nil
    }

    func ensureMacroTimer(handler: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        if let macroTimer { return macroTimer }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler(handler: handler)
        macroTimer = timer
        timer.resume()
        return timer
    }

    func cancelMacroTimer() {
        macroTimer?.cancel()
        macroTimer = nil
    }

    func startClockTimer(handler: @escaping @Sendable () -> Void) {
        guard clockTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(20))
        timer.setEventHandler(handler: handler)
        clockTimer = timer
        timer.resume()
    }

    func cancelClockTimer() {
        clockTimer?.cancel()
        clockTimer = nil
    }

    func cancelAll() {
        cancelTickTimer()
        cancelMacroTimer()
        cancelClockTimer()
        cancelPasteTask()
    }

    deinit {
        cancelAll()
    }
}
