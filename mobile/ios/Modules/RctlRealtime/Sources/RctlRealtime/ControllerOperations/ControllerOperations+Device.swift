import Foundation
import RctlProtocol

// Typed Stage 1 operations for the `screen.view` and `device.control` scopes.
// Arguments are checked against the device's rules
// (core/net/ControllerDispatcher.cpp) before anything is sent, so a refusal
// is explained locally; the device checks them again. Replies reuse the LAN
// models and their bounds, so a relay reply is never trusted more than the
// same data over HTTP.

/// The shared screen encoder's profile (`screen.quality.get` / `.set`).
public struct ControllerScreenQuality: Equatable, Sendable, Decodable {
    public let scale: Double
    public let fps: Int
    public let bitrate: Int
    /// A local `/stream` viewer configures the encoder; `set` is refused.
    public let streamViewerActive: Bool

    public init(scale: Double, fps: Int, bitrate: Int, streamViewerActive: Bool) {
        self.scale = scale
        self.fps = fps
        self.bitrate = bitrate
        self.streamViewerActive = streamViewerActive
    }

    private enum CodingKeys: String, CodingKey {
        case scale, fps, bitrate, streamViewerActive = "stream_viewer_active"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scale = try container.decode(Double.self, forKey: .scale)
        fps = try container.decode(Int.self, forKey: .fps)
        bitrate = try container.decode(Int.self, forKey: .bitrate)
        streamViewerActive = try container.decodeIfPresent(Bool.self, forKey: .streamViewerActive) ?? false
        guard scale.isFinite, scale > 0, scale <= 1, (1...240).contains(fps), (1...100_000_000).contains(bitrate) else {
            throw DecodingError.dataCorruptedError(forKey: .scale, in: container, debugDescription: "Out of range.")
        }
    }
}

/// SpringBoard's interface orientation state (`device.orientation.*`).
public struct ControllerOrientationState: Equatable, Sendable, Decodable {
    public let supported: Bool
    public let locked: Bool
    /// 0 follows the sensor, 1…4 is the locked orientation.
    public let orientation: Int

    public init(supported: Bool, locked: Bool, orientation: Int) {
        self.supported = supported
        self.locked = locked
        self.orientation = orientation
    }

    private enum CodingKeys: String, CodingKey { case supported, locked, orientation }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        supported = try container.decodeIfPresent(Bool.self, forKey: .supported) ?? false
        locked = try container.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        orientation = try container.decodeIfPresent(Int.self, forKey: .orientation) ?? 0
        guard (0...4).contains(orientation) else {
            throw DecodingError.dataCorruptedError(forKey: .orientation, in: container, debugDescription: "Out of range.")
        }
    }
}

/// The device pasteboard as `clipboard.read` returns it.
public struct ControllerClipboardText: Equatable, Sendable, Decodable {
    public let text: String
    /// The device holds more than the reply carries.
    public let truncated: Bool
    /// UTF-8 size of the whole device pasteboard.
    public let bytes: Int

    public init(text: String, truncated: Bool, bytes: Int) {
        self.text = text
        self.truncated = truncated
        self.bytes = bytes
    }

    private enum CodingKeys: String, CodingKey { case text, truncated, bytes }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        bytes = try container.decodeIfPresent(Int.self, forKey: .bytes) ?? text.utf8.count
        guard bytes >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .bytes, in: container, debugDescription: "Negative size.")
        }
    }
}

/// One `device.fx` effect.
public enum ControllerDeviceEffect: Equatable, Sendable {
    /// `pitch` 0–2 and `rate` 0–1; nil keeps the voice default.
    case say(text: String, pitch: Double?, rate: Double?)
    case sound(id: UInt32)
    case flash(times: Int, hexColor: String)
    case banner(text: String, seconds: Double)
    case spook(text: String)
}

/// Device argument rules for typed relay operations.
public enum ControllerOperationValidation {
    public static let typedTextBytes = WireLimits.controllerTextBytes
    public static let clipboardBytes = WireLimits.controllerClipboardBytes
    public static let maxBundleBytes = 256
    public static let maxURLBytes = 2_048
    public static let maxAlertTitleBytes = 256
    public static let maxAlertMessageBytes = 1_024
    public static let maxNoticeBytes = 1_024
    public static let maxPackageIDBytes = 160
    public static let maxPathBytes = 1_023

