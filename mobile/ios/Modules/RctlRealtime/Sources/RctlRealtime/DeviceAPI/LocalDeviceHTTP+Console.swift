@preconcurrency import Foundation

// MARK: - Console Models

/// Device hardware, OS and status snapshot returned by `GET /v1/deviceinfo`.
public struct DeviceInfo: Equatable, Sendable {
    public var name: String?
    public var model: String?
    public var modelID: String?
    public var ios: String?
    public var build: String?
    public var battery: String?
    public var batteryState: String?
    public var brightness: Double?
    public var cpu: String?
    public var memory: String?
    public var storage: String?
    public var uptime: String?
    public var udid: String?
    public var serial: String?
    public var imei: String?

    public init(
        name: String? = nil,
        model: String? = nil,
        modelID: String? = nil,
        ios: String? = nil,
        build: String? = nil,
        battery: String? = nil,
        batteryState: String? = nil,
        brightness: Double? = nil,
        cpu: String? = nil,
        memory: String? = nil,
        storage: String? = nil,
        uptime: String? = nil,
        udid: String? = nil,
        serial: String? = nil,
        imei: String? = nil
    ) {
        self.name = name
        self.model = model
        self.modelID = modelID
        self.ios = ios
        self.build = build
        self.battery = battery
        self.batteryState = batteryState
        self.brightness = brightness.flatMap(Self.validatedUnitInterval)
        self.cpu = cpu
        self.memory = memory
        self.storage = storage
        self.uptime = uptime
        self.udid = udid
        self.serial = serial
        self.imei = imei
    }

    static func validatedUnitInterval(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }

    static func boundedText(_ raw: String?, limit: Int = 256) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }
}

extension DeviceInfo: Decodable {
    private enum CodingKeys: String, CodingKey {
        case name, model, modelID = "model_id", ios, build
        case battery, batteryState = "battery_state", brightness
        case cpu, memory, storage, uptime, udid, serial, imei
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .name))
        model = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .model))
        modelID = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .modelID))
        ios = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .ios))
        build = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .build))
        battery = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .battery))
        batteryState = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .batteryState))
        brightness = (try container.decodeIfPresent(Double.self, forKey: .brightness)).flatMap(Self.validatedUnitInterval)
        cpu = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .cpu))
        memory = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .memory))
        storage = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .storage))
        uptime = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .uptime))
        udid = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .udid))
        serial = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .serial))
        imei = Self.boundedText(try container.decodeIfPresent(String.self, forKey: .imei))
    }
}

/// Output volume status returned by `GET /v1/audio_output?status=1`.
public struct DeviceAudioOutputInfo: Equatable, Sendable, Decodable {
    public var deviceEnabled: Bool?
    public var volume: Double?

    public init(deviceEnabled: Bool? = nil, volume: Double? = nil) {
        self.deviceEnabled = deviceEnabled
        self.volume = volume.flatMap(DeviceInfo.validatedUnitInterval)
    }

    private enum CodingKeys: String, CodingKey {
        case deviceEnabled = "device"
        case volume
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceEnabled = try container.decodeIfPresent(Bool.self, forKey: .deviceEnabled)
        volume = (try container.decodeIfPresent(Double.self, forKey: .volume)).flatMap(DeviceInfo.validatedUnitInterval)
    }
}

/// Daemon-gathered diagnostics returned by `GET /v1/diagnostics`.
public struct DeviceDiagnostics: Equatable, Sendable {
    public struct Field: Equatable, Sendable, Identifiable {
        public let id: String
        public let label: String
        public let value: String

        public init(id: String? = nil, label: String, value: String) {
            self.label = label
            self.value = value
            self.id = id ?? label
        }
    }

    public struct Category: Equatable, Sendable, Identifiable {
        public let id: String
        public let title: String
        public let fields: [Field]

        public init(id: String? = nil, title: String, fields: [Field]) {
            self.title = title
            self.fields = fields
            self.id = id ?? title
        }
    }

    public static let maxCategories = 64
    public static let maxFieldsPerCategory = 128

    public var categories: [Category]

    public init(categories: [Category]) {
        self.categories = categories
    }
}

extension DeviceDiagnostics: Decodable {
    private struct WireField: Decodable {
        let label: String?
        let value: String?
    }

    private struct WireCategory: Decodable {
        let title: String?
        let fields: [WireField]?
    }

