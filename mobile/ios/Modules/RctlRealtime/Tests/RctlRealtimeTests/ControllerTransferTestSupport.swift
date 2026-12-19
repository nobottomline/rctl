import CryptoKit
@preconcurrency import Foundation
import RctlProtocol
@testable import RctlRealtime

/// An in-memory device behind both controller channels. It answers the
/// transfer operations, streams download frames from its objects, receives
/// upload frames through the same receiver rules as the device, and acks
/// them. Replies and frames are delivered in order on its own queue, like a
/// network thread. Knobs model the failures the client must survive.
final class FakeTransferDevice: ControllerOperationsTransport, ControllerTransferTransport, @unchecked Sendable {
    struct Request {
        let op: String
        let args: [String: Any]
    }

    let queue = DispatchQueue(label: "fake-transfer-device")
    private let lock = NSLock()
    weak var operations: ControllerOperationsClient?
    weak var transfers: ControllerTransferClient?

    // State (guarded by `lock`).
    private var objects: [String: Data] = [:]
    private var etags: [String: String] = [:]
    private var recorded: [Request] = []
    private var controllerFrames: [Data] = []
    private var channelOpen = true
    private var buffered: UInt64 = 0
    private var nextNumber: UInt32 = 1
    private var reads: [String: ReadState] = [:]
    private var uploadsByNumber: [UInt32: UploadState] = [:]
    private var uploadsByHandle: [String: UInt32] = [:]
    private var deviceReceiver = ControllerTransferReceiver()
    private var heldReplies: [@Sendable () -> Void] = []

    struct ReadState {
        let number: UInt32
        let key: String
        let size: UInt64
        var sent: UInt64
        var done = false
    }

    struct UploadState {
        let path: String
        let size: UInt64
        var data = Data()
        var acked: UInt64 = 0
        var failed: String?
        var eof = false
    }

    // Knobs.
    /// Frames of a download are delivered before the opening reply.
    var framesBeforeReply = false
    /// Stream only this many bytes of each download, then stop.
    var pauseAfterBytes: UInt64?
    var withholdFinish = false
    var finishDigestOverride: String?
    var extraFrameAfterEOF = false
    /// The first download skips this many bytes once (an offset gap).
    var gapOnce: UInt64?
    var errorFrameAfterBytes: (bytes: UInt64, code: String)?
    var sendAcks = true
    var sendFinalAck = true
    var ackEvery = UInt64(WireLimits.controllerTransferAckBytes)
    var commitSizeMismatches = 0
    /// Opening replies wait for `releaseReplies()`.
    var holdOpeningReplies = false
    var refuseNextOpenAsBusy = false

    func beginClosingChannel() { lock.withLock { channelOpen = false } }
    var openingReplyOverride: String?
    /// Scripted responses apply to both cancellation operations in order.
    enum CancelResponse: Sendable {
        case congested, closed, noReply, refusal(String)
    }
    var cancelResponses: [CancelResponse] = []
    /// `transfer.cancel` replies wait for `releaseCancels()`.
    var holdCancels = false
    private var heldCancels: [@Sendable () -> Void] = []
    /// Every read opening gets this transfer number.
    var forcedNumber: UInt32?
    /// Openings ignore the client's etag and report this one.
    var etagOverride: String?
    var commitedPaths: [String] = []

    func setObject(_ data: Data, for key: String, etag: String = "e1") {
        lock.withLock {
            objects[key] = data
            etags[key] = etag
        }
    }

    var requests: [Request] { lock.withLock { recorded } }
    var operationNames: [String] { requests.map(\.op) }
    var framesFromController: [Data] { lock.withLock { controllerFrames } }

    func upload(number: UInt32) -> UploadState? { lock.withLock { uploadsByNumber[number] } }
    var uploadedData: Data? { lock.withLock { uploadsByNumber.values.first?.data } }

    var isChannelOpen: Bool {
        get { lock.withLock { channelOpen } }
    }

    func setBuffered(_ value: UInt64) {
        lock.withLock { buffered = value }
        transfers?.transportBufferedAmountDidChange()
    }

