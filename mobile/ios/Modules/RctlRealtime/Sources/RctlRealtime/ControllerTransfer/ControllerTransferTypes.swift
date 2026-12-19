import Foundation
import RctlProtocol

/// The `controller-transfer` DataChannel, or an in-memory peer in tests and
/// the debug demo. Both calls come from any thread and must not block.
public protocol ControllerTransferTransport: AnyObject, Sendable {
    /// Sends one binary frame. Nothing is queued when the result is not `.sent`.
    func sendControllerTransferFrame(_ frame: Data) -> ControllerOperationsSendResult
    /// Bytes waiting in the channel's send buffer, or nil while the channel
    /// is not open.
    func controllerTransferBufferedAmount() -> UInt64?
}

/// The two recordings `capture.download` exports.
public enum ControllerCaptureKind: String, Sendable {
    case microphone
    case camera
}

/// An object a transfer-opening operation streams to this phone.
public enum ControllerTransferSource: Equatable, Sendable {
    /// `files.open`: any readable file outside the protected paths.
    case file(path: String)
    /// `media.original`: a Photos asset's original resource.
    case mediaOriginal(id: String)
    /// `media.preview`: the bounded JPEG rendition (or the thumbnail).
    case mediaPreview(id: String, thumbnail: Bool)
    /// `screen.snapshot`: a full-resolution PNG of the screen.
    case screenSnapshot
    /// `camera.snapshot`: a JPEG still from the foreground camera.
    case cameraSnapshot(DeviceCameraPosition)
    /// `capture.download`: this session's finished recording.
    case capture(ControllerCaptureKind)

    var operation: String {
        switch self {
        case .file: "files.open"
        case .mediaOriginal: "media.original"
        case .mediaPreview: "media.preview"
        case .screenSnapshot: "screen.snapshot"
        case .cameraSnapshot: "camera.snapshot"
        case .capture: "capture.download"
        }
    }

    /// Opened again at the bytes already stored, with the first opening's
    /// `etag`, after the channel was lost.
    var resumable: Bool {
        switch self {
        case .file, .mediaOriginal: true
        default: false
        }
    }

    /// Opened again from the start after the channel was lost: the same
    /// object, read again. Snapshots are new captures and are not repeated
    /// behind the person's back.
    var restartable: Bool {
        switch self {
        case .mediaPreview, .capture: true
        default: false
        }
    }

    func arguments(offset: UInt64, etag: String?) -> ControllerOperationArguments {
        var arguments: ControllerOperationArguments
        switch self {
        case let .file(path): arguments = ["path": .string(path)]
        case let .mediaOriginal(id): arguments = ["id": .string(id)]
        case let .mediaPreview(id, thumbnail): return ["id": .string(id), "rendition": .string(thumbnail ? "thumb" : "preview")]
        case .screenSnapshot: return [:]
        case let .cameraSnapshot(position): return ["position": .string(position.rawValue)]
        case let .capture(kind): return ["kind": .string(kind.rawValue)]
        }
        if offset > 0 { arguments["offset"] = .integer(Int64(offset)) }
        if let etag { arguments["etag"] = .string(etag) }
        return arguments
    }
}

/// What a transfer-opening operation returns:
/// `{transfer, transfer_num, size, name, etag}` (uploads: `offset` instead
/// of `etag`). Validated before any frame is accepted for it.
struct ControllerTransferTicket: Equatable, Sendable, Decodable {
    let transfer: String
    let number: UInt32
    let size: UInt64
    let name: String
    let etag: String?
    let offset: UInt64

    private enum CodingKeys: String, CodingKey {
        case transfer, number = "transfer_num", size, name, etag, offset
    }