    /// `input.text` types through the US layout: printable ASCII, tab and
    /// line breaks. Anything else is refused as a whole, never dropped.
    public static func isTypable(_ text: String) -> Bool {
        text.utf8.allSatisfy { ($0 >= 0x20 && $0 <= 0x7E) || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
    }

    public static func validateTypedText(_ text: String) throws -> String {
        guard !text.isEmpty else { throw DeviceConsoleInputError.emptyInput("Text") }
        guard isTypable(text) else { throw DeviceConsoleInputError.unsupportedText }
        guard text.utf8.count <= typedTextBytes else {
            throw DeviceConsoleInputError.inputTooLong("Text", limit: typedTextBytes)
        }
        return text
    }

    public static func validateBundleID(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DeviceConsoleInputError.emptyInput("Bundle identifier") }
        guard trimmed.utf8.count <= maxBundleBytes else {
            throw DeviceConsoleInputError.inputTooLong("Bundle identifier", limit: maxBundleBytes)
        }
        guard trimmed.utf8.allSatisfy({ isASCIIAlphanumeric($0) || $0 == 0x2E || $0 == 0x2D || $0 == 0x5F }) else {
            throw DeviceConsoleInputError.invalidValue("Bundle identifiers use letters, digits, dots, hyphens and underscores.")
        }
        return trimmed
    }

    /// The LAN rules plus the device's relay rules: no credentials in the
    /// authority and at most 2048 bytes.
    public static func validateOpenURL(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maxURLBytes else { throw DeviceConsoleInputError.inputTooLong("URL", limit: maxURLBytes) }
        let valid = try DeviceConsoleValidation.validateOpenURL(trimmed, maximumBytes: maxURLBytes)
        guard !valid.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            throw DeviceConsoleInputError.invalidURL("URLs cannot contain spaces.")
        }
        if let colon = valid.firstIndex(of: ":"), valid[valid.index(after: colon)...].hasPrefix("//") {
            let authorityStart = valid.index(colon, offsetBy: 3)
            let authority = valid[authorityStart...].prefix { !"/?#".contains($0) }
            guard !authority.contains("@") else {
                throw DeviceConsoleInputError.invalidURL("Remove the user name or password from the URL.")
            }
        }
        return valid
    }

    public static func validatePackageID(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxPackageIDBytes,
              trimmed.utf8.allSatisfy({ isASCIIAlphanumeric($0) || $0 == 0x2E || $0 == 0x2B || $0 == 0x2D || $0 == 0x5F }) else {
            throw DeviceSystemInputError.invalidPackageID
        }
        return trimmed
    }

    public static func validateAbsolutePath(_ raw: String) throws -> String {
        let path = try DeviceSystemValidation.validateDevicePath(raw)
        guard path.utf8.count <= maxPathBytes else { throw DeviceSystemInputError.invalidFilePath }
        return path
    }

    static func bounded(_ text: String, field: String, minimum: Int, maximum: Int) throws -> String {
        guard text.utf8.count >= minimum else { throw DeviceConsoleInputError.emptyInput(field) }
        guard text.utf8.count <= maximum else { throw DeviceConsoleInputError.inputTooLong(field, limit: maximum) }
        guard !text.contains("\u{0}") else { throw DeviceConsoleInputError.invalidValue("\(field) cannot contain null characters.") }
        return text
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }
}

// MARK: - Pages

/// `{<items>, total, next}`: as many entries as fit the reply, then the
/// cursor of the next page or null.
private struct Page<Item: Decodable>: Decodable {
    let items: [Item]
    let next: Int?

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init(_ value: String) { stringValue = value }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = (decoder.userInfo[pageItemsKey] as? String) ?? "items"
        items = try container.decode([Item].self, forKey: Key(name))
        next = try container.decodeIfPresent(Int.self, forKey: Key("next"))
    }
}

private let pageItemsKey = CodingUserInfoKey(rawValue: "rctl.page.items")!

private struct PageBox<Item: Decodable>: Decodable {
    let result: Page<Item>
}

extension ControllerOperationsClient {
    /// Pages are requested one after another (each counts toward the rate
    /// window) until `next` is null or `maximumItems` are collected. A
    /// cursor that does not advance is an invalid reply, never a loop.
    func collectPages<Item: Decodable>(_ operation: String, _ arguments: ControllerOperationArguments = [:],
                                       itemsKey: String, as item: Item.Type, maximumItems: Int,
                                       maximumPages: Int = 400) async throws -> [Item] {
        var cursor = 0
        var collected: [Item] = []
        var pages = 0
        while true {
            try Task.checkCancellation()
            var request = arguments
            request["cursor"] = .integer(Int64(cursor))
            let result = try await perform(operation, request, retryingBusy: true)
            let decoder = JSONDecoder()
            decoder.userInfo[pageItemsKey] = itemsKey
            let page: Page<Item>
            do { page = try decoder.decode(PageBox<Item>.self, from: result.reply).result }
            catch { throw ControllerOperationError.invalidReply }
            collected.append(contentsOf: page.items.prefix(max(0, maximumItems - collected.count)))
            pages += 1
            guard let next = page.next, collected.count < maximumItems else { return collected }
            guard next > cursor, pages < maximumPages else { throw ControllerOperationError.invalidReply }
            cursor = next
        }
    }
}

