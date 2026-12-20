import Combine
import Foundation
import RctlProtocol
import RctlRealtime

/// Console over the relay's controller operations. Device information and
/// diagnostics need `screen.view`; actions need `device.control`; respring
/// is the confirmed `system.respring` (`system.destructive`). Automation
/// scripts run client-side over `control` (plus `apps.launch` on
/// `controller-operations` when launching apps), bound strictly to the
/// originating peer generation so cancellation, disconnect, peer replacement
/// or revocation stops them immediately and never leaks held input onto a
/// replacement peer.
@MainActor
final class RelayRemoteConsoleService: RemoteConsoleServicing {
    typealias ControlSender = @MainActor (ControlMessage, UInt64) -> Bool
    typealias ControlGenerationProvider = @MainActor () -> UInt64
    typealias SleepHandler = @Sendable (TimeInterval) async throws -> Void

    private let services: RemoteDeviceServices
    private let operations: ControllerOperationsClient
    private let sendControl: ControlSender
    private let controlGeneration: ControlGenerationProvider
    private let sleep: SleepHandler

    init(
        services: RemoteDeviceServices,
        operations: ControllerOperationsClient,
        sendControl: ControlSender? = nil,
        controlGeneration: ControlGenerationProvider? = nil,
        sleep: @escaping SleepHandler = { try await Task.sleep(seconds: $0) }
    ) {
        self.services = services
        self.operations = operations
        self.sendControl = sendControl ?? { [weak services] message, expectedGeneration in
            services?.realtime.enqueueControl(message, expectedGeneration: expectedGeneration) ?? false
        }
        self.controlGeneration = controlGeneration ?? { [weak services] in
            services?.realtime.controlGeneration ?? 0
        }
        self.sleep = sleep
    }

    private func client(for capability: RemoteCapability) throws -> ControllerOperationsClient {
        if case let .unavailable(block) = services.availability(of: capability) {
            throw RemoteConsoleError.unavailable(block)
        }
        return operations
    }

    func deviceInfo() async throws -> DeviceInfo {
        try await client(for: .deviceInfo).deviceInfo()
    }

    func audioOutputInfo() async throws -> DeviceAudioOutputInfo {
        try await client(for: .deviceSpeaker).audioOutput()
    }

    func setBrightness(_ value: Double) async throws {
        try await client(for: .brightness).setBrightness(value)
    }

    func diagnostics() async throws -> DeviceDiagnostics {
        try await client(for: .deviceInfo).diagnostics()
    }

    func apps() async throws -> [DeviceApp] {
        try await client(for: .console).apps()
    }

    func launchApp(bundleID: String) async throws {
        try await client(for: .console).launchApp(bundleID: bundleID)
    }

    func validateOpenURL(_ raw: String) throws -> String {
        try ControllerOperationValidation.validateOpenURL(raw)
    }

    func openURL(_ urlString: String) async throws {
        try await client(for: .console).openURL(urlString)
    }

    func typeText(_ text: String) async throws {
        try await client(for: .console).typeText(text)
    }

    func showAlert(title: String, message: String) async throws {
        try await client(for: .console).showAlert(title: title, message: message)
    }

    func showToast(_ text: String) async throws {
        try await client(for: .console).showToast(text)
    }

    func showBanner(_ text: String, seconds: Double) async throws {
        try await client(for: .console).playEffect(.banner(text: text, seconds: seconds))
    }

    func speak(_ text: String, pitch: Double?, rate: Double?) async throws {
        try await client(for: .console).playEffect(.say(text: text, pitch: pitch, rate: rate))
    }

    func playSound(id: UInt32) async throws {
        try await client(for: .console).playEffect(.sound(id: id))
    }

    func flashScreen(times: Int, hexColor: String) async throws {
        try await client(for: .console).playEffect(.flash(times: times, hexColor: hexColor))
    }

    func spook(_ text: String) async throws {
        try await client(for: .console).playEffect(.spook(text: text))
    }

