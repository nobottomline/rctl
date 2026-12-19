import Foundation
import RctlProtocol

/// Bulk bytes over the `controller-transfer` DataChannel
/// (protocol/datachannel/controller-transfer-v2.md). Transfers are opened,
/// finished and cancelled by operations on the same peer's
/// `controller-operations` channel; this client moves the frames.
///
/// - Downloads go straight to a file. Payloads are handed to one serial write
///   queue; bytes waiting there are bounded (`receiveBacklogBytes`), and a
///   transfer that would exceed the bound fails instead of growing memory.
///   The file's SHA-256 is computed as it is written and checked against
///   `transfer.finish` before the caller sees a result.
/// - Frames are checked by the same receiver rules the device applies:
///   offsets, sizes, flags, and nothing after an eof. A frame that breaks
///   them ends its transfer; frames after a completed download are refused
///   without touching it.
/// - Frames may arrive before the opening operation's reply (the channels
///   are independent). While an open is outstanding, a bounded number of
///   bytes for not-yet-known transfers is held and replayed once the reply
///   names their number.
/// - Uploads send fixed-size frames while the channel's send buffer is below
///   `sendBufferBytes` and the device has acknowledged all but
///   `unackedBytes`, finish with an eof frame, wait for the final ack (or
///   read `transfer.status` when an ack was dropped) and commit with the
///   SHA-256 computed before the first byte was sent.
/// - When the channel closes (peer replaced), a download of a file or Photos
///   original reopens the same object at the bytes already stored with the
///   first `etag`; previews and recordings restart; snapshots fail. An
///   upload continues only if `transfer.status` still knows it (the same
///   device session). Resume state lives in the running call only.
/// - Cancelling the calling task, `cancelAll()` and failures cancel the
///   transfer on the device and delete the partial file.
///
/// Thread-safe. Frames are delivered on the transport's thread.
public final class ControllerTransferClient: @unchecked Sendable {
    public struct Limits: Sendable {
        /// Concurrent downloads; the device refuses a fifth with `transfer_limit`.
        public var reads = WireLimits.controllerTransferReads
        /// Received payload bytes not yet written to disk, across downloads.
        public var receiveBacklogBytes = 4 * 1_024 * 1_024
        /// Payload bytes held for transfers whose opening reply has not arrived.
        public var earlyFrameBytes = 1_024 * 1_024
        /// Upload frames are sent while the channel buffers at most this much.
        public var sendBufferBytes: UInt64 = 256 * 1_024
        /// Upload bytes the device may leave unacknowledged (it acks every
        /// `controller_transfer_ack_bytes`).
        public var unackedBytes = UInt64(WireLimits.controllerTransferAckBytes) * 4
        /// How long a transfer waits for the channel to come back.
        public var resumeWindow: TimeInterval = 30
        /// Reopens of one transfer after the channel was lost or a frame broke the rules.
        public var resumeAttempts = 3
        /// A transfer with no frame, ack or buffer progress for this long fails.
        public var stallTimeout: TimeInterval = 30
        /// `transfer.finish` rehashes a resumed object on the device.
        public var finishTimeout: TimeInterval = 120
        public var openTimeout: TimeInterval = 20
        /// `files.upload.commit` retries while bytes are still in flight.
        public var commitAttempts = 5
        /// Pauses before a cancel is sent again after a timeout, a full send
        /// buffer or a busy or rate-limited refusal. The device keeps counting
        /// an uncancelled read against its four, so a cancel is not dropped
        /// after one try; the read slot stays taken while it retries.
        public var cancelRetryDelays: [TimeInterval] = [0.5, 1, 2, 4, 8]

        public init() {}
    }

    private static let endedNumbersKept = 64

    private let operations: ControllerOperationsClient
    private let transport: any ControllerTransferTransport
    public let limits: Limits
    private let now: @Sendable () -> TimeInterval
    private let writeQueue: DispatchQueue
    private let timers = DispatchQueue(label: "com.greatlove.rctl.controller-transfer.timers")

    private let lock = NSLock()
    private var receiver = ControllerTransferReceiver()
    private var downloads: [UInt32: Download] = [:]
    private var uploads: [UInt32: Upload] = [:]
    private var early: [UInt32: [ControllerTransferFrame]] = [:]
    private var earlyBytes = 0
    private var opening = 0
    private var endedNumbers: [UInt32] = []
    private var backlog = 0
    private var epoch: UInt64 = 0
    private var closes: UInt64 = 0
    private var changes: UInt64 = 0
    private var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    private var nextWaiter: UInt64 = 0
    private var readsInUse = 0
    /// Reads cancelled locally whose `transfer.cancel` is still on its way.
    private var unconfirmedReadCancels = 0
    private var cancellations: [UInt64: Task<Void, Never>] = [:]
    /// Writes handed to the write queue and not run yet. Tests and diagnostics.
    private var queuedWrites = 0
    private var readWaiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    private var watchdog: DispatchSourceTimer?

    public init(operations: ControllerOperationsClient, transport: any ControllerTransferTransport,
                limits: Limits = Limits(),
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.operations = operations
        self.transport = transport
        self.limits = limits
        self.now = now
        writeQueue = DispatchQueue(label: "com.greatlove.rctl.controller-transfer.write", qos: .utility)
    }

    /// Tests pass a queue they can suspend to model a slow disk.
    init(operations: ControllerOperationsClient, transport: any ControllerTransferTransport,
         limits: Limits, writeQueue: DispatchQueue) {
        self.operations = operations
        self.transport = transport
        self.limits = limits
        now = { ProcessInfo.processInfo.systemUptime }
        self.writeQueue = writeQueue
    }

