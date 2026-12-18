import Foundation
import RctlRealtime
import UIKit

protocol RemoteClipboardServicing: Sendable {
    func fetchClipboard() async throws -> String
    func sendClipboard(_ text: String) async throws
}

final class LiveRemoteClipboardService: RemoteClipboardServicing {
    private let http: LocalDeviceHTTP

    init(http: LocalDeviceHTTP) {
        self.http = http
    }

    func fetchClipboard() async throws -> String {
        try await http.clipboardText()
    }

    func sendClipboard(_ text: String) async throws {
        try await http.setClipboardText(text)
    }
}

actor DemoRemoteClipboardService: RemoteClipboardServicing {
    private var storedText: String

    init(initialText: String = "https://example.invalid/notes") {
        self.storedText = initialText
    }

    func fetchClipboard() async throws -> String {
        storedText
    }

    func sendClipboard(_ text: String) async throws {
        _ = try LocalDeviceHTTP.validateClipboardText(text)
        storedText = text
    }
}

/// Explicit-action abstraction over the local phone's `UIPasteboard.general`.
/// Never read on view load; called only when the user taps Copy or Paste & send.
@MainActor
protocol RemotePhonePasteboard: AnyObject {
    func readString() -> String?
    func writeString(_ value: String)
}

@MainActor
final class SystemRemotePhonePasteboard: RemotePhonePasteboard {
    static let shared = SystemRemotePhonePasteboard()
    private let pasteboard: UIPasteboard

    init(pasteboard: UIPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func readString() -> String? {
        pasteboard.string
    }

    func writeString(_ value: String) {
        pasteboard.string = value
    }
}