// MARK: - screen.view

public extension ControllerOperationsClient {
    func deviceInfo() async throws -> DeviceInfo {
        try await perform("device.info", as: DeviceInfo.self, retryingBusy: true)
    }

    func diagnostics() async throws -> DeviceDiagnostics {
        try await perform("device.diagnostics", as: DeviceDiagnostics.self, timeout: 20, retryingBusy: true)
    }

    func screenQuality() async throws -> ControllerScreenQuality {
        try await perform("screen.quality.get", as: ControllerScreenQuality.self, retryingBusy: true)
    }

    /// Fails with `refused(.streamViewerActive)` while a local `/stream`
    /// viewer configures the encoder.
    func setScreenQuality(_ config: DeviceQualityConfig) async throws -> ControllerScreenQuality {
        guard (0.25...1).contains(config.scale), (5...60).contains(config.fps),
              (300_000...20_000_000).contains(config.bitrate) else {
            throw DeviceConsoleInputError.invalidValue("This quality is outside what the relay accepts.")
        }
        return try await perform("screen.quality.set",
                                 ["scale": .number(config.scale), "fps": .integer(Int64(config.fps)),
                                  "bitrate": .integer(Int64(config.bitrate))],
                                 as: ControllerScreenQuality.self)
    }
}

// MARK: - device.control

public extension ControllerOperationsClient {
    /// Types printable US-ASCII; returns the number of characters typed.
    @discardableResult
    func typeText(_ text: String) async throws -> Int {
        struct Typed: Decodable { let typed: Int }
        let valid = try ControllerOperationValidation.validateTypedText(text)
        let typed = try await perform("input.text", ["text": .string(valid)], as: Typed.self, timeout: 20)
        return typed.typed
    }

    func setBrightness(_ value: Double) async throws {
        guard value.isFinite else { throw DeviceConsoleInputError.invalidValue("Brightness must be a number.") }
        try await expectOK("device.brightness", ["value": .number(min(max(value, 0), 1))])
    }

    func orientation() async throws -> ControllerOrientationState {
        try await perform("device.orientation.get", as: ControllerOrientationState.self, retryingBusy: true)
    }

    /// 0 follows the device's sensor; 1…4 locks one orientation.
    func setOrientation(_ orientation: Int) async throws -> ControllerOrientationState {
        guard (0...4).contains(orientation) else { throw DeviceConsoleInputError.invalidValue("Unknown orientation.") }
        return try await perform("device.orientation.set", ["orientation": .integer(Int64(orientation))],
                                 as: ControllerOrientationState.self)
    }

    func apps() async throws -> [DeviceApp] {
        let raw = try await collectPages("apps.list", itemsKey: "apps", as: WireDeviceApp.self,
                                         maximumItems: DeviceConsoleValidation.maxApps)
        return DeviceApp.validated(raw)
    }

    func launchApp(bundleID: String) async throws {
        try await expectOK("apps.launch", ["bundle": .string(ControllerOperationValidation.validateBundleID(bundleID))])
    }

    func openURL(_ url: String) async throws {
        try await expectOK("apps.open_url", ["url": .string(ControllerOperationValidation.validateOpenURL(url))])
    }