    /// Tests: every download's file fails to write past this many bytes.
    var sinkFailureAfterBytes: UInt64?

    /// True while the transfer channel is open on the current peer.
    public var isOpen: Bool { transport.controllerTransferBufferedAmount() != nil }

    /// Bytes charged for received frames waiting for the disk. Diagnostics and tests.
    var receiveBacklog: Int {
        lock.lock(); defer { lock.unlock() }
        return backlog
    }

    /// Writes waiting on the write queue. Diagnostics and tests.
    var pendingWrites: Int {
        lock.lock(); defer { lock.unlock() }
        return queuedWrites
    }

    /// Bytes charged for frames held ahead of their opening reply.
    var heldEarlyBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return earlyBytes
    }

    /// Read slots taken locally, counting cancels the device has not answered.
    var readSlotsInUse: Int {
        lock.lock(); defer { lock.unlock() }
        return readsInUse + unconfirmedReadCancels
    }

    /// Transfers this client tracks on the device session. Diagnostics and tests.
    var activeTransferCount: Int {
        lock.lock(); defer { lock.unlock() }
        return downloads.count + uploads.count
    }

    // MARK: Channel events

    /// One binary message from the channel.
    public func receive(_ message: Data) {
        var actions = Actions()
        lock.lock()
        switch receiver.accept(message, from: .device) {
        case let .success(frame): handleLocked(frame, &actions)
        case let .failure(rejection): handleRejectionLocked(rejection, message: message, &actions)
        }
        lock.unlock()
        actions.run()
    }

    /// The channel opened (or reopened on a new peer).
    public func transportDidOpen() {
        var actions = Actions()
        lock.lock()
        notifyLocked(&actions)
        lock.unlock()
        actions.run()
    }

    /// The channel's send buffer changed; a paused upload may continue.
    public func transportBufferedAmountDidChange() {
        var actions = Actions()
        lock.lock()
        notifyLocked(&actions)
        lock.unlock()
        actions.run()
    }

    /// The channel closed or the peer was replaced. Transfer numbers belong
    /// to that device session and are forgotten; running transfers resume
    /// or fail as described on the type.
    public func transportDidClose() {
        var actions = Actions()
        lock.lock()
        closes &+= 1
        let pendingCancels = cancellations
        cancellations.removeAll()
        receiver.reset()
        early.removeAll()
        earlyBytes = 0
        endedNumbers.removeAll()
        for download in downloads.values { finishLocked(download, .channelClosed, &actions) }
        downloads.removeAll()
        for upload in uploads.values { upload.closed = true }
        uploads.removeAll()
        notifyLocked(&actions)
        lock.unlock()
        // The device retires all handles with this channel. Never wait out
        // backoff or send a pending retry on the replacement connection.
        pendingCancels.values.forEach { $0.cancel() }
        actions.run()
    }

    /// Ends every running transfer, as when the session closes: each call
    /// throws `CancellationError` and deletes its partial file.
    public func cancelAll() {
        var actions = Actions()
        lock.lock()
        epoch &+= 1
        for download in downloads.values { finishLocked(download, .cancelled, &actions) }
        let waiting = readWaiters
        readWaiters.removeAll()
        notifyLocked(&actions)
        lock.unlock()
        actions.run()
        for waiter in waiting { waiter.continuation.resume(throwing: CancellationError()) }
    }

    // MARK: Downloads

    /// Streams `source` into `destination` (created or truncated, owner-only)
    /// and returns once the device's SHA-256 matches the stored bytes. On any
    /// failure or cancellation the destination is deleted.
    public func download(_ source: ControllerTransferSource, to destination: URL,
                         maximumBytes: UInt64 = WireLimits.fileSizeIntegerMax,
                         progress: (@Sendable (UInt64, UInt64) -> Void)? = nil) async throws -> ControllerDownloadResult {
        try Task.checkCancellation()
        let epoch = currentEpoch
        guard isOpen else { throw ControllerTransferError.channelClosed }
        try await acquireRead()
        defer { releaseRead() }
        let sink = try ControllerDownloadSink(url: destination, failAfterBytes: sinkFailureAfterBytes)
        let reporter = progress.map { ProgressReporter($0, now: now) }
        do {
            let result = try await runDownload(source, sink: sink, maximumBytes: maximumBytes, epoch: epoch, reporter: reporter)
            await onWriteQueue { sink.close() }
            reporter?.finish(result.size, result.size)
            return result
        } catch {
            await onWriteQueue {
                sink.close()
                try? FileManager.default.removeItem(at: destination)
            }
            throw error
        }
    }

    private func runDownload(_ source: ControllerTransferSource, sink: ControllerDownloadSink, maximumBytes: UInt64,
                             epoch: UInt64, reporter: ProgressReporter?) async throws -> ControllerDownloadResult {
        var etag: String?
        var size: UInt64?
        var reopens = 0
        var resumeDeadline: TimeInterval?
        while true {
            try Task.checkCancellation()
            try checkEpoch(epoch)
            let (stored, writeFailed) = await onWriteQueue { (sink.stored, sink.failed) }
            // A file that cannot be written is not reopened and fetched again.
            if writeFailed { throw ControllerTransferError.localFile }
            var offset: UInt64 = 0
            if stored > 0 {
                if source.resumable {
                    offset = stored
                } else if await onWriteQueue({ sink.reset(); return sink.failed }) {
                    throw ControllerTransferError.localFile
                }
            }
            let attempt: (download: Download, ticket: ControllerTransferTicket, generation: UInt64)
            do {
                attempt = try await openDownload(source, offset: offset, etag: source.resumable ? etag : nil, sink: sink,
                                                 maximumBytes: maximumBytes, expectedSize: size, expectedEtag: etag,
                                                 epoch: epoch, reporter: reporter)
            } catch ControllerTransferError.operation(.channelClosed) where resumeDeadline.map({ now() < $0 }) == true {
                // The peer is back but its operations channel is not open yet.
                try await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
            let ticket = attempt.ticket
            etag = etag ?? ticket.etag
            size = ticket.size
            let outcome = await waitForEnd(attempt.download)
            switch outcome {
            case .complete:
                return try await verify(ticket, sink: sink, etag: etag, generation: attempt.generation)
            case .cancelled:
                cancelQuietly(ticket.transfer, upload: false, generation: attempt.generation)
                try checkEpoch(epoch)
                throw CancellationError()
            case .channelClosed:
                // Channel retirement already releases reads on the device.
                guard source.resumable || source.restartable, reopens < limits.resumeAttempts else {
                    throw ControllerTransferError.channelClosed
                }
                reopens += 1
                let deadline = now() + limits.resumeWindow
                resumeDeadline = deadline
                try await waitForReopen(epoch: epoch, deadline: deadline)
            case let .failed(error, retryable):
                cancelQuietly(ticket.transfer, upload: false, generation: attempt.generation)
                guard retryable, source.resumable || source.restartable, reopens < limits.resumeAttempts else { throw error }
                reopens += 1
            }
        }
    }

    private func verify(_ ticket: ControllerTransferTicket, sink: ControllerDownloadSink,
                        etag: String?, generation: UInt64) async throws -> ControllerDownloadResult {
        // EOF leaves the read slot on the device until finish is acknowledged.
        var finished = false
        defer {
            if !finished { cancelQuietly(ticket.transfer, upload: false, generation: generation) }
        }
        let local = await onWriteQueue { (sink.stored, sink.failed, sink.digest) }
        try Task.checkCancellation()
        guard !local.1 else { throw ControllerTransferError.localFile }
        struct Finish: Decodable {
            let size: UInt64
            let sha256: String
        }
        let finish: Finish
        do {
            finish = try await operations.perform("transfer.finish", ["transfer": .string(ticket.transfer)], as: Finish.self,
                                                  timeout: limits.finishTimeout, retryingBusy: true)
        } catch let error as ControllerOperationError {
            if case let .refused(code) = error { throw ControllerTransferError.refused(code) }
            throw ControllerTransferError.operation(error)
        }
        finished = true
        guard finish.size == ticket.size, local.0 == ticket.size, finish.sha256.lowercased() == local.2 else {
            throw ControllerTransferError.integrityMismatch
        }
        return ControllerDownloadResult(size: ticket.size, name: ticket.name, sha256: local.2, etag: etag)
    }

    /// Opens one attempt. Everything that can refuse the ticket (size, etag)
    /// is checked before it is registered, so a refused ticket leaves nothing
    /// streaming into this client.
    private func openDownload(_ source: ControllerTransferSource, offset: UInt64, etag: String?, sink: ControllerDownloadSink,
                              maximumBytes: UInt64, expectedSize: UInt64?, expectedEtag: String?, epoch: UInt64,
                              reporter: ProgressReporter?) async throws -> (download: Download, ticket: ControllerTransferTicket, generation: UInt64) {
        let closeMark = lock.withLock {
            opening += 1
            return closes
        }
        let ticket: ControllerTransferTicket
        do {
            ticket = try await openTicket(source.operation, source.arguments(offset: offset, etag: etag), upload: false, generation: closeMark)
        } catch {
            lock.withLock { openingFinishedLocked() }
            throw error
        }
        var refusal: Error?
        if ticket.size > maximumBytes { refusal = ControllerTransferError.tooLarge(ticket.size) }
        else if let expectedSize, ticket.size != expectedSize { refusal = ControllerTransferError.refused(.etagMismatch) }
        else if ticket.size < offset { refusal = ControllerTransferError.refused(.etagMismatch) }
        // Another opening of the same object must name the same version; a
        // reply without an etag cannot prove it.
        else if let expectedEtag, ticket.etag != expectedEtag { refusal = ControllerTransferError.refused(.etagMismatch) }
        let download = Download(number: ticket.number, sink: sink, size: ticket.size, epoch: epoch,
                                reporter: reporter, lastActivity: now())
        if let refusal = register(download, offset: offset, refusal: refusal, closeMark: closeMark, open: isOpen) {
            cancelQuietly(ticket.transfer, upload: false, generation: closeMark)
            throw refusal
        }
        return (download, ticket, closeMark)
    }

    /// Registers an opened download, or returns why it must not stream.
    private func register(_ download: Download, offset: UInt64, refusal: Error?, closeMark: UInt64, open: Bool) -> Error? {
        var actions = Actions()
        lock.lock()
        var refusal = refusal
        if refusal == nil, download.epoch != epoch { refusal = CancellationError() }
        // A number this client already streams belongs to that transfer; the
        // device must not hand it out twice. The earlier transfer is untouched.
        let duplicate = downloads[download.number] != nil || uploads[download.number] != nil
        if refusal == nil, duplicate { refusal = ControllerTransferError.operation(.invalidReply) }
        if let refusal {
            openingFinishedLocked()
            if !duplicate { rememberEndedLocked(download.number) }
            lock.unlock()
            return refusal
        }
        if closes != closeMark || !open {
            // The channel this transfer would stream on is already gone.
            openingFinishedLocked()
            download.outcome = .channelClosed
        } else {
            registerLocked(download, offset: offset, &actions)
        }
        lock.unlock()
        actions.run()
        return nil
    }

    private func registerLocked(_ download: Download, offset: UInt64, _ actions: inout Actions) {
        let number = download.number
        receiver.expect(number, kind: .read, size: download.size, offset: offset)
        downloads[number] = download
        let held = early.removeValue(forKey: number) ?? []
        earlyBytes -= Self.earlyCost(held)
        openingFinishedLocked()
        startWatchdogLocked()
        for frame in held {
            switch receiver.accept(frame, from: .device) {
            case .success: handleLocked(frame, &actions)
            case let .failure(rejection): endForRejectionLocked(rejection, &actions)
            }
        }
    }

    private func openingFinishedLocked() {
        opening -= 1
        if opening <= 0 {
            opening = 0
            early.removeAll()
            earlyBytes = 0
        }
    }

    private func waitForEnd(_ download: Download) async -> Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                lock.lock()
                if let outcome = download.outcome {
                    lock.unlock()
                    continuation.resume(returning: outcome)
                } else {
                    download.continuation = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            var actions = Actions()
            lock.lock()
            finishLocked(download, .cancelled, &actions)
            lock.unlock()
            actions.run()
        }
    }

    // MARK: Uploads

    /// Uploads `file` to `path` (`files.upload.begin`, data frames,
    /// `files.upload.commit`). `overwrite` and a target outside the user
    /// area need a confirmation `token` issued for exactly these arguments.
    /// The commit is atomic: without `overwrite` an existing target is
    /// `target_exists`. Cancelling deletes the device's temporary file.
    public func upload(from file: URL, to path: String, overwrite: Bool = false, token: String? = nil,
                       progress: (@Sendable (UInt64, UInt64) -> Void)? = nil) async throws -> ControllerUploadResult {
        try Task.checkCancellation()
        let epoch = currentEpoch
        guard isOpen else { throw ControllerTransferError.channelClosed }
        let source = try ControllerUploadSource(url: file)
        defer { source.close() }
        let size = source.size
        guard size <= WireLimits.fileSizeIntegerMax else { throw ControllerTransferError.tooLarge(size) }
        let digest = try await Self.detached { try source.sha256(cancelled: { Task.isCancelled }) }
        var arguments = Self.uploadArguments(path: path, size: size, overwrite: overwrite)
        if let token { arguments["token"] = .string(token) }
        let generation = channelGeneration
        let ticket = try await openTicket("files.upload.begin", arguments, upload: true, generation: generation)
        guard ticket.size == size, ticket.offset == 0 else {
            cancelQuietly(ticket.transfer, upload: true, generation: generation)
            throw ControllerTransferError.operation(.invalidReply)
        }
        let upload = Upload(number: ticket.number, size: size, handle: ticket.transfer, epoch: epoch, lastActivity: now())
        let admission = lock.withLock { () -> Error? in
            guard epoch == self.epoch else { return CancellationError() }
            guard generation == closes else { return ControllerTransferError.channelClosed }
            // A number already in use belongs to the earlier transfer.
            if downloads[upload.number] != nil || uploads[upload.number] != nil {
                return ControllerTransferError.operation(.invalidReply)
            }
            receiver.expect(upload.number, kind: .write, size: size)
            uploads[upload.number] = upload
            return nil
        }
        if let admission {
            cancelQuietly(ticket.transfer, upload: true, generation: generation)
            throw admission
        }
        let reporter = progress.map { ProgressReporter($0, now: now) }
        do {
            try await sendBody(upload, source: source, reporter: reporter)
            let result = try await commit(upload, digest: digest)
            unregister(upload)
            reporter?.finish(size, size)
            return result
        } catch {
            if let generation = unregister(upload) { abort(upload, generation: generation) }
            if error is CancellationError { throw error }
            if let error = error as? ControllerTransferError { throw error }
            if let error = error as? ControllerOperationError { throw Self.transferError(error) }
            throw error
        }
    }

    /// The arguments `files.upload.begin` binds, for issuing its confirmation.
    public static func uploadArguments(path: String, size: UInt64, overwrite: Bool) -> ControllerOperationArguments {
        ["path": .string(path), "size": .integer(Int64(size)), "overwrite": .bool(overwrite)]
    }

    private enum UploadInterruption: Error { case channel }

    private func sendBody(_ upload: Upload, source: ControllerUploadSource, reporter: ProgressReporter?) async throws {
        let size = upload.size
        var offset: UInt64 = 0
        var sentEOF = false
        var reopens = 0
        while true {
            do {
                while offset < size || (size == 0 && !sentEOF) {
                    try Task.checkCancellation()
                    let generation = try uploadState(upload)
                    guard let buffered = transport.controllerTransferBufferedAmount() else { throw UploadInterruption.channel }
                    let count = Int(min(UInt64(ControllerTransferFrame.sendPayloadBytes), size - offset))
                    let unacked = offset - min(offset, acked(upload))
                    if buffered + UInt64(count) > limits.sendBufferBytes || unacked + UInt64(count) > limits.unackedBytes {
                        try await waitForProgress(upload, since: generation, awaitingAcks: unacked + UInt64(count) > limits.unackedBytes)
                        continue
                    }
                    let payload = try source.read(at: offset, count: count)
                    let frame = ControllerTransferFrame.data(number: upload.number, offset: offset, payload: payload,
                                                             eof: offset + UInt64(count) == size)
                    // Counted before it is sent: the device's ack for it can
                    // arrive on another thread before `send` returns.
                    let previous = try acceptOwn(frame, upload)
                    switch transport.sendControllerTransferFrame(frame.encoded()) {
                    case .sent:
                        offset += UInt64(count)
                        sentEOF = frame.isEOF
                        reporter?.report(offset, size)
                    case .congested:
                        restoreOwn(upload, previous)
                        try await waitForProgress(upload, since: generation, awaitingAcks: false)
                    case .closed:
                        restoreOwn(upload, previous)
                        throw UploadInterruption.channel
                    }
                }
                // Every byte is sent: wait until the device has written them.
                while acked(upload) < size {
                    try Task.checkCancellation()
                    let generation = try uploadState(upload)
                    guard transport.controllerTransferBufferedAmount() != nil else { throw UploadInterruption.channel }
                    try await waitForProgress(upload, since: generation, awaitingAcks: true)
                }
                return
            } catch UploadInterruption.channel {
                guard reopens < limits.resumeAttempts else { throw ControllerTransferError.channelClosed }
                reopens += 1
                offset = try await resumeUpload(upload)
                sentEOF = offset == size
            }
        }
    }

    /// Continues an upload after its channel came back, from the offset the
    /// device reports. Only a device session that survived knows the handle.
    private func resumeUpload(_ upload: Upload) async throws -> UInt64 {
        try await waitForReopen(epoch: upload.epoch, deadline: now() + limits.resumeWindow)
        let status: TransferStatus
        do {
            status = try await operations.perform("transfer.status", ["transfer": .string(upload.handle)],
                                                  as: TransferStatus.self, retryingBusy: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ControllerTransferError.channelClosed
        }
        guard status.size == upload.size, status.offset <= upload.size, status.state != "failed" else {
            throw ControllerTransferError.channelClosed
        }
        let time = now()
        lock.withLock {
            receiver.expect(upload.number, kind: .write, size: upload.size, offset: status.offset)
            upload.closed = false
            upload.acked = status.offset
            upload.lastActivity = time
            uploads[upload.number] = upload
        }
        return status.offset
    }

    private struct TransferStatus: Decodable {
        let offset: UInt64
        let size: UInt64
        let state: String
    }

    /// Throws when the upload ended (an error frame, a refused frame, the
    /// channel, cancelAll); otherwise returns the change generation to wait on.
    private func uploadState(_ upload: Upload) throws -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        if upload.epoch != epoch { throw CancellationError() }
        if let failure = upload.failure { throw failure }
        if upload.closed { throw UploadInterruption.channel }
        return changes
    }

    private func acked(_ upload: Upload) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return upload.acked
    }

    /// The client's own frames follow the rules it enforces on the device's.
    /// Returns the state to restore if the frame is not sent after all.
    private func acceptOwn(_ frame: ControllerTransferFrame, _ upload: Upload) throws -> ControllerTransferReceiver.State? {
        let time = now()
        lock.lock(); defer { lock.unlock() }
        if upload.epoch != epoch { throw CancellationError() }
        if let failure = upload.failure { throw failure }
        if upload.closed { throw UploadInterruption.channel }
        let previous = receiver.state(of: frame.number)
        if case let .failure(rejection) = receiver.accept(frame, from: .controller) {
            throw ControllerTransferError.refused(rejection.code)
        }
        upload.lastActivity = time
        return previous
    }

    private func restoreOwn(_ upload: Upload, _ previous: ControllerTransferReceiver.State?) {
        lock.withLock {
            // A close reset the receiver meanwhile; a resume registers the upload again.
            guard !upload.closed, uploads[upload.number] === upload else { return }
            receiver.restore(upload.number, to: previous)
        }
    }

    /// Waits for an ack, a drained send buffer, a channel change or
    /// cancellation. The device drops acks while its channel is backed up,
    /// so when acks stop for a few seconds it reads `transfer.status` and
    /// takes the written offset from there. No progress for `stallTimeout`
    /// is `stalled`.
    private func waitForProgress(_ upload: Upload, since generation: UInt64, awaitingAcks: Bool) async throws {
        let probeAfter = awaitingAcks ? min(limits.stallTimeout, 3) : limits.stallTimeout
        await waitForChange(since: generation, timeout: probeAfter)
        try Task.checkCancellation()
        let time = now()
        let (idle, changed) = lock.withLock { (time - upload.lastActivity, changes != generation) }
        guard !changed, idle >= probeAfter else { return }
        guard awaitingAcks else {
            // No buffer notification arrived; continue if the buffer drained anyway.
            if let buffered = transport.controllerTransferBufferedAmount(),
               buffered + UInt64(ControllerTransferFrame.sendPayloadBytes) <= limits.sendBufferBytes { return }
            throw ControllerTransferError.stalled
        }
        let status = try? await operations.perform("transfer.status", ["transfer": .string(upload.handle)],
                                                   as: TransferStatus.self, retryingBusy: true)
        try Task.checkCancellation()
        if status?.state == "failed" { throw ControllerTransferError.refused(.operationFailed) }
        let probed = now()
        let advanced = lock.withLock { () -> Bool in
            guard let status, status.offset > upload.acked, status.offset <= upload.size else { return false }
            upload.acked = status.offset
            upload.lastActivity = probed
            return true
        }
        if !advanced, idle >= limits.stallTimeout { throw ControllerTransferError.stalled }
    }

    private func commit(_ upload: Upload, digest: String) async throws -> ControllerUploadResult {
        struct Commit: Decodable {
            let ok: Bool
            let path: String?
        }
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let reply = try await operations.perform("files.upload.commit",
                                                         ["transfer": .string(upload.handle), "sha256": .string(digest)],
                                                         as: Commit.self, timeout: 60, retryingBusy: true)
                guard reply.ok, let path = reply.path, path.hasPrefix("/"), path.utf8.count <= 4_096 else {
                    throw ControllerTransferError.operation(.invalidReply)
                }
                return ControllerUploadResult(path: path, size: upload.size)
            } catch ControllerOperationError.refused(.sizeMismatch) where attempt < limits.commitAttempts {
                // The last frames are still on their way to the device.
                attempt += 1
                try await Task.sleep(nanoseconds: UInt64(attempt) * 200_000_000)
            }
        }
    }

    @discardableResult
    private func unregister(_ upload: Upload) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard uploads[upload.number] === upload else { return nil }
        uploads.removeValue(forKey: upload.number)
        receiver.end(upload.number)
        rememberEndedLocked(upload.number)
        return closes
    }

    /// Stops the device writing at once (an error frame) and deletes its
    /// temporary file (`files.upload.cancel`), best effort on both lanes.
    private func abort(_ upload: Upload, generation: UInt64) {
        guard channelGeneration == generation else { return }
        if transport.controllerTransferBufferedAmount() != nil {
            let frame = ControllerTransferFrame.error(.accessEnded, number: upload.number, offset: acked(upload))
            _ = transport.sendControllerTransferFrame(frame.encoded())
        }
        cancelQuietly(upload.handle, upload: true, generation: generation)
    }

    // MARK: Operations

    /// Sends a transfer-opening operation. The device request is not
    /// abandoned when the calling task is cancelled, and a reply that arrives
    /// after the caller left (cancelled, or the open timed out) is cancelled
    /// on the device right away, so an open never leaves a transfer
    /// streaming or a slot held.
    private func openTicket(_ operation: String, _ arguments: ControllerOperationArguments,
                            upload: Bool, generation: UInt64) async throws -> ControllerTransferTicket {
        let box = TicketBox { [weak self] ticket in self?.discardLate(ticket, upload: upload, generation: generation) }
        let operations = operations
        let timeout = limits.openTimeout
        let late: ControllerOperationLateResult = { [weak self] result in
            guard let ticket = try? result.decode(ControllerTransferTicket.self) else { return }
            self?.discardLate(ticket, upload: upload, generation: generation)
        }
        Task.detached {
            do {
                // `busy` means the request was not admitted, so retrying never repeats an effect.
                box.deliver(.success(try await operations.perform(operation, arguments, as: ControllerTransferTicket.self,
                                                                  timeout: timeout, retryingBusy: true, lateResult: late)))
            } catch {
                box.deliver(.failure(error))
            }
        }
        do {
            return try await withTaskCancellationHandler {
                try await box.value()
            } onCancel: {
                box.cancel()
            }
        } catch let error as ControllerOperationError {
            throw Self.transferError(error)
        }
    }

    private static func transferError(_ error: ControllerOperationError) -> ControllerTransferError {
        .operation(error)
    }

    private func discardLate(_ ticket: ControllerTransferTicket, upload: Bool, generation: UInt64) {
        lock.lock()
        guard generation == closes else { lock.unlock(); return }
        rememberEndedLocked(ticket.number)
        if let held = early.removeValue(forKey: ticket.number) {
            earlyBytes -= Self.earlyCost(held)
        }
        lock.unlock()
        cancelQuietly(ticket.transfer, upload: upload, generation: generation)
    }

    /// Cleanup outlives its caller, but belongs to one transfer channel.
    /// Count the read until cleanup succeeds, stops retrying or loses its peer.
    private func cancelQuietly(_ handle: String, upload: Bool, generation: UInt64) {
        let operations = operations
        let delays = limits.cancelRetryDelays
        let id = allocateWaiter()
        lock.lock()
        guard generation == closes else { lock.unlock(); return }
        if !upload { unconfirmedReadCancels += 1 }
        cancellations[id] = Task.detached { [weak self] in
            defer { self?.cancelResolved(id, upload: upload) }
            let operation = upload ? "files.upload.cancel" : "transfer.cancel"
            var timeouts = 0
            var retries = delays.makeIterator()
            while !Task.isCancelled, self?.channelGeneration == generation {
                do {
                    // Own the full retry budget here, including busy replies.
                    _ = try await operations.perform(operation, ["transfer": .string(handle)])
                    return
                } catch let error as ControllerOperationError where Self.cancelIsWorthRetrying(error) {
                    if error == .timedOut {
                        timeouts += 1
                        if timeouts == 2 { return }
                    }
                    guard let delay = retries.next(), delay.isFinite else { return }
                    let seconds = min(60, max(0, delay))
                    do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
                    catch { return }
                } catch {
                    return
                }
            }
        }
        lock.unlock()
    }

    private var channelGeneration: UInt64 { lock.withLock { closes } }

    private static func cancelIsWorthRetrying(_ error: ControllerOperationError) -> Bool {
        switch error {
        case .timedOut, .congested, .refused(.busy), .refused(.rateLimited): true
        default: false
        }
    }

    private func cancelResolved(_ id: UInt64, upload: Bool) {
        lock.lock()
        cancellations.removeValue(forKey: id)
        if upload {
            lock.unlock()
            return
        }
        unconfirmedReadCancels = max(0, unconfirmedReadCancels - 1)
        let wakeups = admitReadersLocked()
        lock.unlock()
        wakeups.forEach { $0.resume() }
    }

    // MARK: Frame handling (lock held)

    private func handleLocked(_ frame: ControllerTransferFrame, _ actions: inout Actions) {
        if let download = downloads[frame.number] {
            if frame.isError {
                finishLocked(download, .failed(.refused(frame.errorCode ?? .operationFailed), retryable: false), &actions)
                return
            }
            // An empty frame that does not end the object moves nothing: it
            // neither counts as progress nor costs a write.
            if frame.payload.isEmpty && !frame.isEOF { return }
            download.lastActivity = now()
            guard enqueueLocked(download, frame.payload, eof: frame.isEOF) else {
                receiver.end(frame.number)
                finishLocked(download, .failed(.receiveOverrun, retryable: false), &actions)
                return
            }
            if frame.isEOF {
                // Complete once the queued writes ran; until then the number stays registered.
                download.eofQueued = true
            }
        } else if let upload = uploads[frame.number] {
            if frame.isError {
                upload.failure = .refused(frame.errorCode ?? .operationFailed)
            } else if frame.isAck {
                upload.acked = max(upload.acked, frame.offset)
                upload.lastActivity = now()
            }
            notifyLocked(&actions)
        }
    }

    private func handleRejectionLocked(_ rejection: ControllerTransferRejection, message: Data, _ actions: inout Actions) {
        if rejection.code == .unknownTransfer, let number = rejection.number, number != 0, opening > 0,
           receiver.state(of: number) == nil, !endedNumbers.contains(number),
           case let .success(frame) = ControllerTransferFrame.parse(message), !frame.isAck {
            // Possibly ahead of its opening reply. Beyond the bound it is
            // dropped; the gap then fails the transfer, which resumes. Each
            // frame costs an overhead too, so empty frames are bounded as well.
            let cost = Self.earlyCost([frame])
            if earlyBytes + cost <= limits.earlyFrameBytes {
                early[number, default: []].append(frame)
                earlyBytes += cost
            }
            return
        }
        endForRejectionLocked(rejection, &actions)
    }

    /// A frame that breaks the rules ends a live transfer. Frames for unknown
    /// or ended transfers (also anything after a download's eof) change nothing.
    private func endForRejectionLocked(_ rejection: ControllerTransferRejection, _ actions: inout Actions) {
        guard rejection.code != .unknownTransfer, let number = rejection.number else { return }
        if let download = downloads[number] {
            receiver.end(number)
            finishLocked(download, .failed(.refused(rejection.code), retryable: true), &actions)
        } else if let upload = uploads[number] {
            receiver.end(number)
            upload.failure = .refused(rejection.code)
            notifyLocked(&actions)
        }
    }

    /// What a held frame or a queued write costs beyond its payload, so that
    /// empty frames are bounded by the same budgets as full ones.
    static let frameOverheadBytes = 64

    /// Bytes held frames are charged: payload plus the per-frame overhead.
    private static func earlyCost(_ frames: [ControllerTransferFrame]) -> Int {
        frames.reduce(0) { $0 + $1.payload.count + frameOverheadBytes }
    }

    private func enqueueLocked(_ download: Download, _ payload: Data, eof: Bool) -> Bool {
        // Every queued write is charged a header as well, so the backlog
        // bounds the number of pending writes, not only their bytes.
        let count = payload.count + Self.frameOverheadBytes
        guard backlog + count <= limits.receiveBacklogBytes else { return false }
        backlog += count
        queuedWrites += 1
        writeQueue.async { [weak self] in
            download.sink.write(payload)
            let stored = download.sink.stored
            let failed = download.sink.failed
            download.reporter?.report(stored, download.size)
            guard let self else { return }
            var actions = Actions()
            self.lock.lock()
            self.backlog -= count
            self.queuedWrites -= 1
            if failed {
                self.finishLocked(download, .failed(.localFile, retryable: false), &actions)
            } else if eof {
                self.finishLocked(download, .complete, &actions)
            }
            self.lock.unlock()
            actions.run()
        }
        return true
    }

    private func finishLocked(_ download: Download, _ outcome: Outcome, _ actions: inout Actions) {
        guard download.outcome == nil else { return }
        download.outcome = outcome
        if downloads[download.number] === download {
            downloads.removeValue(forKey: download.number)
            receiver.end(download.number)
            rememberEndedLocked(download.number)
        }
        if let continuation = download.continuation {
            download.continuation = nil
            actions.outcomes.append((continuation, outcome))
        }
        if downloads.isEmpty { stopWatchdogLocked() }
    }

    private func rememberEndedLocked(_ number: UInt32) {
        endedNumbers.removeAll { $0 == number }
        endedNumbers.append(number)
        while endedNumbers.count > Self.endedNumbersKept {
            let forgotten = endedNumbers.removeFirst()
            if downloads[forgotten] == nil, uploads[forgotten] == nil { receiver.forget(forgotten) }
        }
    }

    private func notifyLocked(_ actions: inout Actions) {
        changes &+= 1
        guard !waiters.isEmpty else { return }
        actions.wakeups.append(contentsOf: waiters.values)
        waiters.removeAll()
    }

    // MARK: Waiting

    private var currentEpoch: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return epoch
    }

    private func checkEpoch(_ expected: UInt64) throws {
        if currentEpoch != expected { throw CancellationError() }
    }

    /// Returns at the first change after `generation`, on cancellation, or
    /// after `timeout`.
    private func waitForChange(since generation: UInt64, timeout: TimeInterval) async {
        let id = allocateWaiter()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if changes != generation || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters[id] = continuation
                lock.unlock()
                timers.asyncAfter(deadline: .now() + max(0, timeout)) { [weak self] in self?.wake(id) }
            }
        } onCancel: {
            wake(id)
        }
    }

    private func wake(_ id: UInt64) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume()
    }

    private func waitForReopen(epoch: UInt64, deadline: TimeInterval) async throws {
        while true {
            try Task.checkCancellation()
            let (generation, current) = lock.withLock { (changes, self.epoch) }
            guard current == epoch else { throw CancellationError() }
            if isOpen { return }
            let remaining = deadline - now()
            guard remaining > 0 else { throw ControllerTransferError.channelClosed }
            await waitForChange(since: generation, timeout: remaining)
        }
    }

    private func allocateWaiter() -> UInt64 {
        lock.withLock {
            nextWaiter &+= 1
            return nextWaiter
        }
    }

    private func acquireRead() async throws {
        let id = allocateWaiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if readsInUse + unconfirmedReadCancels < limits.reads {
                    readsInUse += 1
                    lock.unlock()
                    continuation.resume()
                } else {
                    readWaiters.append((id, continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let index = readWaiters.firstIndex { $0.id == id }
            let waiter = index.map { readWaiters.remove(at: $0) }
            lock.unlock()
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseRead() {
        lock.lock()
        readsInUse = max(0, readsInUse - 1)
        let wakeups = admitReadersLocked()
        lock.unlock()
        wakeups.forEach { $0.resume() }
    }

    /// Hands free slots to waiting callers, oldest first. A read whose
    /// cancel the device has not answered still holds its slot there.
    private func admitReadersLocked() -> [CheckedContinuation<Void, Error>] {
        var admitted: [CheckedContinuation<Void, Error>] = []
        while !readWaiters.isEmpty, readsInUse + unconfirmedReadCancels < limits.reads {
            readsInUse += 1
            admitted.append(readWaiters.removeFirst().continuation)
        }
        return admitted
    }

    private func onWriteQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            writeQueue.async { continuation.resume(returning: work()) }
        }
    }

    private static func detached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility, operation: work)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: Stall watchdog

    private func startWatchdogLocked() {
        guard watchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: timers)
        let interval = max(0.05, limits.stallTimeout / 4)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.checkStalls() }
        watchdog = timer
        timer.resume()
    }

    private func stopWatchdogLocked() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func checkStalls() {
        var actions = Actions()
        lock.lock()
        let time = now()
        for download in downloads.values where !download.eofQueued && time - download.lastActivity >= limits.stallTimeout {
            receiver.end(download.number)
            finishLocked(download, .failed(.stalled, retryable: false), &actions)
        }
        lock.unlock()
        actions.run()
    }
}