    func runScript(_ jsonString: String) async throws {
        _ = try client(for: .automation)
        guard services.featureContext.connected else {
            throw RemoteConsoleError.unavailable(.notConnected)
        }
        let actions = try RelayAutomationScript.parse(jsonString)
        if actions.contains(where: { if case .launch = $0 { return true }; return false }) {
            _ = try client(for: .console)
        }
        let peerGeneration = controlGeneration()
        let task = Task { @MainActor [weak self] in
            guard let self else { throw RemoteConsoleError.controlInterrupted }
            try await self.execute(actions, peerGeneration: peerGeneration)
        }
        // Abort any in-flight sleep the instant the peer disconnects, loses
        // control, or is replaced — even if `control` is still briefly open
        // and `controlGeneration` has not advanced yet.
        var interrupted = false
        let observation = services.$featureContext
            .dropFirst()
            .sink { [weak self] context in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !context.connected ||
                        !self.services.availability(of: .automation).isAvailable ||
                        self.controlGeneration() != peerGeneration {
                        interrupted = true
                        task.cancel()
                    }
                }
            }
        defer { observation.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError where interrupted {
            throw RemoteConsoleError.controlInterrupted
        }
    }

    func respring() async throws {
        try await client(for: .respring).respring()
    }

    // MARK: - Client-side lease-bound automation script execution

    private struct HeldKey: Hashable {
        let page: Int
        let usage: Int
    }

    private func execute(_ actions: [RelayAutomationScript.Action], peerGeneration: UInt64) async throws {
        var heldContacts: [Int: (Double, Double)] = [:]
        var heldKeys: Set<HeldKey> = []
        defer {
            // Only release onto the exact originating peer while still connected;
            // if the peer disconnected or was replaced, the device tears down its
            // held state and we must never leak releases onto a replacement peer.
            if services.featureContext.connected, controlGeneration() == peerGeneration {
                for (finger, point) in heldContacts {
                    _ = sendControl(.touch(phase: 2, finger: finger, x: point.0, y: point.1), peerGeneration)
                }
                for key in heldKeys {
                    _ = sendControl(.key(page: key.page, usage: key.usage, down: false), peerGeneration)
                }
            }
        }

        func ensureActive() throws {
            try Task.checkCancellation()
            guard services.featureContext.connected, controlGeneration() == peerGeneration else {
                throw RemoteConsoleError.controlInterrupted
            }
            if case let .unavailable(block) = services.availability(of: .automation) {
                throw RemoteConsoleError.unavailable(block)
            }
        }

        func emitTouch(phase: Int, finger: Int, x: Double, y: Double) throws {
            try ensureActive()
            guard sendControl(.touch(phase: phase, finger: finger, x: x, y: y), peerGeneration) else {
                throw RemoteConsoleError.controlInterrupted
            }
            if phase == 0 || phase == 1 {
                heldContacts[finger] = (x, y)
            } else if phase == 2 {
                heldContacts.removeValue(forKey: finger)
            }
        }

        func emitKey(page: Int, usage: Int, down: Int, trackHeld: Bool = true) throws {
            try ensureActive()
            let message: ControlMessage = down == 2
                ? .keyTap(page: page, usage: usage)
                : .key(page: page, usage: usage, down: down == 1)
            guard sendControl(message, peerGeneration) else {
                throw RemoteConsoleError.controlInterrupted
            }
            guard trackHeld, page != 0xF0, page != 0xF1, page != 0xF2 else { return }
            let key = HeldKey(page: page, usage: usage)
            if down == 1 {
                heldKeys.insert(key)
            } else if down == 0 {
                heldKeys.remove(key)
            }
        }

        func pause(_ seconds: TimeInterval) async throws {
            guard seconds > 0 else { return }
            try ensureActive()
            try await sleep(seconds)
            try ensureActive()
        }

        for action in actions {
            try ensureActive()
            switch action {
            case let .wait(seconds):
                try await pause(seconds)
            case let .input(phase, finger, x, y):
                try emitTouch(phase: phase, finger: finger, x: x, y: y)
            case let .inputKey(page, usage, down):
                try emitKey(page: page, usage: usage, down: down)
            case let .key(page, usage, down):
                try emitKey(page: page, usage: usage, down: down)
                try await pause(0.05)
            case let .tap(x, y):
                try emitTouch(phase: 0, finger: 0, x: x, y: y)
                try await pause(0.05)
                try emitTouch(phase: 2, finger: 0, x: x, y: y)
                try await pause(0.07)
            case let .swipe(x1, y1, x2, y2, seconds):
                let steps = 12
                let stepDelay = seconds / Double(steps)
                try emitTouch(phase: 0, finger: 0, x: x1, y: y1)
                for step in 1..<steps {
                    try await pause(stepDelay)
                    let f = Double(step) / Double(steps)
                    try emitTouch(phase: 1, finger: 0, x: x1 + (x2 - x1) * f, y: y1 + (y2 - y1) * f)
                }
                try await pause(stepDelay)
                try emitTouch(phase: 2, finger: 0, x: x2, y: y2)
                try await pause(0.05)
            case let .type(text):
                // Iterate UTF-8 ASCII bytes directly (like LAN `schedule_type`)
                // so CRLF (`\r\n`) is not collapsed into a multi-scalar Character
                // that `HIDKeyboard.stroke(for:)` would skip.
                for byte in text.utf8 where byte < 0x80 {
                    guard let stroke = HIDKeyboard.stroke(for: Character(UnicodeScalar(byte))) else { continue }
                    if stroke.requiresShift {
                        try emitKey(page: HIDKeyboard.page, usage: HIDKeyboard.leftShift, down: 1)
                    }
                    try emitKey(page: HIDKeyboard.page, usage: stroke.usage, down: 2)
                    if stroke.requiresShift {
                        try emitKey(page: HIDKeyboard.page, usage: HIDKeyboard.leftShift, down: 0)
                    }
                    try await pause(0.014)
                }
                try await pause(0.05)
            case let .button(button):
                switch button {
                case .home:
                    try emitKey(page: 0x0C, usage: 0x40, down: 1)
                    try await pause(0.07)
                    try emitKey(page: 0x0C, usage: 0x40, down: 0)
                    try await pause(0.13)
                case .lock:
                    try emitKey(page: 0x0C, usage: 0x30, down: 1)
                    try await pause(0.07)
                    try emitKey(page: 0x0C, usage: 0x30, down: 0)
                    try await pause(0.13)
                case .volumeUp:
                    try emitKey(page: 0x0C, usage: 0xE9, down: 1)
                    try await pause(0.07)
                    try emitKey(page: 0x0C, usage: 0xE9, down: 0)
                    try await pause(0.13)
                case .volumeDown:
                    try emitKey(page: 0x0C, usage: 0xEA, down: 1)
                    try await pause(0.07)
                    try emitKey(page: 0x0C, usage: 0xEA, down: 0)
                    try await pause(0.13)
                case .controlCenter:
                    try emitKey(page: 0xF0, usage: 1, down: 1, trackHeld: false)
                    try await pause(0.20)
                case .notificationCenter:
                    try emitKey(page: 0xF0, usage: 2, down: 1, trackHeld: false)
                    try await pause(0.20)
                }
            case let .launch(bundleID):
                try await client(for: .console).launchApp(bundleID: bundleID)
                try await pause(0.8)
            }
        }
    }
}