    init(transfer: String, number: UInt32, size: UInt64, name: String, etag: String?, offset: UInt64 = 0) {
        self.transfer = transfer
        self.number = number
        self.size = size
        self.name = name
        self.etag = etag
        self.offset = offset
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        transfer = try container.decode(String.self, forKey: .transfer)
        number = try container.decode(UInt32.self, forKey: .number)
        size = try container.decode(UInt64.self, forKey: .size)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        etag = try container.decodeIfPresent(String.self, forKey: .etag)
        offset = try container.decodeIfPresent(UInt64.self, forKey: .offset) ?? 0
        guard !transfer.isEmpty, transfer.utf8.count <= 64, number != 0,
              size <= WireLimits.fileSizeIntegerMax, offset <= size,
              name.utf8.count <= 255, !name.contains("\u{0}"),
              (etag?.utf8.count ?? 0) <= 128 else {
            throw DecodingError.dataCorruptedError(forKey: .transfer, in: container, debugDescription: "Out of range.")
        }
    }
}

/// A finished, verified download.
public struct ControllerDownloadResult: Equatable, Sendable {
    public let size: UInt64
    /// The device's name for the object. Data, never a local path.
    public let name: String
    /// Lowercase hex SHA-256 of the whole object, checked against the bytes
    /// stored on this phone.
    public let sha256: String
    public let etag: String?
}

/// A committed upload.
public struct ControllerUploadResult: Equatable, Sendable {
    /// The device path the file was linked to.
    public let path: String
    public let size: UInt64
}

/// Why a transfer did not finish.
public enum ControllerTransferError: Error, Equatable, Sendable {
    /// The device refused, or a frame broke the contract (`offset_mismatch`,
    /// `size_mismatch`, `invalid_frame`, …). Also an error frame's code.
    case refused(ControllerOperationErrorCode)
    /// The opening, finishing or committing operation failed.
    case operation(ControllerOperationError)
    /// The transfer channel is not open, or did not come back in time.
    case channelClosed
    /// The bytes stored here do not match the device's SHA-256 or size.
    case integrityMismatch
    /// The object is larger than the caller accepts.
    case tooLarge(UInt64)
    /// Bytes arrived faster than this phone could store them, beyond the
    /// bounded receive backlog.
    case receiveOverrun
    /// Nothing moved for longer than the stall timeout.
    case stalled
    /// A local file could not be read or written.
    case localFile

    /// The contract code behind the failure, when there is one.
    public var code: ControllerOperationErrorCode? {
        switch self {
        case let .refused(code): code
        case let .operation(error): error.code
        default: nil
        }
    }
}

extension ControllerTransferError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .refused(code): Self.message(for: code)
        case let .operation(error): error.errorDescription
        case .channelClosed: "The connection to the device closed before the transfer finished."
        case .integrityMismatch: "The file arrived damaged. Try again."
        case .tooLarge: "The file is too large to transfer to this phone."
        case .receiveOverrun: "This phone could not store the file fast enough. Try again."
        case .stalled: "The transfer stopped making progress."
        case .localFile: "This phone could not read or store the file."
        }
    }

    static func message(for code: ControllerOperationErrorCode) -> String {
        switch code {
        case .transferLimit: "Too many transfers are running. Try again when one finishes."
        case .uploadInProgress: "Another upload to this device is still running."
        case .etagMismatch: "The file changed on the device while it was transferred."
        case .integrityMismatch: "The file arrived damaged. Try again."
        case .fileUnavailable: "The device could not read this file."
        case .offsetMismatch, .sizeMismatch, .invalidFrame, .unknownTransfer:
            "The transfer was interrupted. Try again."
        default: ControllerOperationError.message(for: code)
        }
    }
}

/// Size bounds for objects a relay controller downloads, the same ones the
/// LAN client applies, so a relay reply is never trusted more than the same
/// data over HTTP.
public enum ControllerTransferBounds {
    public static let screenshotBytes = UInt64(LocalDeviceHTTP.maximumScreenshotBytes)
    public static let cameraStillBytes = UInt64(LocalDeviceHTTP.maximumStillPhotoBytes)
    public static let cameraRecordingBytes = UInt64(LocalDeviceHTTP.maximumCameraRecordingBytes)
}