// MARK: - State

private enum Outcome: Sendable {
    case complete
    case channelClosed
    case cancelled
    /// `retryable`: a frame broke the rules on this side; reopening may recover.
    case failed(ControllerTransferError, retryable: Bool)
}

/// One opening of a download on the current device session.
private final class Download: @unchecked Sendable {
    let number: UInt32
    let sink: ControllerDownloadSink
    let size: UInt64
    let epoch: UInt64
    let reporter: ProgressReporter?
    // Guarded by the client's lock.
    var lastActivity: TimeInterval
    var eofQueued = false
    var outcome: Outcome?
    var continuation: CheckedContinuation<Outcome, Never>?

    init(number: UInt32, sink: ControllerDownloadSink, size: UInt64, epoch: UInt64, reporter: ProgressReporter?,
         lastActivity: TimeInterval) {
        self.number = number
        self.sink = sink
        self.size = size
        self.epoch = epoch
        self.reporter = reporter
        self.lastActivity = lastActivity
    }
}

/// One upload. Its fields are guarded by the client's lock.
private final class Upload: @unchecked Sendable {
    let number: UInt32
    let size: UInt64
    let handle: String
    let epoch: UInt64
    var acked: UInt64 = 0
    var failure: ControllerTransferError?
    var closed = false
    var lastActivity: TimeInterval

