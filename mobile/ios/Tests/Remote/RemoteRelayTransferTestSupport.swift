import CryptoKit
import Foundation
import RctlProtocol
import RctlRealtime
@testable import Rctl

/// An in-memory device behind both relay controller channels for the tool
/// services: it records every operation, answers the transfer operations
/// from `objects`, streams their bytes as v2 frames, collects uploads and
/// acks them, and issues confirmation tokens. Anything else goes to
/// `responder` (JSON of `result`, `error:<code>`, or nil to stay pending).
final class RemoteFakeTransferDevice: ControllerOperationsTransport, ControllerTransferTransport, @unchecked Sendable {
    struct Request {
        let op: String
        let args: [String: Any]
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "remote-fake-transfer-device")
    weak var operations: ControllerOperationsClient?
    weak var transfers: ControllerTransferClient?

    private var recorded: [Request] = []
    private var objects: [String: Data] = [:]
    private var nextNumber: UInt32 = 1
    private var nextToken = 1
    private var reads: [String: (number: UInt32, data: Data)] = [:]
    private var uploads: [String: (number: UInt32, path: String, size: Int, data: Data)] = [:]
    private var uploadHandles: [UInt32: String] = [:]
    private(set) var committed: [String: Data] = [:]
    var responder: (@Sendable (Request) -> String?)?
    /// Codes `files.upload.begin` answers in order before it accepts.
    var beginRefusals: [String] = []

    static func make(_ responder: (@Sendable (Request) -> String?)? = nil)
        -> (operations: ControllerOperationsClient, transfers: ControllerTransferClient, device: RemoteFakeTransferDevice) {
        let device = RemoteFakeTransferDevice()
        device.responder = responder
        let operations = ControllerOperationsClient(transport: device)
        let transfers = ControllerTransferClient(operations: operations, transport: device)
        device.operations = operations
        device.transfers = transfers
        return (operations, transfers, device)
    }

    func setObject(_ data: Data, for key: String) {
        lock.withLock { objects[key] = data }
    }

    var requests: [Request] { lock.withLock { recorded } }
    var operationNames: [String] { requests.map(\.op) }

    // MARK: Operations

    func sendControllerOperation(_ request: Data) -> ControllerOperationsSendResult {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.uint64Value,
              let op = object["op"] as? String,
              let args = object["args"] as? [String: Any] else { return .closed }
        let entry = Request(op: op, args: args)
        lock.withLock { recorded.append(entry) }
        let answer = self.answer(entry)
        guard let answer else { return .sent }
        let reply = answer.hasPrefix("error:")
            ? #"{"id":\#(id),"error":"\#(answer.dropFirst(6))"}"#
            : #"{"id":\#(id),"result":\#(answer)}"#
        queue.async { [weak self] in
            self?.operations?.receive(Data(reply.utf8))
            if let handle = Self.streamAfter(answer) { self?.stream(handle) }
        }
        return .sent
    }

