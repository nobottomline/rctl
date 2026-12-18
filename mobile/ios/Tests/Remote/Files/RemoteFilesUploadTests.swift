import Foundation
import RctlRealtime
import XCTest
@testable import Rctl

/// Uploads: the target folder is checked where the upload goes (not where
/// the user is now), replacement is confirmed, and the staged copy and the
/// transfer state belong to exactly one transfer.
@MainActor
final class RemoteFilesUploadTests: XCTestCase {
    private var tempRoot: URL!
    private var pickedRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-upload-tests-\(UUID().uuidString)", isDirectory: true)
        pickedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-upload-picked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: pickedRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
        try? FileManager.default.removeItem(at: pickedRoot)
    }

    private func makeServices() -> RemoteDeviceServices {
        RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad",
            featureContext: RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: ["files.streaming"],
                                                 channels: [:], connected: true),
            isDemo: true
        )
    }

    private func pickedFile(_ name: String, in directory: URL? = nil) throws -> URL {
        let folder = directory ?? pickedRoot!
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data("example contents".utf8).write(to: url)
        return url
    }

    private func wait(_ timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    func testUploadChecksTheTargetFolderAndReplacesOnlyAfterConfirmation() async throws {
        let service = ScriptedUploadService()
        service.setListing("/var/mobile/Docs", [try DeviceFileEntry(name: "report.txt", isDirectory: false, size: 4)])
        let store = RemoteTransferFileStore(root: tempRoot)
        // The user browses another folder; the upload still targets Docs.
        let model = RemoteFilesModel(services: makeServices(), service: service, fileStore: store, initialPath: "/var/mobile")
        model.start()

        var requests: [RemoteFilesReplaceRequest] = []
        var decide: (@MainActor (Bool) -> Void)?
        var outcomes: [RemoteFilesUploadOutcome] = []
        model.beginUpload(from: try pickedFile("report.txt"), into: "/var/mobile/Docs",
                          confirmReplace: { request, decision in
                              requests.append(request)
                              decide = decision
                          },
                          onFinish: { outcomes.append($0) })

        let asked = await wait { decide != nil }
        XCTAssertTrue(asked, "an existing file in the target folder asks first")
        XCTAssertEqual(requests, [RemoteFilesReplaceRequest(filename: "report.txt", destination: "/var/mobile/Docs/report.txt",
                                                            deviceName: "Test iPad")])
        XCTAssertTrue(service.listedPaths.contains("/var/mobile/Docs"))
        XCTAssertEqual(service.uploads.count, 0, "nothing is sent before the answer")
        XCTAssertEqual(store.outstandingCount, 1, "the staged copy waits for the answer")

        decide?(false)
        let declined = await wait { outcomes == [.declined] }
        XCTAssertTrue(declined)
        XCTAssertEqual(service.uploads.count, 0)
        XCTAssertNil(model.activeTransfer)
        XCTAssertEqual(store.outstandingCount, 0, "declining deletes the staged copy")

        decide = nil
        model.beginUpload(from: try pickedFile("report.txt"), into: "/var/mobile/Docs",
                          confirmReplace: { _, decision in decide = decision },
                          onFinish: { outcomes.append($0) })
        _ = await wait { decide != nil }
        decide?(true)
        let uploaded = await wait { outcomes.count == 2 }
        XCTAssertTrue(uploaded)
        XCTAssertEqual(outcomes.last, .uploaded(name: "report.txt", bytes: 16))
        XCTAssertEqual(service.uploads.map(\.remote), ["/var/mobile/Docs/report.txt"])
        XCTAssertEqual(service.uploads.first?.permissions, 0o600, "the staged copy is owner-only")
        XCTAssertEqual(store.outstandingCount, 0)
    }

    func testUploadNeverReplacesAFolder() async throws {
        let service = ScriptedUploadService()
        service.setListing("/var/mobile", [try DeviceFileEntry(name: "Media", isDirectory: true, size: 0)])
        let store = RemoteTransferFileStore(root: tempRoot)
        let model = RemoteFilesModel(services: makeServices(), service: service, fileStore: store, initialPath: "/var/mobile")

        var outcomes: [RemoteFilesUploadOutcome] = []
        model.beginUpload(from: try pickedFile("Media"), into: "/var/mobile",
                          confirmReplace: { _, _ in XCTFail("A folder is never offered for replacement") },
                          onFinish: { outcomes.append($0) })
        let finished = await wait { !outcomes.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertEqual(outcomes, [.failed(title: "Upload failed",
                                          message: RemoteFilesError.targetIsDirectory("Media").localizedDescription)])
        XCTAssertEqual(service.uploads.count, 0)
        XCTAssertEqual(store.outstandingCount, 0)
    }

    func testCancelledUploadDeletesItsCopyAndCannotTouchTheNextTransfer() async throws {
        let service = ScriptedUploadService()
        service.holdUploads = true
        let store = RemoteTransferFileStore(root: tempRoot)
        let model = RemoteFilesModel(services: makeServices(), service: service, fileStore: store, initialPath: "/var/mobile")

        var outcomes: [RemoteFilesUploadOutcome] = []
        model.beginUpload(from: try pickedFile("clip.mov"), into: "/var/mobile",
                          confirmReplace: { _, _ in }, onFinish: { outcomes.append($0) })
        let uploading = await wait { service.uploadStarts == 1 }
        XCTAssertTrue(uploading)
        XCTAssertEqual(store.outstandingCount, 1)

        model.cancelActiveTransfer()
        XCTAssertNil(model.activeTransfer)
        XCTAssertEqual(store.outstandingCount, 0, "cancel deletes the staged copy at once")

        // A newer transfer starts while the old upload is still finishing.
        service.holdDownloads = true
        let entry = try DeviceFileEntry(name: "log.txt", isDirectory: false, size: 10)
        model.download(RemoteFileRowItem(fullPath: "/var/mobile/log.txt", entry: entry), destination: .share,
                       onReady: { _, _ in }, onFailure: { _ in })
        let downloading = await wait { service.downloadStarts == 1 }
        XCTAssertTrue(downloading)
        let downloadBanner = model.activeTransfer
        XCTAssertEqual(downloadBanner?.title, "Downloading log.txt")

        // The old upload now completes late; it must not clear the download.
        service.holdUploads = false
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.activeTransfer?.title, "Downloading log.txt")
        XCTAssertEqual(store.outstandingCount, 1, "the download keeps its own file")
        XCTAssertTrue(outcomes.isEmpty, "a cancelled upload reports nothing")
        model.cancelActiveTransfer()
        service.holdDownloads = false
    }

    func testBackgroundingDuringStagingLeavesNothingBehind() async throws {
        let service = ScriptedUploadService()
        service.holdListings = true
        let store = RemoteTransferFileStore(root: tempRoot)
        let model = RemoteFilesModel(services: makeServices(), service: service, fileStore: store, initialPath: "/var/mobile")

        model.beginUpload(from: try pickedFile("photo.heic"), into: "/var/mobile",
                          confirmReplace: { _, _ in }, onFinish: { _ in XCTFail("Nothing finishes after backgrounding") })
        let staged = await wait { store.outstandingCount == 1 && service.listedPaths.count == 1 }
        XCTAssertTrue(staged)
        model.suspendForBackground()
        XCTAssertEqual(store.outstandingCount, 0)
        XCTAssertNil(model.activeTransfer)
        service.holdListings = false
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.uploads.count, 0)
    }

    func testPickerInboxCopyIsMovedAndNotLeftBehind() async throws {
        let inbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-tests-\(UUID().uuidString)-Inbox", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: inbox) }
        let picked = try pickedFile("notes.txt", in: inbox)
        XCTAssertTrue(RemoteFilesModel.isPickerInboxCopy(picked))
        XCTAssertFalse(RemoteFilesModel.isPickerInboxCopy(try pickedFile("other.txt")), "a file the app did not receive is kept")

        let service = ScriptedUploadService()
        let model = RemoteFilesModel(services: makeServices(), service: service,
                                     fileStore: RemoteTransferFileStore(root: tempRoot), initialPath: "/var/mobile")
        var outcomes: [RemoteFilesUploadOutcome] = []
        model.beginUpload(from: picked, into: "/var/mobile", confirmReplace: { _, _ in }, onFinish: { outcomes.append($0) })
        let done = await wait { !outcomes.isEmpty }
        XCTAssertTrue(done)
        XCTAssertEqual(outcomes, [.uploaded(name: "notes.txt", bytes: 16)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: picked.path), "the picker's copy is gone")
    }

    func testFolderLoadCutShortByBackgroundingReloadsOnReturn() async throws {
        let service = ScriptedUploadService()
        service.holdListings = true
        let model = RemoteFilesModel(services: makeServices(), service: service,
                                     fileStore: RemoteTransferFileStore(root: tempRoot), initialPath: "/var/mobile")
        model.start()
        let loading = await wait { service.listedPaths.count == 1 }
        XCTAssertTrue(loading)
        model.suspendForBackground()
        XCTAssertEqual(model.phase, .loading)

        service.holdListings = false
        model.resumeFromBackground()
        let loaded = await wait { model.phase == .loaded }
        XCTAssertTrue(loaded, "the screen does not stay loading after returning")
        XCTAssertEqual(service.listedPaths, ["/var/mobile", "/var/mobile"])
    }
}

