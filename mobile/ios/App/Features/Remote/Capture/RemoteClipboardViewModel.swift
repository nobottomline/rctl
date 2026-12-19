import Combine
import Foundation
import RctlRealtime

@MainActor
final class RemoteClipboardViewModel: ObservableObject {
    static let maxSendBytes = LocalDeviceHTTP.maximumClipboardSendBytes

    @Published private(set) var deviceText = ""
    @Published var draftText = "" {
        didSet {
            if errorMessage != nil { errorMessage = nil }
        }
    }
    @Published private(set) var isLoading = false
    @Published private(set) var isSending = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var availability: RemoteFeatureAvailability

    let deviceName: String

    private let services: RemoteDeviceServices
    private let clipboardService: (any RemoteClipboardServicing)?
    private let phonePasteboard: any RemotePhonePasteboard

    private var contextObservation: AnyCancellable?
    private var fetchTask: Task<Void, Never>?
    private var sendTask: Task<Bool, Never>?
    private var isCleanedUp = false

    init(
        services: RemoteDeviceServices,
        clipboardService: (any RemoteClipboardServicing)?,
        phonePasteboard: any RemotePhonePasteboard = SystemRemotePhonePasteboard.shared
    ) {
        self.services = services
        self.clipboardService = clipboardService
        self.phonePasteboard = phonePasteboard
        self.deviceName = services.deviceName
        self.availability = services.availability(of: RemoteCapability.clipboard)

        contextObservation = services.$featureContext.sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let next = self.services.availability(of: RemoteCapability.clipboard)
                if next != self.availability {
                    self.availability = next
                }
            }
        }
        services.onInvalidate { [weak self] in
            MainActor.assumeIsolated {
                self?.cleanup()
            }
        }
    }

    deinit {
        fetchTask?.cancel()
        sendTask?.cancel()
    }

    var utf8ByteCount: Int { draftText.utf8.count }
    /// 64 KB on a local network, 32 KB over the relay.
    var sendLimitBytes: Int { clipboardService?.maximumSendBytes ?? Self.maxSendBytes }
    var isOverLimit: Bool { utf8ByteCount > sendLimitBytes }
    var canSendDraft: Bool {
        availability.isAvailable && !isSending && !draftText.isEmpty && !isOverLimit
    }
    var canCopyToPhone: Bool {
        !draftText.isEmpty || !deviceText.isEmpty
    }

    func cleanup() {
        guard !isCleanedUp else { return }
        isCleanedUp = true
        contextObservation = nil
        fetchTask?.cancel(); fetchTask = nil
        sendTask?.cancel(); sendTask = nil
    }

    func refresh() {
        guard !isCleanedUp, availability.isAvailable, let clipboardService else { return }
        fetchTask?.cancel()
        isLoading = true
        errorMessage = nil
        fetchTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isLoading = false }
            do {
                let content = try await clipboardService.fetchClipboardContent()
                guard !Task.isCancelled else { return }
                self.deviceText = content.text
                self.draftText = content.text
                if content.truncated {
                    let limit = max(1, self.sendLimitBytes / 1_024)
                    self.errorMessage = "The device clipboard holds more text. This shows the first \(limit) KB."
                }
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Explicitly writes the current clipboard text to this phone's `UIPasteboard`.
    @discardableResult
    func copyToPhone() -> Bool {
        let value = draftText.isEmpty ? deviceText : draftText
        guard !value.isEmpty else {
            errorMessage = "Device clipboard is empty."
            return false
        }
        phonePasteboard.writeString(value)
        errorMessage = nil
        return true
    }

    /// Explicitly reads this phone's `UIPasteboard` and sends it to the remote device.
    func sendFromPhone() async -> Bool {
        guard !isCleanedUp, availability.isAvailable else { return false }
        guard let value = phonePasteboard.readString(), !value.isEmpty else {
            errorMessage = "This device's clipboard has no text to send."
            return false
        }
        draftText = value
        return await send(text: value)
    }

    /// Sends the edited draft text to the remote device.
    func sendDraft() async -> Bool {
        await send(text: draftText)
    }

    private func send(text: String) async -> Bool {
        guard !isCleanedUp, availability.isAvailable, let clipboardService else { return false }
        do {
            let payload = try LocalDeviceHTTP.validateClipboardText(text)
            guard payload.count <= sendLimitBytes else { throw DeviceClipboardError.tooLarge(limitBytes: sendLimitBytes) }
        } catch {
            errorMessage = error.localizedDescription
            return false
        }

        sendTask?.cancel()
        isSending = true
        errorMessage = nil

        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            defer {
                self.isSending = false
                self.sendTask = nil
            }
            do {
                try await clipboardService.sendClipboard(text)
                guard !Task.isCancelled else { return false }
                self.deviceText = text
                return true
            } catch is CancellationError {
                return false
            } catch {
                self.errorMessage = error.localizedDescription
                return false
            }
        }
        sendTask = task
        return await task.value
    }
}