/// Validates and parses the `/v1/script` JSON action plan (`core/input/ScriptValidation.h`)
/// for client-side execution over relay `control` + `controller-operations`.
enum RelayAutomationScript {
    enum Button: String, Sendable {
        case home
        case lock
        case volumeUp = "volup"
        case volumeDown = "voldn"
        case controlCenter = "cc"
        case notificationCenter = "shade"
    }

    enum Action: Equatable, Sendable {
        case wait(seconds: TimeInterval)
        case input(phase: Int, finger: Int, x: Double, y: Double)
        case inputKey(page: Int, usage: Int, down: Int)
        case key(page: Int, usage: Int, down: Int)
        case tap(x: Double, y: Double)
        case swipe(x1: Double, y1: Double, x2: Double, y2: Double, seconds: TimeInterval)
        case type(text: String)
        case button(Button)
        case launch(bundleID: String)
    }

    private static let maxActions = 10_000
    private static let maxTotalSeconds: TimeInterval = 3_600

    static func parse(_ raw: String) throws -> [Action] {
        let data = try DeviceConsoleValidation.validateScriptJSON(raw)
        let parsed = try JSONSerialization.jsonObject(with: data, options: [])
        let entries: [Any]
        if let dict = parsed as? [String: Any], let array = dict["actions"] as? [Any] {
            entries = array
        } else if let array = parsed as? [Any] {
            entries = array
        } else {
            throw DeviceConsoleInputError.invalidScript("Expected a JSON object with an \"actions\" array or a JSON array.")
        }
        guard !entries.isEmpty, entries.count <= maxActions else {
            throw DeviceConsoleInputError.invalidScript("Script must contain between 1 and \(maxActions) actions.")
        }

        var result: [Action] = []
        result.reserveCapacity(entries.count)
        var estimatedSeconds: TimeInterval = 0

        for entry in entries {
            guard let object = entry as? [String: Any],
                  let type = object["type"] as? String else {
                throw DeviceConsoleInputError.invalidScript("Each action must be an object with a \"type\" string.")
            }
            switch type {
            case "wait":
                let ms = try number(object["ms"], min: 0, max: 600_000, field: "wait.ms")
                estimatedSeconds += ms / 1_000.0
                result.append(.wait(seconds: ms / 1_000.0))
            case "tap":
                let x = try number(object["x"], min: 0, max: 1, field: "tap.x")
                let y = try number(object["y"], min: 0, max: 1, field: "tap.y")
                estimatedSeconds += 0.12
                result.append(.tap(x: x, y: y))
            case "swipe":
                let x1 = try number(object["x1"], min: 0, max: 1, field: "swipe.x1")
                let y1 = try number(object["y1"], min: 0, max: 1, field: "swipe.y1")
                let x2 = try number(object["x2"], min: 0, max: 1, field: "swipe.x2")
                let y2 = try number(object["y2"], min: 0, max: 1, field: "swipe.y2")
                let ms: Double
                if let rawMS = object["ms"] {
                    ms = try number(rawMS, min: 0, max: 60_000, field: "swipe.ms")
                } else {
                    ms = 300
                }
                let seconds = (ms > 0 ? ms : 300) / 1_000.0
                estimatedSeconds += seconds + 0.05
                result.append(.swipe(x1: x1, y1: y1, x2: x2, y2: y2, seconds: seconds))
            case "input":
                let phase = try integer(object["phase"], min: 0, max: 2, field: "input.phase")
                let finger = try integer(object["id"], min: 0, max: 9, field: "input.id")
                let x = try number(object["x"], min: 0, max: 1, field: "input.x")
                let y = try number(object["y"], min: 0, max: 1, field: "input.y")
                result.append(.input(phase: phase, finger: finger, x: x, y: y))
            case "input_key", "key":
                let page: Int
                if let rawPage = object["p"] {
                    page = try integer(rawPage, min: 0, max: 65_535, field: "\(type).p")
                } else {
                    page = HIDKeyboard.page
                }
                let usage = try integer(object["u"], min: 0, max: 65_535, field: "\(type).u")
                let down: Int
                if let rawDown = object["d"] {
                    down = try integer(rawDown, min: 0, max: 2, field: "\(type).d")
                } else {
                    down = 2
                }
                if type == "key" {
                    estimatedSeconds += 0.05
                    result.append(.key(page: page, usage: usage, down: down))
                } else {
                    result.append(.inputKey(page: page, usage: usage, down: down))
                }
            case "type":
                guard let text = object["text"] as? String, text.utf8.count <= 4_096 else {
                    throw DeviceConsoleInputError.invalidScript("type.text must be a string of at most 4096 bytes.")
                }
                estimatedSeconds += Double(text.utf16.count) * 0.1 + 0.05
                result.append(.type(text: text))
            case "button":
                guard let name = object["name"] as? String, let button = Button(rawValue: name) else {
                    throw DeviceConsoleInputError.invalidScript("Unsupported button name in script.")
                }
                estimatedSeconds += 0.2
                result.append(.button(button))
            case "launch":
                guard let bundle = object["bundle"] as? String, !bundle.isEmpty, bundle.utf8.count <= 255 else {
                    throw DeviceConsoleInputError.invalidScript("launch.bundle must be a non-empty bundle identifier.")
                }
                let validated = try ControllerOperationValidation.validateBundleID(bundle)
                estimatedSeconds += 0.8
                result.append(.launch(bundleID: validated))
            default:
                throw DeviceConsoleInputError.invalidScript("Unsupported script action \"\(type)\".")
            }
            guard estimatedSeconds <= maxTotalSeconds else {
                throw DeviceConsoleInputError.invalidScript("Script duration exceeds the 1-hour limit.")
            }
        }
        return result
    }

    private static func number(_ raw: Any?, min: Double, max: Double, field: String) throws -> Double {
        guard let nsNumber = raw as? NSNumber,
              CFGetTypeID(nsNumber) != CFBooleanGetTypeID() else {
            throw DeviceConsoleInputError.invalidScript("\(field) must be a number.")
        }
        let value = nsNumber.doubleValue
        guard value.isFinite, value >= min, value <= max else {
            throw DeviceConsoleInputError.invalidScript("\(field) is out of range.")
        }
        return value
    }

    private static func integer(_ raw: Any?, min: Int, max: Int, field: String) throws -> Int {
        let value = try number(raw, min: Double(min), max: Double(max), field: field)
        guard value.rounded(.towardZero) == value else {
            throw DeviceConsoleInputError.invalidScript("\(field) must be an integer.")
        }
        return Int(value)
    }
}