    private enum CodingKeys: String, CodingKey { case categories }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let wireCategories = try container.decode([WireCategory].self, forKey: .categories)
        var parsed: [Category] = []
        parsed.reserveCapacity(min(wireCategories.count, Self.maxCategories))
        for (catIndex, cat) in wireCategories.prefix(Self.maxCategories).enumerated() {
            guard let title = DeviceInfo.boundedText(cat.title, limit: 128) else { continue }
            var fields: [Field] = []
            for (fieldIndex, field) in (cat.fields ?? []).prefix(Self.maxFieldsPerCategory).enumerated() {
                guard let label = DeviceInfo.boundedText(field.label, limit: 128) else { continue }
                let value = DeviceInfo.boundedText(field.value, limit: 512) ?? "-"
                fields.append(Field(id: "\(catIndex):\(fieldIndex):\(label)", label: label, value: value))
            }
            parsed.append(Category(id: "\(catIndex):\(title)", title: title, fields: fields))
        }
        categories = parsed
    }
}

/// One installed application returned by `GET /v1/apps`.
public struct DeviceApp: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

struct WireDeviceApp: Decodable {
    let id: String?
    let name: String?
}

extension DeviceApp {
    /// Bounded, de-duplicated apps from untrusted device JSON.
    static func validated(_ raw: [WireDeviceApp]) -> [DeviceApp] {
        var seen = Set<String>()
        var result: [DeviceApp] = []
        result.reserveCapacity(min(raw.count, DeviceConsoleValidation.maxApps))
        for item in raw.prefix(DeviceConsoleValidation.maxApps) {
            guard let id = DeviceInfo.boundedText(item.id, limit: DeviceConsoleValidation.maxBundleLength),
                  let name = DeviceInfo.boundedText(item.name, limit: 256),
                  seen.insert(id).inserted else { continue }
            result.append(DeviceApp(id: id, name: name))
        }
        return result
    }
}

// MARK: - Console Input Validation

public enum DeviceConsoleInputError: LocalizedError, Equatable, Sendable {
    case emptyInput(String)
    case inputTooLong(String, limit: Int)
    case invalidURL(String)
    case invalidColor
    case invalidScript(String)
    /// Text with a character `input.text` cannot type (relay sessions).
    case unsupportedText
    case invalidValue(String)

    public var errorDescription: String? {
        switch self {
        case let .emptyInput(field): return "\(field) cannot be empty."
        case let .inputTooLong(field, limit): return "\(field) must be at most \(limit) bytes."
        case let .invalidURL(reason): return reason
        case .invalidColor: return "Flash color must be a 6-digit hex value."
        case let .invalidScript(reason): return reason
        case .unsupportedText: return "Over the relay, only characters on a US keyboard can be typed."
        case let .invalidValue(reason): return reason
        }
    }
}

public enum DeviceConsoleValidation {
    public static let maxBundleLength = 255
    public static let maxURLLength = 1023
    public static let maxTypeLength = 4095
    public static let maxAlertTitleLength = 255
    public static let maxAlertMessageLength = 1023
    public static let maxToastLength = 1023
    public static let maxFXTextLength = 2047
    public static let maxScriptBytes = 64 * 1024
    public static let maxApps = 2000

    private static let blockedURLSchemes: Set<String> = ["javascript", "data", "blob", "vbscript", "file"]