    init(number: UInt32, size: UInt64, handle: String, epoch: UInt64, lastActivity: TimeInterval) {
        self.number = number
        self.size = size
        self.handle = handle
        self.epoch = epoch
        self.lastActivity = lastActivity
    }
}

/// Continuations collected under the lock and resumed after it.
private struct Actions {
    var outcomes: [(CheckedContinuation<Outcome, Never>, Outcome)] = []
    var wakeups: [CheckedContinuation<Void, Never>] = []

    func run() {
        for (continuation, outcome) in outcomes { continuation.resume(returning: outcome) }
        for continuation in wakeups { continuation.resume() }
    }
}

/// Delivers an opening reply to its caller, or hands it to `discard` when
/// the caller stopped waiting first.
private final class TicketBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<ControllerTransferTicket, Error>?
    private var continuation: CheckedContinuation<ControllerTransferTicket, Error>?
    private var abandoned = false
    private let discard: @Sendable (ControllerTransferTicket) -> Void

    init(discard: @escaping @Sendable (ControllerTransferTicket) -> Void) {
        self.discard = discard
    }

    func value() async throws -> ControllerTransferTicket {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ControllerTransferTicket, Error>) in
            lock.lock()
            if let result {
                self.result = nil
                lock.unlock()
                continuation.resume(with: result)
            } else if abandoned {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func deliver(_ result: Result<ControllerTransferTicket, Error>) {
        lock.lock()
        if abandoned {
            lock.unlock()
            if case let .success(ticket) = result { discard(ticket) }
            return
        }
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.result = result
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        abandoned = true
        let waiting = continuation
        continuation = nil
        let stored = result
        result = nil
        lock.unlock()
        waiting?.resume(throwing: CancellationError())
        if case let .success(ticket)? = stored { discard(ticket) }
    }
}

/// Calls `report` at most every 50 ms, plus once at the end.
private final class ProgressReporter: @unchecked Sendable {
    private let report: @Sendable (UInt64, UInt64) -> Void
    private let now: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var last: TimeInterval = -1

    init(_ report: @escaping @Sendable (UInt64, UInt64) -> Void, now: @escaping @Sendable () -> TimeInterval) {
        self.report = report
        self.now = now
    }

    func report(_ done: UInt64, _ total: UInt64) {
        let time = now()
        lock.lock()
        guard time - last >= 0.05 || done == total else {
            lock.unlock()
            return
        }
        last = time
        lock.unlock()
        report(done, total)
    }

    func finish(_ done: UInt64, _ total: UInt64) {
        report(done, total)
    }
}
