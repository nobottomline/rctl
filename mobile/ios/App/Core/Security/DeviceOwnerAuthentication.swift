import Foundation
import LocalAuthentication

enum DeviceOwnerAuthenticationResult: Equatable, Sendable {
    /// The owner confirmed, or the phone has no passcode and the caller did
    /// not require one (the gate adds nothing then).
    case authorized
    /// The user or the system cancelled. Abort without a message.
    case cancelled
    /// Biometrics and passcode could not confirm. The message says why.
    case failed(String)
}

/// Biometrics or passcode at the point of use, before an action that creates
/// a secret, grants access or changes a device. A local safeguard against
/// casual use of an unlocked phone; the relay does not enforce it.
@MainActor
protocol DeviceOwnerAuthenticating: AnyObject {
    /// `reason` completes "rctl needs to …" in the system prompt, e.g.
    /// "approve “Hall iPad”". With `requiringPasscode`, a phone without a
    /// passcode is refused instead of passing: root-equivalent actions over
    /// the relay (terminal, writes outside /var/mobile) must not open on a
    /// phone anyone can pick up.
    func authenticate(reason: String, requiringPasscode: Bool) async -> DeviceOwnerAuthenticationResult
}

extension DeviceOwnerAuthenticating {
    func authenticate(reason: String) async -> DeviceOwnerAuthenticationResult {
        await authenticate(reason: reason, requiringPasscode: false)
    }
}

/// LocalAuthentication with `.deviceOwnerAuthentication` (biometrics with
/// passcode fallback). A fresh context per prompt, so one approval never
/// covers a later action. Cancelling the calling task dismisses the system
/// prompt and resolves to `.cancelled`.
@MainActor
final class LocalDeviceOwnerAuthentication: DeviceOwnerAuthenticating {
    private let makeContext: @MainActor () -> LAContext

    init(makeContext: @escaping @MainActor () -> LAContext = { LAContext() }) {
        self.makeContext = makeContext
    }

    func authenticate(reason: String, requiringPasscode: Bool) async -> DeviceOwnerAuthenticationResult {
        let context = makeContext()
        var availability: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &availability) else {
            return Self.result(for: availability, requiringPasscode: requiringPasscode)
        }
        guard !Task.isCancelled else { return .cancelled }
        let prompt = PromptContext(context)
        let outcome: (Bool, NSError?) = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                prompt.context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
                    continuation.resume(returning: (success, error as NSError?))
                }
            }
        } onCancel: {
            // Ends the evaluation with `appCancel`, which resumes the continuation.
            prompt.context.invalidate()
        }
        if Task.isCancelled { return .cancelled }
        return outcome.0 ? .authorized : Self.result(for: outcome.1, requiringPasscode: requiringPasscode)
    }

    nonisolated static func result(for error: NSError?, requiringPasscode: Bool = false) -> DeviceOwnerAuthenticationResult {
        guard let error, error.domain == LAError.errorDomain, let code = LAError.Code(rawValue: error.code) else {
            return .failed("This phone could not confirm it is you. Try again.")
        }
        switch code {
        case .passcodeNotSet:
            return requiringPasscode
                ? .failed("Set a passcode on this phone first. Root access over the relay needs it.")
                : .authorized
        case .userCancel, .appCancel, .systemCancel, .userFallback:
            return .cancelled
        case .biometryLockout:
            return .failed("Face ID or Touch ID is locked. Unlock the phone with its passcode, then try again.")
        case .authenticationFailed:
            return .failed("This phone could not confirm it is you. Try again.")
        default:
            return .failed("This phone could not confirm it is you. Try again.")
        }
    }
}

/// `LAContext.invalidate()` may be called from any thread; the cancellation
/// handler runs wherever the task was cancelled.
private final class PromptContext: @unchecked Sendable {
    let context: LAContext
    init(_ context: LAContext) { self.context = context }
}

#if DEBUG
/// Fixed answers for unit and UI tests (`--rctl-device-auth=allow|deny|cancel`).
@MainActor
final class StubDeviceOwnerAuthentication: DeviceOwnerAuthenticating {
    var result: DeviceOwnerAuthenticationResult
    private(set) var reasons: [String] = []

    init(result: DeviceOwnerAuthenticationResult = .authorized) {
        self.result = result
    }

    private(set) var requiredPasscode: [Bool] = []

    func authenticate(reason: String, requiringPasscode: Bool) async -> DeviceOwnerAuthenticationResult {
        reasons.append(reason)
        requiredPasscode.append(requiringPasscode)
        return result
    }
}
#endif