    private static func streamAfter(_ answer: String) -> String? {
        guard answer.hasPrefix(#"{"transfer":"read-"#) else { return nil }
        let start = answer.index(answer.startIndex, offsetBy: #"{"transfer":""#.count)
        guard let end = answer[start...].firstIndex(of: "\"") else { return nil }
        return String(answer[start..<end])
    }

    private func answer(_ request: Request) -> String? {
        let args = request.args
        switch request.op {
        case "confirmation.issue":
            return lock.withLock {
                defer { nextToken += 1 }
                return #"{"token":"tok-\#(nextToken)","expires_in":30}"#
            }
        case "files.open", "media.original", "media.preview", "screen.snapshot", "camera.snapshot", "capture.download":
            let key = Self.key(request)
            return lock.withLock {
                guard let data = objects[key] else { return "error:not_found" }
                let number = nextNumber
                nextNumber += 1
                let handle = "read-\(number)"
                reads[handle] = (number, data)
                return #"{"transfer":"\#(handle)","transfer_num":\#(number),"size":\#(data.count),"name":"object","etag":"e"}"#
            }
        case "transfer.finish":
            let handle = args["transfer"] as? String ?? ""
            return lock.withLock {
                guard let read = reads.removeValue(forKey: handle) else { return "error:unknown_transfer" }
                return #"{"size":\#(read.data.count),"sha256":"\#(Self.sha256(read.data))"}"#
            }
        case "transfer.cancel", "files.upload.cancel":
            return #"{"ok":true}"#
        case "files.upload.begin":
            if let refusal = lock.withLock({ beginRefusals.isEmpty ? nil : beginRefusals.removeFirst() }) {
                return "error:\(refusal)"
            }
            let path = args["path"] as? String ?? ""
            let size = (args["size"] as? NSNumber)?.intValue ?? 0
            return lock.withLock {
                let number = nextNumber
                nextNumber += 1
                let handle = "upload-\(number)"
                uploads[handle] = (number, path, size, Data())
                uploadHandles[number] = handle
                return #"{"transfer":"\#(handle)","transfer_num":\#(number),"offset":0,"size":\#(size),"name":"n"}"#
            }
        case "files.upload.commit":
            let handle = args["transfer"] as? String ?? ""
            return lock.withLock {
                guard let upload = uploads.removeValue(forKey: handle) else { return "error:unknown_transfer" }
                guard upload.data.count == upload.size, Self.sha256(upload.data) == args["sha256"] as? String else {
                    return "error:integrity_mismatch"
                }
                committed[upload.path] = upload.data
                return #"{"ok":true,"path":"\#(upload.path)"}"#
            }
        default:
            return responder?(request) ?? #"{"ok":true}"#
        }
    }

    private static func key(_ request: Request) -> String {
        switch request.op {
        case "files.open": "file:\(request.args["path"] as? String ?? "")"
        case "media.original": "original:\(request.args["id"] as? String ?? "")"
        case "media.preview": "\(request.args["rendition"] as? String ?? "preview"):\(request.args["id"] as? String ?? "")"
        case "camera.snapshot": "camera.snapshot:\(request.args["position"] as? String ?? "")"
        case "capture.download": "capture:\(request.args["kind"] as? String ?? "")"
        default: request.op
        }
    }

    private func stream(_ handle: String) {
        guard let read = lock.withLock({ reads[handle] }) else { return }
        var offset = 0
        repeat {
            let count = min(16_384, read.data.count - offset)
            let frame = ControllerTransferFrame.data(number: read.number, offset: UInt64(offset),
                                                     payload: read.data.subdata(in: offset..<offset + count),
                                                     eof: offset + count == read.data.count)
            transfers?.receive(frame.encoded())
            offset += count
        } while offset < read.data.count
    }

    // MARK: Transfer channel

    func controllerTransferBufferedAmount() -> UInt64? { 0 }

    func sendControllerTransferFrame(_ frame: Data) -> ControllerOperationsSendResult {
        let bytes = [UInt8](frame.prefix(16))
        let number = bytes[2..<6].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let ack: Data? = lock.withLock {
            guard bytes[1] & 2 == 0, let handle = uploadHandles[number], var upload = uploads[handle] else { return nil }
            upload.data.append(frame.dropFirst(16))
            uploads[handle] = upload
            guard bytes[1] & 1 != 0 else { return nil }
            return ControllerTransferFrame(flags: .ack, number: number, offset: UInt64(upload.data.count)).encoded()
        }
        if let ack { queue.async { [weak self] in self?.transfers?.receive(ack) } }
        return .sent
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension RemoteRelayTestContext {
    /// Every channel a current device opens on the screen peer, with the
    /// transfer feature advertised.
    static func transferRelay(scopes: Set<String> = allScopes, showsCamera: Bool = false,
                              transferOpen: Bool = true) -> RemoteFeatureContext {
        var context = relay(scopes: scopes, showsCamera: showsCamera)
        context.deviceFeatures = features.union(["files.streaming", "media.library", "destructive.confirmation",
                                                 ControllerOperationsContract.transferFeature])
        if transferOpen && !showsCamera { context.channels[ControllerOperationsContract.transferChannel] = .open }
        return context
    }

    @MainActor
    static func transferServices(_ operations: ControllerOperationsClient, _ transfers: ControllerTransferClient,
                                 context: RemoteFeatureContext = transferRelay()) -> RemoteDeviceServices {
        RemoteDeviceServices(http: nil, operations: operations, transfers: transfers, realtime: RctlRealtimeSession { _ in },
                             deviceName: "Lab iPad", featureContext: context)
    }
}
