@preconcurrency import Foundation
import RctlProtocol
import XCTest
@testable import RctlRealtime

/// Regressions from the stage 2 review (S2-I1, I2, I5, I6, I8): late opening
/// replies, read slots held until a cancel is answered, empty frames inside
/// the budgets, duplicate transfer numbers, etag checks before registration,
/// and a failed local file that is not fetched again.
final class ControllerTransferReviewTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = try makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func file() -> URL {
        directory.appendingPathComponent(UUID().uuidString)
    }

    // MARK: S2-I1

    func testAnOpenReplyAfterTheTimeoutIsCancelledOnTheDevice() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.openTimeout = 0.2
        let (client, device) = makeTransferClient(limits: limits)
        device.holdOpeningReplies = true
        device.setObject(randomData(40_000), for: "/var/mobile/late")
        do {
            _ = try await client.download(.file(path: "/var/mobile/late"), to: file())
            XCTFail("The open times out")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .operation(.timedOut))
        }
        XCTAssertFalse(device.operationNames.contains("transfer.cancel"), "Nothing is known to cancel yet")
        // The device answers after all: the transfer it opened is cancelled.
        device.releaseReplies()
        try await device.waitFor { device.operationNames.contains("transfer.cancel") }
        let cancel = try XCTUnwrap(device.requests.first { $0.op == "transfer.cancel" })
        XCTAssertEqual(cancel.args["transfer"] as? String, "t1")
        XCTAssertEqual(client.activeTransferCount, 0)
    }

    func testLateResultsReachOnlyTheirHandlerAndEndWithTheChannel() async throws {
        let (operations, peer) = makeOperationsClient()
        let late = ProgressLog()
        do {
            _ = try await operations.perform("device.info", timeout: 0.05,
                                             lateResult: { result in late.append(result.id, 0) })
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerOperationError, .timedOut)
        }
        let request = try XCTUnwrap(peer.requests.first)
        peer.reply(to: request, error: "busy")
        XCTAssertNil(late.last, "A refusal describes no effect")
        do {
            _ = try await operations.perform("device.info", timeout: 0.05, lateResult: { result in late.append(result.id, 1) })
            XCTFail()
        } catch {}
        let second = try XCTUnwrap(peer.requests.last)
        peer.reply(to: second, result: #"{"name":"Lab iPad"}"#)
        XCTAssertEqual(late.last?.0, second.id)
        do {
            _ = try await operations.perform("device.info", timeout: 0.05, lateResult: { _ in late.append(0, 2) })
            XCTFail()
        } catch {}
        let third = try XCTUnwrap(peer.requests.last)
        operations.transportDidClose()
        peer.reply(to: third, result: #"{"name":"Lab iPad"}"#)
        XCTAssertNotEqual(late.last?.1, 2, "A closed channel forgets late handlers")
    }

    // MARK: S2-I2

    func testAReadSlotStaysTakenUntilTheDeviceAnswersTheCancel() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.reads = 1
        let (client, device) = makeTransferClient(limits: limits)
        device.pauseAfterBytes = 16_384
        device.holdCancels = true
        device.setObject(randomData(40_000), for: "/var/mobile/a")
        device.setObject(randomData(20_000), for: "/var/mobile/b")
        let firstDestination = file()
        let first = Task { try await client.download(.file(path: "/var/mobile/a"), to: firstDestination) }
        try await device.waitFor { device.lastReadHandle != nil }
        first.cancel()
        _ = try? await first.value
        try await device.waitFor { device.operationNames.contains("transfer.cancel") }
        let destination = file()
        let second = Task { try await client.download(.file(path: "/var/mobile/b"), to: destination) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(device.operationNames.filter { $0 == "files.open" }.count, 1,
                       "The device still counts the cancelled read")
        XCTAssertEqual(client.readSlotsInUse, 1)
        device.pauseAfterBytes = nil
        device.releaseCancels()
        let result = try await second.value
        XCTAssertEqual(result.size, 20_000)
        try await device.waitFor { client.readSlotsInUse == 0 }
    }

    // MARK: S2-I5

    func testEmptyFramesAheadOfTheOpeningReplyStayWithinTheBudget() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.earlyFrameBytes = 64 * 1_024
        let (client, device) = makeTransferClient(limits: limits)
        device.holdOpeningReplies = true
        device.pauseAfterBytes = 0
        device.setObject(randomData(10), for: "/var/mobile/e")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/e"), to: destination) }
        try await device.waitFor { device.operationNames.contains("files.open") }
        for _ in 0..<20_000 {
            client.receive(ControllerTransferFrame(number: 1, offset: 0).encoded())
        }
        XCTAssertLessThanOrEqual(client.heldEarlyBytes, limits.earlyFrameBytes)
        XCTAssertLessThanOrEqual(client.heldEarlyBytes / ControllerTransferClient.frameOverheadBytes, 1_024)
        task.cancel()
        _ = try? await task.value
    }

    func testEmptyFramesNeitherQueueWritesNorKeepAStalledDownloadAlive() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.stallTimeout = 0.4
        let (client, device) = makeTransferClient(limits: limits)
        device.pauseAfterBytes = 16_384
        device.setObject(randomData(50_000), for: "/var/mobile/s")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/s"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil && client.activeTransferCount == 1 }
        try await device.waitFor { client.pendingWrites == 0 }
        let flood = Task.detached {
            while !Task.isCancelled {
                for _ in 0..<200 {
                    client.receive(ControllerTransferFrame(number: 1, offset: 16_384).encoded())
                }
                XCTAssertEqual(client.pendingWrites, 0, "An empty frame costs no write")
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        defer { flood.cancel() }
        do {
            _ = try await task.value
            XCTFail("Empty frames are not progress")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .stalled)
        }
    }

    // MARK: S2-I6

    func testADuplicateTransferNumberIsRefusedAndTheEarlierOneFinishes() async throws {
        let (client, device) = makeTransferClient()
        device.pauseAfterBytes = 16_384
        device.forcedNumber = 1
        let first = randomData(40_000)
        device.setObject(first, for: "/var/mobile/one")
        device.setObject(randomData(30_000), for: "/var/mobile/two")
        let firstDestination = file()
        let earlier = Task { try await client.download(.file(path: "/var/mobile/one"), to: firstDestination) }
        try await device.waitFor { device.lastReadHandle != nil && client.activeTransferCount == 1 }
        // The second object streams nothing: its frames would carry the same number.
        device.pauseAfterBytes = 0
        do {
            _ = try await client.download(.file(path: "/var/mobile/two"), to: file())
            XCTFail("A reused number must not replace the running transfer")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .operation(.invalidReply))
        }
        try await device.waitFor { device.requests.contains { $0.op == "transfer.cancel" && $0.args["transfer"] as? String == "t2" } }
        XCTAssertEqual(client.activeTransferCount, 1, "The earlier transfer is untouched")
        device.pauseAfterBytes = nil
        device.resumeStreaming(handle: "t1")
        let result = try await earlier.value
        XCTAssertEqual(result.sha256, FakeTransferDevice.sha256(first))
    }

    func testAnEtagMismatchOnResumeLeavesNothingRegistered() async throws {
        let (client, device) = makeTransferClient()
        device.pauseAfterBytes = 16_384
        device.setObject(randomData(60_000), for: "/var/mobile/v", etag: "v1")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/v"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil }
        try await Task.sleep(nanoseconds: 30_000_000)
        // The device reopens a different version without checking the etag.
        device.etagOverride = "v2"
        device.closeChannel()
        device.openChannel()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .refused(.etagMismatch))
        }
        XCTAssertEqual(client.activeTransferCount, 0, "The refused ticket was never registered")
        try await device.waitFor { device.requests.contains { $0.op == "transfer.cancel" && $0.args["transfer"] as? String == "t2" } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: S2-I8

    func testAFailedLocalFileIsNotFetchedAgainAfterADrop() async throws {
        let disk = DispatchQueue(label: "failing-disk")
        let (client, device) = makeTransferClient(limits: .init(), writeQueue: disk)
        client.sinkFailureAfterBytes = 40_000
        device.pauseAfterBytes = 32_768
        device.setObject(randomData(80_000), for: "/var/mobile/f")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/f"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil && client.activeTransferCount == 1 }
        try await device.waitFor { client.receiveBacklog == 0 }
        device.pauseAfterBytes = nil
        disk.suspend()
        // Frames wait for the disk while the channel drops; the writes then fail.
        device.resumeStreaming(handle: "t1")
        try await Task.sleep(nanoseconds: 50_000_000)
        device.closeChannel()
        device.openChannel()
        disk.resume()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .localFile)
        }
        XCTAssertEqual(device.requests.filter { $0.op == "files.open" }.count, 1, "No second fetch for an unwritable file")
    }
}