private final class ScriptedUploadService: RemoteFilesService, @unchecked Sendable {
    struct Upload {
        let remote: String
        let permissions: Int?
    }

    private let lock = NSLock()
    private var listings: [String: [DeviceFileEntry]] = [:]
    private var _listed: [String] = []
    private var _uploads: [Upload] = []
    private var _uploadStarts = 0
    private var _downloadStarts = 0
    private var _holdUploads = false
    private var _holdDownloads = false
    private var _holdListings = false

    var listedPaths: [String] { lock.withLock { _listed } }
    var uploads: [Upload] { lock.withLock { _uploads } }
    var uploadStarts: Int { lock.withLock { _uploadStarts } }
    var downloadStarts: Int { lock.withLock { _downloadStarts } }
    var holdUploads: Bool {
        get { lock.withLock { _holdUploads } }
        set { lock.withLock { _holdUploads = newValue } }
    }
    var holdDownloads: Bool {
        get { lock.withLock { _holdDownloads } }
        set { lock.withLock { _holdDownloads = newValue } }
    }
    var holdListings: Bool {
        get { lock.withLock { _holdListings } }
        set { lock.withLock { _holdListings = newValue } }
    }

    func setListing(_ path: String, _ entries: [DeviceFileEntry]) {
        lock.withLock { listings[path] = entries }
    }