    /// The channel closes, as when the peer is replaced. The device session
    /// ends with it unless `keepSession`.
    func closeChannel(keepSession: Bool = false) {
        lock.withLock {
            channelOpen = false
            if !keepSession {
                reads.removeAll()
                uploadsByNumber.removeAll()
                uploadsByHandle.removeAll()
                deviceReceiver.reset()
            }
        }
        transfers?.transportDidClose()
    }

    func openChannel() {
        lock.withLock { channelOpen = true }
        transfers?.transportDidOpen()
    }

    func releaseCancels() {
        let pending = lock.withLock { () -> [@Sendable () -> Void] in
            holdCancels = false
            defer { heldCancels.removeAll() }
            return heldCancels
        }
        queue.async { pending.forEach { $0() } }
    }

    func releaseReplies() {
        let pending = lock.withLock { () -> [@Sendable () -> Void] in
            let pending = heldReplies
            heldReplies.removeAll()
            return pending
        }
        queue.async { pending.forEach { $0() } }
    }

    /// Sends a raw frame to the client from the device's queue.
    func push(_ frame: ControllerTransferFrame) {
        let data = frame.encoded()
        queue.async { [weak self] in self?.transfers?.receive(data) }
    }

    /// Streams the rest of a paused download.
    func resumeStreaming(handle: String) {
        queue.async { [weak self] in self?.stream(handle: handle, limit: nil) }
    }

    var lastReadHandle: String? {
        lock.withLock { reads.max { $0.value.number < $1.value.number }?.key }
    }

