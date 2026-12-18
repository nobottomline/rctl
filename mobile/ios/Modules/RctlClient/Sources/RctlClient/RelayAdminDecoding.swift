import Foundation

// Relay administration responses come from a separately deployed relay that
// may be older or newer than this app. Decoding is deliberately forgiving:
// unknown fields are ignored, missing or mistyped optional values fall back,
// unknown enum strings are kept as `.unrecognized`, and one malformed row
// never hides a whole list. Identity fields (`id`) stay required, because a
// row the app cannot address cannot be acted on.

/// A string enum from the relay that never fails to decode.
public protocol RelayAdminValue: RawRepresentable, Hashable, Sendable, Codable where RawValue == String {
    init(rawValue: String)
}

extension KeyedDecodingContainer {
    /// The value, or `fallback` when it is missing, null or of another type.
    func lenient<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }

    /// The value, or nil when it is missing, null or of another type.
    func lenient<T: Decodable>(_ key: Key) -> T? {
        try? decodeIfPresent(T.self, forKey: key)
    }

    /// Rows that decode; malformed ones are skipped.
    func lenientList<T: Decodable>(_ key: Key) -> [T] {
        (try? decodeIfPresent(LossyList<T>.self, forKey: key))?.elements ?? []
    }

    /// Non-empty trimmed text, or nil.
    func lenientText(_ key: Key) -> String? {
        guard let value = (try? decodeIfPresent(String.self, forKey: key)) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Decodes the elements that are valid and skips the rest.
struct LossyList<Element: Decodable>: Decodable {
    var elements: [Element]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        if let count = container.count { elements.reserveCapacity(count) }
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else if (try? container.decode(SkippedElement.self)) == nil {
                // A failed decode does not advance the container; stop rather than spin.
                break
            }
        }
        self.elements = elements
    }

    private struct SkippedElement: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

/// Envelope for endpoints that answer `{"ok": true, ...}` with nothing the
/// app needs. Any JSON object counts as accepted when the status was 2xx,
/// with or without `ok`; a body that is not a JSON object fails to decode.
/// An empty body is accepted before decoding (`RelayAdminClient.acknowledge`).
struct RelayAdminAcknowledgement: Decodable {
    var ok: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = container.lenient(.ok, true)
    }

    private enum CodingKeys: String, CodingKey { case ok }
}