    /// Validates a user-provided URL before sending it to `/v1/openurl`.
    /// Accepts `http`/`https` URLs with a non-empty host and standard app
    /// schemes (e.g. `prefs:`, `mailto:`, `tel:`), rejecting control
    /// characters, empty/blocked schemes, and overlong values.
    public static func validateOpenURL(_ raw: String, maximumBytes: Int = maxURLLength) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DeviceConsoleInputError.emptyInput("URL") }
        guard trimmed.utf8.count <= maximumBytes else {
            throw DeviceConsoleInputError.inputTooLong("URL", limit: maximumBytes)
        }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw DeviceConsoleInputError.invalidURL("URL cannot contain control characters.")
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty else {
            throw DeviceConsoleInputError.invalidURL("Enter a full URL with a scheme, such as https://example.com.")
        }
        guard !blockedURLSchemes.contains(scheme) else {
            throw DeviceConsoleInputError.invalidURL("The \(scheme): scheme is not allowed.")
        }
        if scheme == "http" || scheme == "https" {
            guard let host = components.host, !host.isEmpty else {
                throw DeviceConsoleInputError.invalidURL("Web URLs must include a host name.")
            }
        }
        guard URL(string: trimmed) != nil else {
            throw DeviceConsoleInputError.invalidURL("Enter a valid URL.")
        }
        return trimmed
    }

    /// Validates a JSON macro script before sending it to `POST /v1/script`.
    public static func validateScriptJSON(_ raw: String) throws -> Data {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DeviceConsoleInputError.emptyInput("Script") }
        let data = Data(trimmed.utf8)
        guard data.count <= maxScriptBytes else {
            throw DeviceConsoleInputError.inputTooLong("Script", limit: maxScriptBytes)
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw DeviceConsoleInputError.invalidScript("Script must be valid JSON.")
        }
        let actions: [Any]
        if let dict = parsed as? [String: Any], let array = dict["actions"] as? [Any] {
            actions = array
        } else if let array = parsed as? [Any] {
            actions = array
        } else {
            throw DeviceConsoleInputError.invalidScript("Expected a JSON object with an \"actions\" array or a JSON array.")
        }
        guard !actions.isEmpty else {
            throw DeviceConsoleInputError.invalidScript("Script must contain at least one action.")
        }
        for entry in actions {
            guard let object = entry as? [String: Any],
                  let type = object["type"] as? String,
                  !type.isEmpty else {
                throw DeviceConsoleInputError.invalidScript("Each action must be an object with a \"type\" string.")
            }
        }
        return data
    }

    public static func validateBundleID(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DeviceConsoleInputError.emptyInput("Bundle identifier") }
        guard trimmed.utf8.count <= maxBundleLength else {
            throw DeviceConsoleInputError.inputTooLong("Bundle identifier", limit: maxBundleLength)
        }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw DeviceConsoleInputError.invalidURL("Bundle identifier cannot contain control characters.")
        }
        return trimmed
    }

    public static func validateHexColor(_ raw: String) throws -> String {
        let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .lowercased()
        guard stripped.count == 6,
              stripped.unicodeScalars.allSatisfy({
                  ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x61 && $0.value <= 0x66)
              }) else {
            throw DeviceConsoleInputError.invalidColor
        }
        return stripped
    }

    static func validateBounded(_ raw: String, field: String, limit: Int, allowEmpty: Bool = false) throws -> String {
        if !allowEmpty && raw.isEmpty {
            throw DeviceConsoleInputError.emptyInput(field)
        }
        guard raw.utf8.count <= limit else {
            throw DeviceConsoleInputError.inputTooLong(field, limit: limit)
        }
        return raw
    }

    static func formatDecimal(_ value: Double, places: Int = 3) -> String {
        String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

// MARK: - LocalDeviceHTTP Console Endpoints

extension LocalDeviceHTTP {
    public func deviceInfo() async throws -> DeviceInfo {
        try await json(DeviceInfo.self, LocalDeviceRequest(.get, "/v1/deviceinfo", responseLimit: 128 * 1024))
    }

    public func audioOutputInfo() async throws -> DeviceAudioOutputInfo {
        try await json(
            DeviceAudioOutputInfo.self,
            LocalDeviceRequest(.get, "/v1/audio_output", query: [("status", "1")], responseLimit: 16 * 1024)
        )
    }

    public func setBrightness(_ value: Double) async throws {
        guard value.isFinite else { throw LocalDeviceAPIError.invalidResponse }
        let clamped = min(max(value, 0), 1)
        let formatted = DeviceConsoleValidation.formatDecimal(clamped, places: 3)
        try await perform(LocalDeviceRequest(.get, "/v1/brightness", query: [("v", formatted)]))
    }

    public func diagnostics() async throws -> DeviceDiagnostics {
        try await json(DeviceDiagnostics.self, LocalDeviceRequest(.get, "/v1/diagnostics", responseLimit: 512 * 1024))
    }

    public func apps() async throws -> [DeviceApp] {
        let raw = try await json([WireDeviceApp].self, LocalDeviceRequest(.get, "/v1/apps", responseLimit: 1 << 20))
        return DeviceApp.validated(raw)
    }

    public func launchApp(bundleID: String) async throws {
        let validated = try DeviceConsoleValidation.validateBundleID(bundleID)
        try await perform(LocalDeviceRequest(.get, "/v1/launch", query: [("bundle", validated)]))
    }

    public func openURL(_ urlString: String) async throws {
        let validated = try DeviceConsoleValidation.validateOpenURL(urlString)
        try await perform(LocalDeviceRequest(.get, "/v1/openurl", query: [("url", validated)]))
    }

    public func typeText(_ text: String) async throws {
        let validated = try DeviceConsoleValidation.validateBounded(
            text, field: "Text", limit: DeviceConsoleValidation.maxTypeLength
        )
        try await perform(LocalDeviceRequest(.get, "/v1/type", query: [("text", validated)]))
    }

    public func showAlert(title: String, message: String) async throws {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty || !trimmedMessage.isEmpty else {
            throw DeviceConsoleInputError.emptyInput("Title or message")
        }
        let validTitle = try DeviceConsoleValidation.validateBounded(
            trimmedTitle, field: "Alert title", limit: DeviceConsoleValidation.maxAlertTitleLength, allowEmpty: true
        )
        let validMessage = try DeviceConsoleValidation.validateBounded(
            trimmedMessage, field: "Alert message", limit: DeviceConsoleValidation.maxAlertMessageLength, allowEmpty: true
        )
        try await perform(LocalDeviceRequest(.get, "/v1/alert", query: [("title", validTitle), ("message", validMessage)]))
    }

    public func showToast(_ text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let validated = try DeviceConsoleValidation.validateBounded(
            trimmed, field: "Toast message", limit: DeviceConsoleValidation.maxToastLength
        )
        try await perform(LocalDeviceRequest(.get, "/v1/toast", query: [("text", validated)]))
    }

    public func showBanner(_ text: String, seconds: Double = 4) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let validated = try DeviceConsoleValidation.validateBounded(
            trimmed, field: "Banner text", limit: DeviceConsoleValidation.maxFXTextLength
        )
        let clampedSecs = seconds.isFinite ? min(max(seconds, 1), 30) : 4
        let secsStr = DeviceConsoleValidation.formatDecimal(clampedSecs, places: 1)
        try await perform(LocalDeviceRequest(.get, "/v1/banner", query: [("text", validated), ("secs", secsStr)]))
    }

    public func speak(_ text: String, pitch: Double? = nil, rate: Double? = nil) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let validated = try DeviceConsoleValidation.validateBounded(
            trimmed, field: "Speech text", limit: DeviceConsoleValidation.maxFXTextLength
        )
        var query: [(String, String)] = [("text", validated)]
        if let pitch, pitch.isFinite {
            query.append(("pitch", DeviceConsoleValidation.formatDecimal(min(max(pitch, 0.25), 2.0), places: 2)))
        }
        if let rate, rate.isFinite {
            query.append(("rate", DeviceConsoleValidation.formatDecimal(min(max(rate, 0.1), 1.0), places: 2)))
        }
        try await perform(LocalDeviceRequest(.get, "/v1/say", query: query))
    }

    public func playSound(id: UInt32 = 1304) async throws {
        try await perform(LocalDeviceRequest(.get, "/v1/sound", query: [("id", String(id))]))
    }

    public func flashScreen(times: Int = 8, hexColor: String = "ff0000") async throws {
        let clampedTimes = min(max(times, 1), 20)
        let color = try DeviceConsoleValidation.validateHexColor(hexColor)
        try await perform(LocalDeviceRequest(.get, "/v1/flash", query: [("times", String(clampedTimes)), ("color", color)]))
    }

    public func spook(_ text: String = "I SEE YOU") async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? "I SEE YOU" : trimmed
        let validated = try DeviceConsoleValidation.validateBounded(
            value, field: "Spook text", limit: DeviceConsoleValidation.maxFXTextLength
        )
        try await perform(LocalDeviceRequest(.get, "/v1/spook", query: [("text", validated)]))
    }

    public func runScript(_ jsonString: String) async throws {
        let payload = try DeviceConsoleValidation.validateScriptJSON(jsonString)
        try await perform(
            LocalDeviceRequest(.post, "/v1/script", body: payload, contentType: "application/json", responseLimit: 16 * 1024)
        )
    }

    public func respring() async throws {
        struct Body: Encodable { let token: String }
        let token = try await confirmationToken(action: "respring", target: "SpringBoard")
        let request = try LocalDeviceRequest.json("/v1/respring", body: Body(token: token), responseLimit: 16 * 1024)
        try await perform(request)
    }
}