    func listDirectory(at path: String) async throws -> DeviceDirectoryListing {
        lock.withLock { _listed.append(path) }
        while holdListings { try await Task.sleep(nanoseconds: 10_000_000) }
        return try DeviceDirectoryListing(path: path, entries: lock.withLock { listings[path] ?? [] })
    }

    func downloadFile(at path: String, to destination: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        lock.withLock { _downloadStarts += 1 }
        while holdDownloads { try await Task.sleep(nanoseconds: 10_000_000) }
        return 0
    }

    /// Ignores cancellation while held, like a request that completes late.
    func uploadFile(from localFile: URL, to remotePath: String,
                    progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> DeviceFileUploadResult {
        lock.withLock { _uploadStarts += 1 }
        let permissions = (try? FileManager.default.attributesOfItem(atPath: localFile.path)[.posixPermissions] as? NSNumber)?.intValue
        let size = (try? FileManager.default.attributesOfItem(atPath: localFile.path)[.size] as? NSNumber)?.int64Value ?? 0
        while holdUploads { try? await Task.sleep(nanoseconds: 10_000_000) }
        lock.withLock { _uploads.append(Upload(remote: remotePath, permissions: permissions)) }
        return try DeviceFileUploadResult(ok: true, bytes: size)
    }

    func deleteFile(at path: String) async throws {}
}
