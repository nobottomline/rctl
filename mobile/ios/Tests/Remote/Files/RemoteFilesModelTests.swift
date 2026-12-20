import Foundation
import RctlRealtime
import XCTest
@testable import Rctl

@MainActor
final class RemoteFilesModelTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rctl-files-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
        tempRoot = nil
    }

    private func makeServices(isLocal: Bool, features: Set<String>? = ["files.streaming", "destructive.confirmation"]) -> RemoteDeviceServices {
        let context = RemoteFeatureContext(
            isLocal: isLocal,
            scopes: isLocal ? nil : ["screen.view", "device.control", "files.read", "files.write"],
            deviceFeatures: features,
            channels: ["control": .open],
            connected: true
        )
        return RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad",
            featureContext: context,
            isDemo: true
        )
    }

    private func waitUntil(_ timeout: TimeInterval = 2.0, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testRelayGatingBlocksAllRequests() async {
        let spy = SpyFilesService()
        let services = makeServices(isLocal: false)
        let store = RemoteTransferFileStore(root: tempRoot)
        let model = RemoteFilesModel(services: services, service: spy, fileStore: store)

        model.start()
        XCTAssertEqual(model.phase, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertFalse(model.canWrite)
        XCTAssertEqual(spy.listCount, 0)

        let entry = try! DeviceFileEntry(name: "notes.txt", isDirectory: false, size: 12)
        let item = RemoteFileRowItem(fullPath: "/notes.txt", entry: entry)
        var failureMessage: String?
        model.download(item, destination: .share, onReady: { _, _ in
            XCTFail("Relay download must never succeed")
        }, onFailure: { msg in
            failureMessage = msg
        })
        XCTAssertNotNil(failureMessage)
        XCTAssertEqual(spy.downloadCount, 0)

        do {
            try await model.deleteConfirmed(at: "/notes.txt")
            XCTFail("Relay delete must fail closed")
        } catch let error as RemoteFilesError {
            XCTAssertEqual(error, .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(spy.deleteCount, 0)
    }

    func testSortingKeepsFoldersFirstAndFilteringMatchesCaseInsensitively() async {
        let service = DemoRemoteFilesService()
        let services = makeServices(isLocal: true)
        let model = RemoteFilesModel(services: services, service: service, fileStore: RemoteTransferFileStore(root: tempRoot), initialPath: "/var/mobile")

        model.start()
        let loaded = await waitUntil { model.phase == .loaded }
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.currentPath, "/var/mobile")

        // Folders always come before files across every sort mode.
        for sort in RemoteFilesSort.allCases {
            model.setSortOrder(sort)
            let sawFile = model.visibleItems.firstIndex(where: { !$0.isDirectory }) ?? model.visibleItems.count
            let lastDir = model.visibleItems.lastIndex(where: { $0.isDirectory }) ?? -1
            XCTAssertLessThan(lastDir, sawFile, "Folders must stay before files in sort \(sort)")
        }

        // Size descending orders files by largest first.
        model.setSortOrder(.sizeDescending)
        let filesOnly = model.visibleItems.filter { !$0.isDirectory }
        XCTAssertGreaterThanOrEqual(filesOnly.count, 2)
        XCTAssertGreaterThanOrEqual(filesOnly[0].size, filesOnly[1].size)

        // Search filters within the current folder.
        model.setSearchQuery("NOTES")
        XCTAssertEqual(model.visibleItems.map(\.name), ["notes.txt"])
        model.setSearchQuery("")
        XCTAssertGreaterThan(model.visibleItems.count, 1)

        // Up navigation returns to /var.
        XCTAssertTrue(model.canNavigateUp)
        model.navigateUp()
        let movedUp = await waitUntil { model.currentPath == "/var" && model.phase == .loaded }
        XCTAssertTrue(movedUp)
    }

    func testDownloadCancellationRemovesTempFile() async {
        let spy = SpyFilesService(stallDownloads: true)
        let services = makeServices(isLocal: true)
        let store = RemoteTransferFileStore(root: tempRoot)
        let model = RemoteFilesModel(services: services, service: spy, fileStore: store)

        let entry = try! DeviceFileEntry(name: "large.bin", isDirectory: false, size: 10_000)
        let item = RemoteFileRowItem(fullPath: "/large.bin", entry: entry)
        model.download(item, destination: .share, onReady: { _, _ in
            XCTFail("Cancelled download must not finish")
        }, onFailure: { _ in
            XCTFail("Cancellation must not emit failure toast")
        })

        let started = await waitUntil { spy.downloadCount == 1 && store.outstandingCount == 1 }
        XCTAssertTrue(started)
        XCTAssertNotNil(model.activeTransfer)

        model.cancelActiveTransfer()
        XCTAssertNil(model.activeTransfer)
        XCTAssertEqual(store.outstandingCount, 0)
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        XCTAssertTrue(remaining.isEmpty, "Cancelled download temp directory must be removed")
    }

    func testSessionInvalidationCancelsWorkAndCleansTempFiles() async {
        let spy = SpyFilesService(stallDownloads: true)
        let services = makeServices(isLocal: true)
        let store = RemoteTransferFileStore(root: tempRoot)
        let model = RemoteFilesModel(services: services, service: spy, fileStore: store)

        let entry = try! DeviceFileEntry(name: "trace.log", isDirectory: false, size: 2_048)
        model.download(RemoteFileRowItem(fullPath: "/trace.log", entry: entry), destination: .share, onReady: { _, _ in }, onFailure: { _ in })
        let started = await waitUntil { store.outstandingCount == 1 }
        XCTAssertTrue(started)

        services.invalidate()
        XCTAssertNil(model.activeTransfer)
        XCTAssertEqual(store.outstandingCount, 0)
    }

    func testDeleteRemovesEntryFromDemoTree() async throws {
        let service = DemoRemoteFilesService()
        let services = makeServices(isLocal: true)
        let model = RemoteFilesModel(services: services, service: service, fileStore: RemoteTransferFileStore(root: tempRoot), initialPath: "/var/mobile")

        model.start()
        let loaded = await waitUntil { model.phase == .loaded }
        XCTAssertTrue(loaded)
        XCTAssertTrue(model.visibleItems.contains { $0.name == "notes.txt" })

        try await model.deleteConfirmed(at: "/var/mobile/notes.txt")
        XCTAssertFalse(model.visibleItems.contains { $0.name == "notes.txt" })
    }
}

private final class SpyFilesService: RemoteFilesService, @unchecked Sendable {
    private let lock = NSLock()
    private let stallDownloads: Bool
    private var _listCount = 0
    private var _downloadCount = 0
    private var _uploadCount = 0
    private var _deleteCount = 0

    init(stallDownloads: Bool = false) {
        self.stallDownloads = stallDownloads
    }

    var listCount: Int { lock.withLock { _listCount } }
    var downloadCount: Int { lock.withLock { _downloadCount } }
    var uploadCount: Int { lock.withLock { _uploadCount } }
    var deleteCount: Int { lock.withLock { _deleteCount } }

    func listDirectory(at path: String) async throws -> DeviceDirectoryListing {
        lock.withLock { _listCount += 1 }
        return try DeviceDirectoryListing(path: path, entries: [])
    }

    func downloadFile(at path: String, to destination: URL, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> Int64 {
        lock.withLock { _downloadCount += 1 }
        progress?(128, 10_000)
        if stallDownloads {
            while true {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        try Data("ok".utf8).write(to: destination)
        return 2
    }

    func uploadFile(from localFile: URL, to remotePath: String, progress: (@Sendable (Int64, Int64?) -> Void)?) async throws -> DeviceFileUploadResult {
        lock.withLock { _uploadCount += 1 }
        return try DeviceFileUploadResult(ok: true, bytes: 0)
    }

    func deleteFile(at path: String) async throws {
        lock.withLock { _deleteCount += 1 }
    }
}
