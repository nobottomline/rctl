#if DEBUG
import CryptoKit
import Foundation
import RctlRealtime

/// The relay demo device's `controller-transfer` side: it answers the
/// transfer feature's operations from the LAN demo fakes (files, Photos,
/// camera, screenshot) and moves their bytes as v2 frames, so the relay
/// services, the transfer client and the UI run end to end without a
/// network. Invented data only.
final class RemoteRelayDemoTransfers: ControllerTransferTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.greatlove.rctl.demo-transfers")
    weak var client: ControllerTransferClient?

    private let files = DemoRemoteFilesService()
    private let photos = DemoRemotePhotosService()
    private let camera = DemoRemoteCameraService(initiallyLive: false)
    private let screenshot = DemoRemoteScreenshotService()

    private var nextNumber: UInt32 = 1
    private var nextToken = 1
    private var token: String?
    private var reads: [String: (number: UInt32, data: Data)] = [:]
    private var uploads: [String: Upload] = [:]
    private var uploadNumbers: [UInt32: String] = [:]

    private struct Upload {
        let number: UInt32
        let path: String
        let size: Int
        var data = Data()
        var failed: String?
    }

    static let operations: Set<String> = [
        "confirmation.issue", "files.list", "files.stat", "files.open", "files.upload.begin", "files.upload.commit",
        "files.upload.cancel", "files.delete", "media.browse", "media.preview", "media.original", "media.delete",
        "screen.snapshot", "camera.snapshot", "capture.download", "transfer.status", "transfer.finish",
        "transfer.cancel", "system.tweak_toggle", "system.package_remove", "system.respring",
    ]

    // MARK: Operations

    /// Answers request `id` with a complete reply message for `deliver`.
    func handle(id: UInt64, _ op: String, _ args: [String: Any], deliver: @escaping @Sendable (Data) -> Void) {
        let arguments = Arguments(args)
        Task { [weak self] in
            guard let self else { return }
            // Like a device across the relay.
            try? await Task.sleep(nanoseconds: 90_000_000)
            var body: [String: Any] = ["id": id]
            do {
                body["result"] = try await self.answer(op, arguments.value)
            } catch let failure as Failure {
                body["error"] = failure.code
            } catch {
                body["error"] = "operation_failed"
            }
            if let data = try? JSONSerialization.data(withJSONObject: body) { deliver(data) }
        }
    }

    private struct Failure: Error { let code: String }
    private struct Arguments: @unchecked Sendable {
        let value: [String: Any]
        init(_ value: [String: Any]) { self.value = value }
    }

    private func answer(_ op: String, _ args: [String: Any]) async throws -> [String: Any] {
        let path = args["path"] as? String ?? ""
        let id = args["id"] as? String ?? ""
        switch op {
        case "confirmation.issue":
            return lock.withLock {
                let issued = "demo-token-\(nextToken)"
                nextToken += 1
                token = issued
                return ["token": issued, "expires_in": 30]
            }
        case "files.list":
            let listing = try await mapped { try await self.files.listDirectory(at: path) }
            let items = listing.entries.sorted { $0.name < $1.name }.map {
                ["name": $0.name, "directory": $0.isDirectory, "size": $0.size, "mtime": 1_760_000_000] as [String: Any]
            }
            return ["items": items, "next": NSNull()]
        case "files.open":
            let data = try await fileData(path)
            return open(data, name: (path as NSString).lastPathComponent)
        case "files.upload.begin":
            if args["overwrite"] as? Bool == true { try consumeToken(args) }
            let size = (args["size"] as? NSNumber)?.intValue ?? 0
            return lock.withLock {
                let number = nextNumber
                nextNumber += 1
                let handle = "demo-upload-\(number)"
                uploads[handle] = Upload(number: number, path: path, size: size)
                uploadNumbers[number] = handle
                return ["transfer": handle, "transfer_num": number, "offset": 0, "size": size,
                        "name": (path as NSString).lastPathComponent]
            }
        case "files.upload.commit":
            let handle = args["transfer"] as? String ?? ""
            let upload = try lock.withLock { () -> Upload in
                guard let upload = uploads[handle] else { throw Failure(code: "unknown_transfer") }
                if let failed = upload.failed { throw Failure(code: failed) }
                guard upload.data.count == upload.size else { throw Failure(code: "size_mismatch") }
                guard Self.sha256(upload.data) == args["sha256"] as? String else { throw Failure(code: "integrity_mismatch") }
                uploads.removeValue(forKey: handle)
                uploadNumbers.removeValue(forKey: upload.number)
                return upload
            }
            let staged = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-demo-upload-\(UUID().uuidString)")
            try upload.data.write(to: staged)
            defer { try? FileManager.default.removeItem(at: staged) }
            _ = try await mapped { try await self.files.uploadFile(from: staged, to: upload.path, progress: nil) }
            return ["ok": true, "path": upload.path]
        case "files.upload.cancel", "transfer.cancel":
            let handle = args["transfer"] as? String ?? ""
            lock.withLock {
                reads.removeValue(forKey: handle)
                if let upload = uploads.removeValue(forKey: handle) { uploadNumbers.removeValue(forKey: upload.number) }
            }
            return ["ok": true]
        case "files.delete":
            try consumeToken(args)
            try await mapped { try await self.files.deleteFile(at: path) }
            return ["ok": true]
        case "media.browse":
            let filter = DeviceMediaFilter(rawValue: args["type"] as? String ?? "all") ?? .all
            let cursor = (args["cursor"] as? NSNumber)?.intValue ?? 0
            let page = try await photos.listMedia(filter: filter, query: "", cursor: cursor, limit: 24, refresh: false)
            return ["items": page.items.map(Self.mediaJSON), "total": page.total, "next": page.next.map { $0 as Any } ?? NSNull()]
        case "media.preview":
            let data = try await mapped {
                args["rendition"] as? String == "thumb" ? try await self.photos.thumbnailData(id: id)
                    : try await self.photos.previewData(id: id)
            }
            return open(data, name: "preview.jpg")
        case "media.original":
            let page = try await photos.listMedia(filter: .all, query: "", cursor: 0, limit: 100, refresh: false)
            guard let asset = page.items.first(where: { $0.id == id }) else { throw Failure(code: "not_found") }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-demo-original-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            _ = try await photos.downloadOriginal(asset: asset, motionResource: false, to: scratch, maxBytes: 64 << 20, progress: nil)
            return open(try Data(contentsOf: scratch), name: asset.name)
        case "media.delete":
            try consumeToken(args)
            try await mapped { try await self.photos.deleteAsset(id: id) }
            return ["ok": true]
        case "screen.snapshot":
            return open(try await screenshot.captureFullResolutionPNG(), name: "screenshot.png")
        case "camera.snapshot":
            let position = DeviceCameraPosition(rawValue: args["position"] as? String ?? "back") ?? .back
            return open(try await camera.captureStill(position: position), name: "camera.jpg")
        case "capture.download":
            if args["kind"] as? String == "camera" {
                let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-demo-camera-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: scratch) }
                _ = try await camera.downloadRecording(remotePath: "", to: scratch, progress: nil)
                return open(try Data(contentsOf: scratch), name: "camera.ts")
            }
            var data = Data([0, 0, 0, 0x18])
            data.append(contentsOf: Array("ftypM4A ".utf8))
            data.append(contentsOf: [0, 0, 0, 0])
            data.append(contentsOf: Array("M4A isom".utf8))
            return open(data, name: "microphone.m4a")
        case "transfer.finish":
            let handle = args["transfer"] as? String ?? ""
            let data = try lock.withLock { () -> Data in
                guard let read = reads.removeValue(forKey: handle) else { throw Failure(code: "unknown_transfer") }
                return read.data
            }
            return ["size": data.count, "sha256": Self.sha256(data)]
        case "transfer.status":
            let handle = args["transfer"] as? String ?? ""
            return try lock.withLock {
                guard let upload = uploads[handle] else { throw Failure(code: "unknown_transfer") }
                let state = upload.failed != nil ? "failed" : upload.data.count == upload.size ? "complete" : "active"
                return ["offset": upload.data.count, "size": upload.size, "state": state]
            }
        case "system.tweak_toggle", "system.respring":
            try consumeToken(args)
            return ["ok": true]
        case "system.package_remove":
            try consumeToken(args)
            let package = args["id"] as? String ?? ""
            return ["ok": true, "output": "Removing \(package) (1.0.0) ...", "truncated": false]
        default:
            throw Failure(code: "operation_unavailable")
        }
    }

    private func consumeToken(_ args: [String: Any]) throws {
        try lock.withLock {
            guard let presented = args["token"] as? String else { throw Failure(code: "confirmation_required") }
            guard presented == token else { throw Failure(code: "invalid_or_expired_confirmation") }
            token = nil
        }
    }

    private func fileData(_ path: String) async throws -> Data {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("rctl-demo-file-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        _ = try await mapped { try await self.files.downloadFile(at: path, to: scratch, progress: nil) }
        return try Data(contentsOf: scratch)
    }

    private func mapped<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch RemoteFilesError.notFound {
            throw Failure(code: "not_found")
        } catch RemotePhotosError.assetNotFound {
            throw Failure(code: "not_found")
        } catch RemoteFilesError.invalidPath {
            throw Failure(code: "invalid_argument")
        }
    }

    /// Registers a read and streams it after the reply has been sent.
    private func open(_ data: Data, name: String) -> [String: Any] {
        let (number, handle) = lock.withLock { () -> (UInt32, String) in
            let number = nextNumber
            nextNumber += 1
            let handle = "demo-read-\(number)"
            reads[handle] = (number, data)
            return (number, handle)
        }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.stream(handle) }
        return ["transfer": handle, "transfer_num": number, "size": data.count, "name": name, "etag": "demo-\(data.count)"]
    }

    private func stream(_ handle: String) {
        guard let read = lock.withLock({ reads[handle] }) else { return }
        var offset = 0
        repeat {
            let count = min(16 * 1_024, read.data.count - offset)
            let payload = read.data.subdata(in: offset..<offset + count)
            let frame = ControllerTransferFrame.data(number: read.number, offset: UInt64(offset), payload: payload,
                                                     eof: offset + count == read.data.count)
            client?.receive(frame.encoded())
            offset += count
        } while offset < read.data.count
    }

    // MARK: ControllerTransferTransport

    func controllerTransferBufferedAmount() -> UInt64? { 0 }

    func sendControllerTransferFrame(_ frame: Data) -> ControllerOperationsSendResult {
        let bytes = [UInt8](frame.prefix(16))
        guard bytes.count == 16, bytes[0] == 2 else { return .sent }
        let flags = bytes[1]
        let number = bytes[2..<6].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let payload = frame.dropFirst(16)
        let ack: UInt64? = lock.withLock {
            guard let handle = uploadNumbers[number], var upload = uploads[handle] else { return nil }
            if flags & 2 != 0 {
                upload.failed = String(decoding: payload, as: UTF8.self)
                uploads[handle] = upload
                return nil
            }
            upload.data.append(payload)
            uploads[handle] = upload
            return flags & 1 != 0 || upload.data.count % (1 << 20) < payload.count ? UInt64(upload.data.count) : nil
        }
        if let ack {
            let frame = ControllerTransferFrame(flags: .ack, number: number, offset: ack).encoded()
            queue.async { [weak self] in self?.client?.receive(frame) }
        }
        return .sent
    }

    // MARK: Helpers

    private static func mediaJSON(_ asset: DeviceMediaAsset) -> [String: Any] {
        var object: [String: Any] = [
            "id": asset.id, "name": asset.name, "path": asset.path, "type": asset.kind.rawValue, "size": asset.size,
            "created": asset.created, "animated": asset.isAnimated, "live": asset.isLivePhoto, "deletable": asset.isDeletable,
        ]
        if let width = asset.width { object["width"] = width }
        if let height = asset.height { object["height"] = height }
        if let duration = asset.duration { object["duration"] = duration }
        if let motionPath = asset.motionPath { object["motion_path"] = motionPath }
        if let motionName = asset.motionName { object["motion_name"] = motionName }
        if let motionSize = asset.motionSize { object["motion_size"] = motionSize }
        return object
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