    func showAlert(title: String, message: String) async throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty || !message.isEmpty else { throw DeviceConsoleInputError.emptyInput("Title or message") }
        guard !title.contains(where: \.isNewline) else {
            throw DeviceConsoleInputError.invalidValue("The alert title must be one line.")
        }
        let validTitle = try ControllerOperationValidation.bounded(
            title, field: "Alert title", minimum: 0, maximum: ControllerOperationValidation.maxAlertTitleBytes)
        let validMessage = try ControllerOperationValidation.bounded(
            message, field: "Alert message", minimum: 0, maximum: ControllerOperationValidation.maxAlertMessageBytes)
        try await expectOK("device.alert", ["title": .string(validTitle), "message": .string(validMessage)])
    }

    func showToast(_ text: String) async throws {
        let valid = try ControllerOperationValidation.bounded(
            text.trimmingCharacters(in: .whitespacesAndNewlines), field: "Toast message",
            minimum: 1, maximum: ControllerOperationValidation.maxNoticeBytes)
        try await expectOK("device.toast", ["text": .string(valid)])
    }

    func playEffect(_ effect: ControllerDeviceEffect) async throws {
        let limit = ControllerOperationValidation.maxNoticeBytes
        var arguments: ControllerOperationArguments
        switch effect {
        case let .say(text, pitch, rate):
            let valid = try ControllerOperationValidation.bounded(
                text.trimmingCharacters(in: .whitespacesAndNewlines), field: "Speech text", minimum: 1, maximum: limit)
            arguments = ["effect": "say", "text": .string(valid)]
            if let pitch, pitch.isFinite { arguments["pitch"] = .number(min(max(pitch, 0), 2)) }
            if let rate, rate.isFinite { arguments["rate"] = .number(min(max(rate, 0), 1)) }
        case let .sound(id):
            guard (1...65_535).contains(id) else { throw DeviceConsoleInputError.invalidValue("Unknown sound.") }
            arguments = ["effect": "sound", "id": .integer(Int64(id))]
        case let .flash(times, hexColor):
            let color = try DeviceConsoleValidation.validateHexColor(hexColor)
            arguments = ["effect": "flash", "times": .integer(Int64(min(max(times, 1), 20))), "color": .string(color)]
        case let .banner(text, seconds):
            let valid = try ControllerOperationValidation.bounded(
                text.trimmingCharacters(in: .whitespacesAndNewlines), field: "Banner text", minimum: 1, maximum: limit)
            let secs = seconds.isFinite ? min(max(seconds, 0.5), 30) : 4
            arguments = ["effect": "banner", "text": .string(valid), "secs": .number(secs)]
        case let .spook(text):
            let valid = try ControllerOperationValidation.bounded(
                text.trimmingCharacters(in: .whitespacesAndNewlines), field: "Spook text", minimum: 0, maximum: limit)
            arguments = ["effect": "spook", "text": .string(valid)]
        }
        try await expectOK("device.fx", arguments)
    }

    func clipboard() async throws -> ControllerClipboardText {
        try await perform("clipboard.read", as: ControllerClipboardText.self, retryingBusy: true)
    }

    /// Replaces the device pasteboard. Empty text clears it.
    func setClipboard(_ text: String) async throws {
        let valid = try ControllerOperationValidation.bounded(
            text, field: "Clipboard text", minimum: 0, maximum: ControllerOperationValidation.clipboardBytes)
        try await expectOK("clipboard.write", ["text": .string(valid)])
    }

    func audioOutput() async throws -> DeviceAudioOutputInfo {
        try await perform("audio.output.get", as: DeviceAudioOutputInfo.self, retryingBusy: true)
    }

    /// A speaker this session muted is restored when the session ends,
    /// unless someone changed it since.
    func setAudioOutput(enabled: Bool) async throws -> DeviceAudioOutputInfo {
        try await perform("audio.output.set", ["enabled": .bool(enabled)], as: DeviceAudioOutputInfo.self)
    }

    // System inventory (read-only)

    func packages() async throws -> [DevicePackage] {
        let raw = try await collectPages("system.inventory", ["kind": "packages"], itemsKey: "items",
                                         as: WirePackagesResponse.Item.self,
                                         maximumItems: DeviceSystemValidation.maxPackages)
        return DevicePackage.validated(raw)
    }

    func tweaks() async throws -> [DeviceTweak] {
        let raw = try await collectPages("system.inventory", ["kind": "tweaks"], itemsKey: "items",
                                         as: WireTweaksResponse.Item.self,
                                         maximumItems: DeviceSystemValidation.maxTweaks)
        return DeviceTweak.validated(raw)
    }

    /// Libraries loaded into `rctld`. The relay reply does not name the
    /// process; it is always the daemon.
    func dylibs() async throws -> DeviceDylibList {
        let raw = try await collectPages("system.inventory", ["kind": "dylibs"], itemsKey: "items",
                                         as: WireDylibsResponse.Item.self,
                                         maximumItems: DeviceSystemValidation.maxDylibs)
        return DeviceDylibList(process: "rctld", dylibs: DeviceDylib.validated(raw))
    }

    func packageMeta(id: String) async throws -> DevicePackageMeta {
        let valid = try ControllerOperationValidation.validatePackageID(id)
        return try await perform("system.pkg_meta", ["id": .string(valid)], as: DevicePackageMeta.self, retryingBusy: true)
    }

    func packageFiles(id: String) async throws -> [String] {
        let valid = try ControllerOperationValidation.validatePackageID(id)
        let raw = try await collectPages("system.pkg_files", ["id": .string(valid)], itemsKey: "files",
                                         as: String.self, maximumItems: DeviceSystemValidation.maxPackageFiles)
        return DeviceSystemValidation.packageFiles(raw)
    }

    func packageOwner(path: String) async throws -> String? {
        let valid = try ControllerOperationValidation.validateAbsolutePath(path)
        let reply = try await perform("system.owner", ["path": .string(valid)], as: WireOwnerResponse.self, retryingBusy: true)
        return DeviceInfo.boundedText(reply.package, limit: 255)
    }

    /// An action whose result is `{ok: true}`.
    internal func expectOK(_ operation: String, _ arguments: ControllerOperationArguments = [:],
                           timeout: TimeInterval? = nil) async throws {
        struct OK: Decodable { let ok: Bool }
        guard try await perform(operation, arguments, as: OK.self, timeout: timeout).ok else {
            throw ControllerOperationError.invalidReply
        }
    }
}