    func waitFor(_ condition: @escaping () -> Bool, timeout: TimeInterval = 3) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw FakeOperationsPeer.WaitTimeout() }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: ControllerTransferTransport

    func controllerTransferBufferedAmount() -> UInt64? {
        lock.withLock { channelOpen ? buffered : nil }
    }

    func sendControllerTransferFrame(_ frame: Data) -> ControllerOperationsSendResult {
        lock.lock()
        guard channelOpen else {
            lock.unlock()
            return .closed
        }
        controllerFrames.append(frame)
        let outcome = deviceReceiver.accept(frame, from: .controller)
        var reply: ControllerTransferFrame?
        if case let .success(parsed) = outcome, var upload = uploadsByNumber[parsed.number] {
            if parsed.isError {
                upload.failed = parsed.errorCode?.rawValue ?? "operation_failed"
            } else {
                upload.data.append(parsed.payload)
                let written = UInt64(upload.data.count)
                if parsed.isEOF { upload.eof = true }
                if sendAcks, written - upload.acked >= ackEvery || (parsed.isEOF && sendFinalAck) {
                    upload.acked = written
                    reply = ControllerTransferFrame(flags: .ack, number: parsed.number, offset: written)
                }
            }
            uploadsByNumber[parsed.number] = upload
        } else if case let .failure(rejection) = outcome, let number = rejection.number, number != 0 {
            uploadsByNumber[number]?.failed = rejection.code.rawValue
            reply = .error(rejection.code, number: number, offset: 0)
        }
        lock.unlock()
        if let reply {
            let data = reply.encoded()
            queue.async { [weak self] in self?.transfers?.receive(data) }
        }
        return .sent
    }

    // MARK: ControllerOperationsTransport

    func sendControllerOperation(_ request: Data) -> ControllerOperationsSendResult {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.uint64Value,
              let op = object["op"] as? String,
              let args = object["args"] as? [String: Any] else { return .closed }
        let response: CancelResponse? = lock.withLock {
            recorded.append(Request(op: op, args: args))
            if refuseNextOpenAsBusy && (op == "files.open" || op == "files.upload.begin") {
                refuseNextOpenAsBusy = false
                return .refusal("busy")
            }
            guard op == "transfer.cancel" || op == "files.upload.cancel", !cancelResponses.isEmpty else { return nil }
            return cancelResponses.removeFirst()
        }
        switch response {
        case .congested: return .congested
        case .closed: return .closed
        case .noReply: return .sent
        case .refusal(let code):
            queue.async { [weak self] in self?.reply(id, #""error":"\#(code)""#) }
            return .sent
        case nil: break
        }
        let arguments = UncheckedArguments(value: args)
        queue.async { [weak self] in self?.answer(id: id, op: op, args: arguments.value) }
        return .sent
    }

    private func reply(_ id: UInt64, _ body: String) {
        operations?.receive(Data(#"{"id":\#(id),\#(body)}"#.utf8))
    }

    private func answer(id: UInt64, op: String, args: [String: Any]) {
        switch op {
        case "files.open", "media.original", "media.preview", "screen.snapshot", "camera.snapshot", "capture.download":
            openRead(id: id, op: op, args: args)
        case "transfer.finish":
            if withholdFinish { return }
            let handle = args["transfer"] as? String ?? ""
            let result = lock.withLock { () -> String? in
                guard let read = reads.removeValue(forKey: handle), let data = objects[read.key] else { return nil }
                let digest = finishDigestOverride ?? Self.sha256(data)
                return #""result":{"size":\#(data.count),"sha256":"\#(digest)"}"#
            }
            reply(id, result ?? #""error":"unknown_transfer""#)
        case "transfer.cancel":
            let handle = args["transfer"] as? String ?? ""
            let answer: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.lock.withLock { _ = self.reads.removeValue(forKey: handle) }
                self.reply(id, #""result":{"ok":true}"#)
            }
            let hold = lock.withLock { () -> Bool in
                guard holdCancels else { return false }
                heldCancels.append(answer)
                return true
            }
            if !hold { answer() }
        case "files.upload.begin":
            let path = args["path"] as? String ?? ""
            let size = (args["size"] as? NSNumber)?.uint64Value ?? 0
            let (number, handle) = lock.withLock { () -> (UInt32, String) in
                let number = nextNumber
                nextNumber += 1
                let handle = "u\(number)"
                uploadsByNumber[number] = UploadState(path: path, size: size)
                uploadsByHandle[handle] = number
                deviceReceiver.expect(number, kind: .write, size: size)
                return (number, handle)
            }
            let name = (path as NSString).lastPathComponent
            reply(id, #""result":{"transfer":"\#(handle)","transfer_num":\#(number),"offset":0,"size":\#(size),"name":"\#(name)"}"#)
        case "files.upload.commit":
            let handle = args["transfer"] as? String ?? ""
            let digest = args["sha256"] as? String ?? ""
            let body = lock.withLock { () -> String in
                guard let number = uploadsByHandle[handle], let upload = uploadsByNumber[number] else {
                    return #""error":"unknown_transfer""#
                }
                if let failed = upload.failed { return #""error":"\#(failed)""# }
                if commitSizeMismatches > 0 {
                    commitSizeMismatches -= 1
                    return #""error":"size_mismatch""#
                }
                guard UInt64(upload.data.count) == upload.size else { return #""error":"size_mismatch""# }
                guard Self.sha256(upload.data) == digest else { return #""error":"integrity_mismatch""# }
                commitedPaths.append(upload.path)
                return #""result":{"ok":true,"path":"\#(upload.path)"}"#
            }
            reply(id, body)
        case "files.upload.cancel":
            let handle = args["transfer"] as? String ?? ""
            lock.withLock {
                if let number = uploadsByHandle.removeValue(forKey: handle) { uploadsByNumber.removeValue(forKey: number) }
            }
            reply(id, #""result":{"ok":true}"#)
        case "transfer.status":
            let handle = args["transfer"] as? String ?? ""
            let body = lock.withLock { () -> String in
                guard let number = uploadsByHandle[handle], let upload = uploadsByNumber[number] else {
                    return #""error":"unknown_transfer""#
                }
                let state = upload.failed != nil ? "failed" : upload.eof ? "complete" : "active"
                return #""result":{"offset":\#(upload.data.count),"size":\#(upload.size),"state":"\#(state)"}"#
            }
            reply(id, body)
        default:
            reply(id, #""error":"unknown_operation""#)
        }
    }

    private func openRead(id: UInt64, op: String, args: [String: Any]) {
        let key: String = switch op {
        case "files.open": args["path"] as? String ?? ""
        case "media.original", "media.preview": "\(op):\(args["id"] as? String ?? "")"
        case "camera.snapshot": "camera.snapshot"
        case "capture.download": "capture:\(args["kind"] as? String ?? "")"
        default: op
        }
        let offset = (args["offset"] as? NSNumber)?.uint64Value ?? 0
        let etag = args["etag"] as? String
        let opened = lock.withLock { () -> (String, UInt32, UInt64, String)? in
            guard let data = objects[key] else { return nil }
            let current = etagOverride ?? etags[key] ?? "e1"
            if etagOverride == nil, let etag, etag != current { return ("etag_mismatch", 0, 0, "") }
            let serial = nextNumber
            let number = forcedNumber ?? serial
            nextNumber += 1
            let handle = "t\(serial)"
            reads[handle] = ReadState(number: number, key: key, size: UInt64(data.count), sent: offset)
            return (handle, number, UInt64(data.count), current)
        }
        guard let (handle, number, size, current) = opened else {
            reply(id, #""error":"not_found""#)
            return
        }
        guard number != 0 else {
            reply(id, #""error":"\#(handle)""#)
            return
        }
        let body = openingReplyOverride ??
            #""result":{"transfer":"\#(handle)","transfer_num":\#(number),"size":\#(size),"name":"object.bin","etag":"\#(current)"}"#
        let send: @Sendable () -> Void = { [weak self] in self?.reply(id, body) }
        if framesBeforeReply {
            stream(handle: handle, limit: pauseAfterBytes)
            deliverReply(send)
        } else {
            deliverReply(send)
            stream(handle: handle, limit: pauseAfterBytes)
        }
    }

    private func deliverReply(_ send: @escaping @Sendable () -> Void) {
        let hold = lock.withLock { () -> Bool in
            guard holdOpeningReplies else { return false }
            heldReplies.append(send)
            return true
        }
        if !hold { send() }
    }

    /// Streams a read from its current offset, in 16 KiB frames.
    private func stream(handle: String, limit: UInt64?) {
        while true {
            let next = lock.withLock { () -> ControllerTransferFrame? in
                guard channelOpen, var read = reads[handle], !read.done, let data = objects[read.key] else { return nil }
                if let limit, read.sent >= limit { return nil }
                if let gap = gapOnce, read.sent == 0 {
                    gapOnce = nil
                    read.sent = min(gap, read.size)
                }
                if let failure = errorFrameAfterBytes, read.sent >= failure.bytes {
                    errorFrameAfterBytes = nil
                    reads.removeValue(forKey: handle)
                    return ControllerTransferFrame(flags: .error, number: read.number, offset: read.sent,
                                                   payload: Data(failure.code.utf8))
                }
                let count = Int(min(UInt64(16 * 1_024), read.size - read.sent))
                let start = Int(read.sent)
                let payload = data.subdata(in: start..<start + count)
                let eof = read.sent + UInt64(count) == read.size
                let frame = ControllerTransferFrame.data(number: read.number, offset: read.sent, payload: payload, eof: eof)
                read.sent += UInt64(count)
                read.done = eof
                reads[handle] = read
                return frame
            }
            guard let frame = next else { return }
            transfers?.receive(frame.encoded())
            if frame.isEOF {
                if extraFrameAfterEOF {
                    let late = ControllerTransferFrame.data(number: frame.number, offset: frame.offset + UInt64(frame.payload.count),
                                                            payload: Data("late".utf8), eof: false)
                    transfers?.receive(late.encoded())
                }
                return
            }
            if frame.isError { return }
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Request arguments parsed from JSON, handed to the device queue unchanged.
private struct UncheckedArguments: @unchecked Sendable {
    let value: [String: Any]
}

func randomData(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
}

func makeTransferClient(limits: ControllerTransferClient.Limits = .init(),
                        operationLimits: ControllerOperationsClient.Limits = .init(),
                        writeQueue: DispatchQueue? = nil) -> (ControllerTransferClient, FakeTransferDevice) {
    let device = FakeTransferDevice()
    // The transfer client keeps the operations client alive.
    let operations = ControllerOperationsClient(transport: device, limits: operationLimits)
    let client: ControllerTransferClient = if let writeQueue {
        ControllerTransferClient(operations: operations, transport: device, limits: limits, writeQueue: writeQueue)
    } else {
        ControllerTransferClient(operations: operations, transport: device, limits: limits)
    }
    device.operations = operations
    device.transfers = client
    return (client, device)
}

/// A fresh directory for one test's files.
func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("rctl-transfer-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}
