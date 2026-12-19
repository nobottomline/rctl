@preconcurrency import Foundation
import XCTest
@testable import RctlRealtime

final class ControllerCancelRetryTests: XCTestCase {
    private func cancelRead(_ responses: [FakeTransferDevice.CancelResponse],
                            delays: [TimeInterval] = [0, 0, 0, 0, 0],
                            timeout: TimeInterval = 10) async throws -> (ControllerTransferClient, FakeTransferDevice) {
        var limits = ControllerTransferClient.Limits()
        limits.cancelRetryDelays = delays
        limits.reads = 1
        var operations = ControllerOperationsClient.Limits()
        operations.timeout = timeout
        let (client, device) = makeTransferClient(limits: limits, operationLimits: operations)
        device.cancelResponses = responses
        device.pauseAfterBytes = 1
        device.setObject(randomData(40_000), for: "/var/mobile/read")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let task = Task { try await client.download(.file(path: "/var/mobile/read"), to: file) }
        try await device.waitFor { device.lastReadHandle != nil }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected a cancelled read")
        } catch is CancellationError {}
        try await device.waitFor { device.operationNames.contains("transfer.cancel") }
        return (client, device)
    }

    func testTransientFailuresRetryTheSameReadUntilReleased() async throws {
        let (client, device) = try await cancelRead([.refusal("rate_limited"), .congested, .refusal("busy")])
        try await device.waitFor { client.readSlotsInUse == 0 }
        XCTAssertNil(device.lastReadHandle)
        let cancels = device.requests.filter { $0.op == "transfer.cancel" }
        XCTAssertEqual(cancels.compactMap { $0.args["transfer"] as? String }, Array(repeating: "t1", count: 4))
    }

    func testBusyDoesNotMultiplyTheRetryBudget() async throws {
        let (client, device) = try await cancelRead(Array(repeating: .refusal("busy"), count: 8), delays: [0, 0])
        try await device.waitFor { client.readSlotsInUse == 0 }
        XCTAssertEqual(device.operationNames.filter { $0 == "transfer.cancel" }.count, 3)
    }

    func testSecondTimeoutEndsRetriesEvenAcrossCongestion() async throws {
        let (client, device) = try await cancelRead([.noReply, .congested, .noReply], timeout: 0.1)
        try await device.waitFor { client.readSlotsInUse == 0 }
        XCTAssertEqual(device.operationNames.filter { $0 == "transfer.cancel" }.count, 3)
    }

    func testPermanentErrorsAndClosedTransportStopImmediately() async throws {
        for response in [FakeTransferDevice.CancelResponse.refusal("unknown_transfer"), .closed] {
            let (client, device) = try await cancelRead([response])
            try await device.waitFor { client.readSlotsInUse == 0 }
            XCTAssertEqual(device.operationNames.filter { $0 == "transfer.cancel" }.count, 1)
        }
    }

    func testClosingDuringBackoffReleasesSlotWithoutRetryingOnNewPeer() async throws {
        let (client, device) = try await cancelRead([.congested], delays: [30])
        XCTAssertEqual(client.readSlotsInUse, 1)
        device.closeChannel()
        device.openChannel()
        try await device.waitFor { client.readSlotsInUse == 0 }
        XCTAssertEqual(device.operationNames.filter { $0 == "transfer.cancel" }.count, 1)
    }

    func testOpeningReplyFromRetiredPeerDoesNotCancelOnReplacement() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.resumeAttempts = 0
        let (client, device) = makeTransferClient(limits: limits)
        device.holdOpeningReplies = true
        device.setObject(randomData(128), for: "/var/mobile/late")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let task = Task { try await client.download(.file(path: "/var/mobile/late"), to: file) }
        try await device.waitFor { device.lastReadHandle != nil }
        device.closeChannel()
        device.openChannel()
        device.releaseReplies()
        do {
            _ = try await task.value
            XCTFail("The old ticket cannot be used on a replacement peer")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .channelClosed)
        }
        XCTAssertEqual(client.readSlotsInUse, 0)
        XCTAssertEqual(device.operationNames, ["files.open"])
    }

    func testUploadCancelRetriesAndRemovesTemporary() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.cancelRetryDelays = [0, 0]
        let (client, device) = makeTransferClient(limits: limits)
        device.cancelResponses = [.refusal("rate_limited"), .congested]
        device.setBuffered(300 * 1_024)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try randomData(40_000).write(to: file)
        let task = Task { try await client.upload(from: file, to: "/var/mobile/upload") }
        try await device.waitFor { device.uploadedData != nil }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected a cancelled upload")
        } catch is CancellationError {}
        try await device.waitFor { device.uploadedData == nil }
        XCTAssertEqual(device.operationNames.filter { $0 == "files.upload.cancel" }.count, 3)
    }

    func testBusyOpenRetriesOnTheOriginalPeer() async throws {
        var operations = ControllerOperationsClient.Limits()
        operations.busyRetryDelays = [0]
        let (client, device) = makeTransferClient(operationLimits: operations)
        let data = randomData(128)
        device.setObject(data, for: "/var/mobile/retry")
        device.refuseNextOpenAsBusy = true
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        _ = try await client.download(.file(path: "/var/mobile/retry"), to: file)
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertEqual(device.operationNames, ["files.open", "files.open", "transfer.finish"])
        XCTAssertNil(device.lastReadHandle)
    }

    func testBusyReadDoesNotOpenOnReplacementPeer() async throws {
        try await checkBusyOpen(upload: false)
    }

    func testBusyUploadDoesNotOpenOnReplacementPeer() async throws {
        try await checkBusyOpen(upload: true)
    }

    private func checkBusyOpen(upload: Bool) async throws {
        var operations = ControllerOperationsClient.Limits()
        operations.busyRetryDelays = [0.5]
        var limits = ControllerTransferClient.Limits()
        limits.resumeAttempts = 0
        let (client, device) = makeTransferClient(limits: limits, operationLimits: operations)
        let path = "/var/mobile/busy"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        if upload { try randomData(128).write(to: file) }
        else { device.setObject(randomData(128), for: path) }
        device.refuseNextOpenAsBusy = true
        let task = Task {
            if upload { _ = try await client.upload(from: file, to: path) }
            else { _ = try await client.download(.file(path: path), to: file) }
        }
        let operation = upload ? "files.upload.begin" : "files.open"
        try await device.waitFor { device.operationNames == [operation] && device.operations?.outstandingCount == 0 }
        device.closeChannel()
        device.openChannel()
        do {
            try await task.value
            XCTFail("An opening request must stay on its original peer")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .channelClosed)
        }
        XCTAssertEqual(device.operationNames, [operation])
        XCTAssertNil(device.lastReadHandle)
        XCTAssertNil(device.uploadedData)
    }

    func testReadIsReleasedWhenBulkChannelBecomesUnavailableBeforeRegistration() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.resumeAttempts = 0
        let (client, device) = makeTransferClient(limits: limits)
        device.holdOpeningReplies = true
        device.setObject(randomData(128), for: "/var/mobile/closing")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let task = Task { try await client.download(.file(path: "/var/mobile/closing"), to: file) }
        try await device.waitFor { device.lastReadHandle != nil }
        device.beginClosingChannel()
        device.releaseReplies()
        do {
            _ = try await task.value
            XCTFail("A read needs an open bulk channel")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .channelClosed)
        }
        try await device.waitFor { device.lastReadHandle == nil && client.readSlotsInUse == 0 }
        XCTAssertEqual(device.operationNames, ["files.open", "transfer.cancel"])
    }
}
