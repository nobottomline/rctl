import Foundation

/// Error codes of `protocol/controller-operations.json`. A test keeps this
/// list equal to the generated `ControllerOperationsContract.errors`.
public enum ControllerOperationErrorCode: String, CaseIterable, Sendable {
    case invalidRequest = "invalid_request"
    case requestTooLarge = "request_too_large"
    case unknownOperation = "unknown_operation"
    case permissionDenied = "permission_denied"
    case operationUnavailable = "operation_unavailable"
    case invalidArgument = "invalid_argument"
    case unsupportedText = "unsupported_text"
    case busy
    case rateLimited = "rate_limited"
    case accessEnded = "access_ended"
    case invalidConfirmation = "invalid_confirmation"
    case confirmationRequired = "confirmation_required"
    case invalidOrExpiredConfirmation = "invalid_or_expired_confirmation"
    case resourceInUse = "resource_in_use"
    case notOwned = "not_owned"
    case cameraNotLive = "camera_not_live"
    case streamViewerActive = "stream_viewer_active"
    case deviceUnavailable = "device_unavailable"
    case deviceTimeout = "device_timeout"
    case captureFailed = "capture_failed"
    case operationFailed = "operation_failed"
    case responseTooLarge = "response_too_large"
    case responseUnavailable = "response_unavailable"
    case invalidFrame = "invalid_frame"
    case transferLimit = "transfer_limit"
    case uploadInProgress = "upload_in_progress"
    case unknownTransfer = "unknown_transfer"
    case offsetMismatch = "offset_mismatch"
    case etagMismatch = "etag_mismatch"
    case sizeMismatch = "size_mismatch"
    case integrityMismatch = "integrity_mismatch"
    case protectedPath = "protected_path"
    case outsideUserArea = "outside_user_area"
    case notFound = "not_found"
    case targetExists = "target_exists"
    case insufficientSpace = "insufficient_space"
    case fileUnavailable = "file_unavailable"
    case protectedPackage = "protected_package"
    case terminalAlreadyOpen = "terminal_already_open"
    case terminalNotOpen = "terminal_not_open"
    case terminalLimit = "terminal_limit"
}

/// Why a controller operation did not produce a result.
public enum ControllerOperationError: Error, Equatable, Sendable {
    /// A contract refusal. The device sent it, or the client applied the same
    /// rule before sending (unknown operation, reserved argument, request
    /// size, in-flight and rate limits).
    case refused(ControllerOperationErrorCode)
    /// A code this build does not know, from a newer device.
    case unrecognized(String)
    /// The operations channel is not open, or closed before the reply.
    case channelClosed
    /// The channel's send buffer is full; nothing was sent.
    case congested
    /// No reply arrived in time. The device may still complete the action.
    case timedOut
    /// The reply did not match the contract (types, shape or size).
    case invalidReply

    /// The contract code, when there is one.
    public var code: ControllerOperationErrorCode? {
        if case let .refused(code) = self { return code }
        return nil
    }
}

extension ControllerOperationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .refused(code): Self.message(for: code)
        case .unrecognized: "The device could not complete the action."
        case .channelClosed: "The connection to the device closed. Reconnect and try again."
        case .congested: "The connection is congested. Try again in a moment."
        case .timedOut: "The device did not answer in time."
        case .invalidReply: "The device sent a reply this app cannot read."
        }
    }

    static func message(for code: ControllerOperationErrorCode) -> String {
        switch code {
        case .invalidRequest, .invalidArgument: "The device did not accept these values."
        case .requestTooLarge: "The request is too large to send."
        case .unknownOperation, .operationUnavailable: "The device software does not support this over the relay."
        case .permissionDenied: "This controller is not allowed to do that."
        case .unsupportedText: "Only characters on a US keyboard can be typed over the relay."
        case .busy: "The device is busy. Try again in a moment."
        case .rateLimited: "Too many requests. Try again in a moment."
        case .accessEnded: "Access to the device ended. Reconnect to continue."
        case .invalidConfirmation, .confirmationRequired, .invalidOrExpiredConfirmation:
            "The confirmation expired. Try again."
        case .resourceInUse: "Another session is using this on the device."
        case .notOwned: "Another session controls this on the device."
        case .cameraNotLive: "No camera is running on the device."
        case .streamViewerActive: "A local viewer is setting the stream quality right now."
        case .deviceUnavailable: "The device did not respond."
        case .deviceTimeout: "The device did not answer in time."
        case .captureFailed: "The device could not start capturing."
        case .responseTooLarge, .responseUnavailable: "The device reply was too large to send."
        case .protectedPath: "This file is protected."
        case .outsideUserArea: "Changes outside /var/mobile need terminal access and a confirmation."
        case .protectedPackage: "This package is protected."
        case .notFound: "It no longer exists on the device."
        case .targetExists: "A file with this name already exists."
        case .insufficientSpace: "The device is out of storage."
        case .operationFailed, .invalidFrame, .transferLimit, .uploadInProgress, .unknownTransfer,
             .offsetMismatch, .etagMismatch, .sizeMismatch, .integrityMismatch, .fileUnavailable,
             .terminalAlreadyOpen, .terminalNotOpen, .terminalLimit:
            "The device could not complete the action."
        }
    }
}
