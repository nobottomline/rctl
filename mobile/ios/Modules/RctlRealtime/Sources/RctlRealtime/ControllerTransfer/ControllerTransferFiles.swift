import CryptoKit
import Darwin
import Foundation

/// The local end of one download: an owner-only file written with POSIX
/// calls (no exceptions, no buffering beyond one frame) and the running
/// SHA-256 of the bytes written. Every call except `init` runs on the
/// client's serial write queue, which is the only synchronization.
final class ControllerDownloadSink: @unchecked Sendable {
    let url: URL
    private var descriptor: Int32
    private var hasher = SHA256()
    private(set) var stored: UInt64 = 0
    private(set) var failed = false
    /// Tests: writes fail once this many bytes are stored.
    private let failAfterBytes: UInt64?

    init(url: URL, failAfterBytes: UInt64? = nil) throws {
        self.url = url
        self.failAfterBytes = failAfterBytes
        // O_NOFOLLOW: a link planted at the destination is never written through.
        descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ControllerTransferError.localFile }
        _ = fchmod(descriptor, 0o600)
    }

    deinit {
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    func write(_ payload: Data) {
        guard !failed, descriptor >= 0 else { return }
        if let failAfterBytes, stored + UInt64(payload.count) > failAfterBytes {
            failed = true
            return
        }
        let complete = payload.withUnsafeBytes { buffer -> Bool in
            guard var base = buffer.baseAddress else { return true }
            var left = buffer.count
            while left > 0 {
                let written = Darwin.write(descriptor, base, left)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                base += written
                left -= written
            }
            return true
        }
        guard complete else {
            failed = true
            return
        }
        hasher.update(data: payload)
        stored += UInt64(payload.count)
    }

    /// Starts the file again from nothing (a restarted, non-resumable source).
    func reset() {
        guard descriptor >= 0 else { return }
        failed = ftruncate(descriptor, 0) != 0 || lseek(descriptor, 0, SEEK_SET) != 0
        hasher = SHA256()
        stored = 0
    }

    /// Lowercase hex digest of everything written so far.
    var digest: String {
        let copy = hasher
        return copy.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func close() {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }
}

/// The local file of one upload, read with `pread` so a chunk is read only
/// when it can be sent. Not shared between tasks.
final class ControllerUploadSource: @unchecked Sendable {
    private var descriptor: Int32
    let size: UInt64

    init(url: URL) throws {
        descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw ControllerTransferError.localFile }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            Darwin.close(descriptor)
            descriptor = -1
            throw ControllerTransferError.localFile
        }
        size = UInt64(info.st_size)
    }

    deinit { close() }

    func close() {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        guard descriptor >= 0 else { throw ControllerTransferError.localFile }
        var data = Data(count: count)
        let complete = data.withUnsafeMutableBytes { buffer -> Bool in
            guard var base = buffer.baseAddress else { return count == 0 }
            var position = off_t(offset)
            var left = count
            while left > 0 {
                let got = pread(descriptor, base, left, position)
                if got < 0, errno == EINTR { continue }
                guard got > 0 else { return false }
                base += got
                position += off_t(got)
                left -= got
            }
            return true
        }
        guard complete else { throw ControllerTransferError.localFile }
        return data
    }

    /// SHA-256 of the whole file, in 1 MiB reads. Stops when `cancelled`
    /// returns true.
    func sha256(cancelled: () -> Bool) throws -> String {
        var hasher = SHA256()
        var offset: UInt64 = 0
        let chunk = 1 << 20
        while offset < size {
            if cancelled() { throw CancellationError() }
            let count = Int(min(UInt64(chunk), size - offset))
            let data = try read(at: offset, count: count)
            hasher.update(data: data)
            offset += UInt64(count)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
