@preconcurrency import Foundation
import RctlProtocol
import XCTest
@testable import RctlRealtime

/// The v2 framing against the repository's golden corpus, and the transfer
/// client against an in-memory device: integrity, resume, cancellation,
/// refusal of frames after eof, and bounded memory.
final class ControllerTransferTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = try makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String = UUID().uuidString) -> URL {
        directory.appendingPathComponent(name)
    }

    // MARK: Golden frames

    /// Every case of `protocol/fixtures/controller-transfer-v2.json`, replayed
    /// through the receiver the client uses, gives the expected verdict at
    /// the expected frame (the same replay `protocol/check.mjs` runs).
    func testGoldenCorpusVerdicts() throws {
        let corpus = try XCTUnwrap(try JSONSerialization.jsonObject(with: ProtocolFixtures.data("fixtures/controller-transfer-v2.json"))
            as? [String: Any])
        XCTAssertEqual(corpus["version"] as? Int, 2)
        let cases = try XCTUnwrap(corpus["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        for testCase in cases {
            let name = testCase["name"] as? String ?? "?"
            let direction = testCase["direction"] as? String
            var receiver = ControllerTransferReceiver()
            for transfer in testCase["transfers"] as? [[String: Any]] ?? [] {
                let number = (transfer["transfer_num"] as? NSNumber)?.uint32Value ?? 0
                let kind: ControllerTransferReceiver.Kind = transfer["kind"] as? String == "write" ? .write : .read
                let size = (transfer["size"] as? NSNumber)?.uint64Value ?? 0
                let offset = (transfer["offset"] as? NSNumber)?.uint64Value ?? 0
                receiver.expect(number, kind: kind, size: size, offset: offset)
            }
            var outcome: (code: String, frame: Int)?
            for (index, frame) in (testCase["frames"] as? [Any] ?? []).enumerated() {
                var bytes: Data
                var from = direction == "device_to_controller" ? ControllerTransferReceiver.Side.device : .controller
                if let hex = frame as? String {
                    bytes = try XCTUnwrap(Data(transferHex: hex), name)
                } else {
                    let object = try XCTUnwrap(frame as? [String: Any], name)
                    bytes = try XCTUnwrap(Data(transferHex: object["hex"] as? String ?? ""), name)
                    if let fill = object["payload_fill"] as? [String: Any] {
                        let byte = (fill["byte"] as? NSNumber)?.uint8Value ?? 0
                        let count = (fill["count"] as? NSNumber)?.intValue ?? 0
                        bytes.append(Data(repeating: byte, count: count))
                    }
                    if let sender = object["from"] as? String { from = sender == "device" ? .device : .controller }
                }
                if case let .failure(rejection) = receiver.accept(bytes, from: from) {
                    outcome = (rejection.code.rawValue, index)
                    break
                }
            }
            let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
            if expect["valid"] as? Bool == true {
                XCTAssertNil(outcome?.code, "\(name) should be valid")
            } else {
                XCTAssertEqual(outcome?.code, expect["error"] as? String, name)
                XCTAssertEqual(outcome?.frame, (expect["frame"] as? NSNumber)?.intValue, name)
            }
        }
    }

    func testEncodingMatchesTheGoldenHeader() throws {
        let frame = ControllerTransferFrame.data(number: 7, offset: 5, payload: Data("world".utf8), eof: true)
        XCTAssertEqual(frame.encoded(), Data(transferHex: "02010000000700000000000000050000776f726c64"))
        let ack = ControllerTransferFrame(flags: .ack, number: 9, offset: 3)
        XCTAssertEqual(ack.encoded(), Data(transferHex: "02040000000900000000000000030000"))
        let error = ControllerTransferFrame.error(.fileUnavailable, number: 2, offset: 3)
        XCTAssertEqual(error.encoded(), Data(transferHex: "0202000000020000000000000003000066696c655f756e617661696c61626c65"))
        XCTAssertEqual(try ControllerTransferFrame.parse(error.encoded()).get(), error)
    }

    // MARK: Downloads

    func testDownloadStreamsToAnOwnerOnlyFileAndVerifiesTheDigest() async throws {
        let (client, device) = makeTransferClient()
        let object = randomData(200_000)
        device.setObject(object, for: "/var/mobile/Documents/report.bin")
        let destination = file()
        let progress = ProgressLog()
        let result = try await client.download(.file(path: "/var/mobile/Documents/report.bin"), to: destination,
                                               progress: { progress.append($0, $1) })
        XCTAssertEqual(result.size, 200_000)
        XCTAssertEqual(result.sha256, FakeTransferDevice.sha256(object))
        XCTAssertEqual(result.etag, "e1")
        XCTAssertEqual(try Data(contentsOf: destination), object)
        let permissions = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        XCTAssertEqual(device.operationNames, ["files.open", "transfer.finish"])
        XCTAssertEqual(progress.last?.0, 200_000)
        XCTAssertEqual(client.receiveBacklog, 0)
        XCTAssertEqual(client.activeTransferCount, 0)
    }

    func testEmptyObjectAndEveryOpeningOperation() async throws {
        let (client, device) = makeTransferClient()
        device.setObject(Data(), for: "/tmp/empty")
        device.setObject(Data("png".utf8), for: "screen.snapshot")
        device.setObject(Data("jpg".utf8), for: "camera.snapshot")
        device.setObject(Data("m4a".utf8), for: "capture:microphone")
        device.setObject(Data("thumb".utf8), for: "media.preview:A1")
        device.setObject(Data("orig".utf8), for: "media.original:A1")
        let empty = try await client.download(.file(path: "/tmp/empty"), to: file())
        XCTAssertEqual(empty.size, 0)
        _ = try await client.download(.screenSnapshot, to: file())
        _ = try await client.download(.cameraSnapshot(.front), to: file())
        _ = try await client.download(.capture(.microphone), to: file())
        _ = try await client.download(.mediaPreview(id: "A1", thumbnail: true), to: file())
        let original = file()
        _ = try await client.download(.mediaOriginal(id: "A1"), to: original)
        XCTAssertEqual(try Data(contentsOf: original), Data("orig".utf8))
        let opens = device.requests.filter { $0.op != "transfer.finish" }
        XCTAssertEqual(opens.map(\.op), ["files.open", "screen.snapshot", "camera.snapshot", "capture.download",
                                         "media.preview", "media.original"])
        XCTAssertEqual(opens[2].args["position"] as? String, "front")
        XCTAssertEqual(opens[3].args["kind"] as? String, "microphone")
        XCTAssertEqual(opens[4].args["rendition"] as? String, "thumb")
        XCTAssertNil(opens[0].args["offset"], "A first opening starts at zero")
    }

    func testFramesThatArriveBeforeTheOpeningReplyAreKept() async throws {
        let (client, device) = makeTransferClient()
        device.framesBeforeReply = true
        let object = randomData(90_000)
        device.setObject(object, for: "/var/mobile/early.bin")
        let destination = file()
        _ = try await client.download(.file(path: "/var/mobile/early.bin"), to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), object)
    }

    func testDigestMismatchFailsAndDeletesTheFile() async throws {
        let (client, device) = makeTransferClient()
        device.setObject(randomData(40_000), for: "/var/mobile/a")
        device.finishDigestOverride = String(repeating: "0", count: 64)
        let destination = file()
        do {
            _ = try await client.download(.file(path: "/var/mobile/a"), to: destination)
            XCTFail("A digest mismatch must fail")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .integrityMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCancellingFinishReleasesTheRemoteRead() async throws {
        let (client, device) = makeTransferClient()
        device.withholdFinish = true
        device.setObject(randomData(128), for: "/var/mobile/finish")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/finish"), to: destination) }
        try await device.waitFor { device.operationNames.contains("transfer.finish") }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled finish succeeded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        try await device.waitFor { device.lastReadHandle == nil }
        XCTAssertEqual(device.operationNames, ["files.open", "transfer.finish", "transfer.cancel"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testFinishTimeoutReleasesTheRemoteRead() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.finishTimeout = 0.05
        let (client, device) = makeTransferClient(limits: limits)
        device.withholdFinish = true
        device.setObject(randomData(128), for: "/var/mobile/timeout")
        do {
            _ = try await client.download(.file(path: "/var/mobile/timeout"), to: file())
            XCTFail("Missing finish succeeded")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .operation(.timedOut))
        }
        try await device.waitFor { device.lastReadHandle == nil }
        XCTAssertEqual(device.operationNames.last, "transfer.cancel")
    }

    func testAFrameAfterEOFIsRefusedWithoutTouchingTheFile() async throws {
        let (client, device) = makeTransferClient()
        device.extraFrameAfterEOF = true
        let object = randomData(20_000)
        device.setObject(object, for: "/var/mobile/b")
        let destination = file()
        let result = try await client.download(.file(path: "/var/mobile/b"), to: destination)
        XCTAssertEqual(result.size, 20_000)
        XCTAssertEqual(try Data(contentsOf: destination), object, "The late frame changed nothing")
        XCTAssertEqual(device.operationNames, ["files.open", "transfer.finish"], "No reopen, no cancel")
    }

    func testAnOffsetGapReopensAtTheStoredBytesWithTheFirstEtag() async throws {
        let (client, device) = makeTransferClient()
        device.gapOnce = 16_384
        let object = randomData(70_000)
        device.setObject(object, for: "/var/mobile/gap")
        let destination = file()
        let result = try await client.download(.file(path: "/var/mobile/gap"), to: destination)
        XCTAssertEqual(result.sha256, FakeTransferDevice.sha256(object))
        XCTAssertEqual(try Data(contentsOf: destination), object)
        let opens = device.requests.filter { $0.op == "files.open" }
        XCTAssertEqual(opens.count, 2)
        XCTAssertEqual(opens[1].args["etag"] as? String, "e1")
        XCTAssertNil(opens[1].args["offset"], "Nothing was stored before the gap")
        XCTAssertTrue(device.operationNames.contains("transfer.cancel"), "The broken transfer is released")
    }

    func testResumeAfterTheChannelDropsMidway() async throws {
        let (client, device) = makeTransferClient()
        device.pauseAfterBytes = 49_152
        let object = randomData(120_000)
        device.setObject(object, for: "/var/mobile/big", etag: "v7")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/big"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil }
        try await Task.sleep(nanoseconds: 50_000_000)
        device.pauseAfterBytes = nil
        device.closeChannel()
        try await Task.sleep(nanoseconds: 50_000_000)
        device.openChannel()
        let result = try await task.value
        XCTAssertEqual(result.sha256, FakeTransferDevice.sha256(object))
        XCTAssertEqual(try Data(contentsOf: destination), object)
        let opens = device.requests.filter { $0.op == "files.open" }
        XCTAssertEqual(opens.count, 2)
        XCTAssertEqual((opens[1].args["offset"] as? NSNumber)?.intValue, 49_152, "Resumes at the stored bytes")
        XCTAssertEqual(opens[1].args["etag"] as? String, "v7")
    }

    func testAChangedObjectDoesNotResume() async throws {
        let (client, device) = makeTransferClient()
        device.pauseAfterBytes = 16_384
        device.setObject(randomData(60_000), for: "/var/mobile/c", etag: "old")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/c"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil }
        try await Task.sleep(nanoseconds: 30_000_000)
        device.setObject(randomData(60_000), for: "/var/mobile/c", etag: "new")
        device.closeChannel()
        device.openChannel()
        do {
            _ = try await task.value
            XCTFail("A changed object must not be stitched together")
        } catch {
            XCTAssertEqual((error as? ControllerTransferError)?.code, .etagMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testTheChannelNotComingBackFailsAfterTheResumeWindow() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.resumeWindow = 0.2
        let (client, device) = makeTransferClient(limits: limits)
        device.pauseAfterBytes = 16_384
        device.setObject(randomData(60_000), for: "/var/mobile/d")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/d"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil }
        device.closeChannel()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .channelClosed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testASnapshotIsNotTakenAgainAfterADrop() async throws {
        let (client, device) = makeTransferClient()
        device.pauseAfterBytes = 16_384
        device.setObject(randomData(50_000), for: "screen.snapshot")
        let destination = file()
        let task = Task { try await client.download(.screenSnapshot, to: destination) }
        try await device.waitFor { device.lastReadHandle != nil }
        try await Task.sleep(nanoseconds: 20_000_000)
        device.closeChannel()
        device.openChannel()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .channelClosed)
        }
        XCTAssertEqual(device.requests.filter { $0.op == "screen.snapshot" }.count, 1)
    }

    func testANewDownloadNeedsAnOpenChannel() async throws {
        let (client, device) = makeTransferClient()
        device.closeChannel()
        do {
            _ = try await client.download(.file(path: "/var/mobile/a"), to: file())
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .channelClosed)
        }
        XCTAssertTrue(device.requests.isEmpty, "Nothing is sent without the transfer channel")
    }

    func testCancellingTheCallerCancelsOnTheDeviceAndDeletesTheFile() async throws {
        let (client, device) = makeTransferClient()
        device.pauseAfterBytes = 16_384
        device.setObject(randomData(80_000), for: "/var/mobile/e")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/e"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil }
        try await Task.sleep(nanoseconds: 30_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try await device.waitFor { device.operationNames.contains("transfer.cancel") }
        XCTAssertEqual(client.activeTransferCount, 0)
    }

    func testACancelledOpenStillReleasesTheLateTransfer() async throws {
        let (client, device) = makeTransferClient()
        device.holdOpeningReplies = true
        device.setObject(randomData(30_000), for: "/var/mobile/f")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/f"), to: destination) }
        try await device.waitFor { device.operationNames.contains("files.open") }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        device.releaseReplies()
        try await device.waitFor { device.operationNames.contains("transfer.cancel") }
        let cancel = try XCTUnwrap(device.requests.first { $0.op == "transfer.cancel" })
        XCTAssertEqual(cancel.args["transfer"] as? String, "t1")
    }

    func testADeviceErrorFrameEndsTheTransfer() async throws {
        let (client, device) = makeTransferClient()
        device.errorFrameAfterBytes = (16_384, "file_unavailable")
        device.setObject(randomData(50_000), for: "/var/mobile/g")
        do {
            _ = try await client.download(.file(path: "/var/mobile/g"), to: file())
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .refused(.fileUnavailable))
        }
        XCTAssertEqual(device.requests.filter { $0.op == "files.open" }.count, 1, "A device failure is not retried")
    }

    func testAnObjectLargerThanAllowedIsCancelled() async throws {
        let (client, device) = makeTransferClient()
        device.setObject(randomData(30_000), for: "/var/mobile/h")
        do {
            _ = try await client.download(.file(path: "/var/mobile/h"), to: file(), maximumBytes: 10_000)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .tooLarge(30_000))
        }
        try await device.waitFor { device.operationNames.contains("transfer.cancel") }
    }

    func testAMalformedTicketIsAnInvalidReply() async throws {
        let (client, device) = makeTransferClient()
        device.setObject(Data("x".utf8), for: "/var/mobile/i")
        device.openingReplyOverride = #""result":{"transfer":"t1","transfer_num":0,"size":1,"name":"i"}"#
        do {
            _ = try await client.download(.file(path: "/var/mobile/i"), to: file())
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .operation(.invalidReply))
        }
    }

    func testReceiveBacklogIsBoundedWhileTheDiskIsSlow() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.receiveBacklogBytes = 64 * 1_024
        let disk = DispatchQueue(label: "slow-disk")
        let (client, device) = makeTransferClient(limits: limits, writeQueue: disk)
        device.pauseAfterBytes = 0
        device.setObject(randomData(400_000), for: "/var/mobile/big")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/big"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil && client.activeTransferCount == 1 }
        disk.suspend()
        // Push the whole object while nothing reaches the disk.
        var offset: UInt64 = 0
        var maximum = 0
        while offset < 400_000 {
            let count = UInt64(min(16_384, 400_000 - Int(offset)))
            client.receive(ControllerTransferFrame.data(number: 1, offset: offset, payload: Data(count: Int(count)),
                                                        eof: offset + count == 400_000).encoded())
            maximum = max(maximum, client.receiveBacklog)
            offset += count
        }
        XCTAssertLessThanOrEqual(maximum, limits.receiveBacklogBytes, "Memory never exceeds the bound")
        disk.resume()
        do {
            _ = try await task.value
            XCTFail("An overrun fails the transfer")
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .receiveOverrun)
        }
        XCTAssertEqual(client.receiveBacklog, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testAtMostFourDownloadsAreOpenAtOnce() async throws {
        let (client, device) = makeTransferClient()
        device.pauseAfterBytes = 16_384
        for index in 0..<6 { device.setObject(randomData(40_000), for: "/var/mobile/p\(index)") }
        let destinations = (0..<6).map { _ in file() }
        let tasks = (0..<6).map { index in
            Task { try await client.download(.file(path: "/var/mobile/p\(index)"), to: destinations[index]) }
        }
        try await device.waitFor { device.operationNames.filter { $0 == "files.open" }.count == 4 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(device.operationNames.filter { $0 == "files.open" }.count, 4, "The fifth waits for a slot")
        device.pauseAfterBytes = nil
        for index in 1...6 { device.resumeStreaming(handle: "t\(index)") }
        try await device.waitFor { device.operationNames.filter { $0 == "files.open" }.count == 6 }
        device.resumeStreaming(handle: "t5")
        device.resumeStreaming(handle: "t6")
        for task in tasks { _ = try await task.value }
    }

    func testCancelAllEndsEveryRunningTransfer() async throws {
        let (client, device) = makeTransferClient()
        device.pauseAfterBytes = 16_384
        device.setObject(randomData(40_000), for: "/var/mobile/q")
        let destination = file()
        let task = Task { try await client.download(.file(path: "/var/mobile/q"), to: destination) }
        try await device.waitFor { device.lastReadHandle != nil }
        client.cancelAll()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testAStalledDownloadFails() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.stallTimeout = 0.2
        let (client, device) = makeTransferClient(limits: limits)
        device.pauseAfterBytes = 16_384
        device.setObject(randomData(40_000), for: "/var/mobile/s")
        do {
            _ = try await client.download(.file(path: "/var/mobile/s"), to: file())
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .stalled)
        }
    }

    // MARK: Uploads

    func testUploadSendsExactFramesAndCommitsWithTheDigest() async throws {
        let (client, device) = makeTransferClient()
        let data = randomData(3 * 1_024 * 1_024 + 5)
        let source = file("upload.bin")
        try data.write(to: source)
        let progress = ProgressLog()
        let result = try await client.upload(from: source, to: "/var/mobile/Documents/upload.bin",
                                             progress: { progress.append($0, $1) })
        XCTAssertEqual(result, ControllerUploadResult(path: "/var/mobile/Documents/upload.bin", size: UInt64(data.count)))
        XCTAssertEqual(device.uploadedData, data)
        XCTAssertEqual(device.operationNames, ["files.upload.begin", "files.upload.commit"])
        let begin = try XCTUnwrap(device.requests.first)
        XCTAssertEqual((begin.args["size"] as? NSNumber)?.intValue, data.count)
        XCTAssertEqual(begin.args["overwrite"] as? Bool, false)
        XCTAssertNil(begin.args["token"])
        let commit = try XCTUnwrap(device.requests.last)
        XCTAssertEqual(commit.args["sha256"] as? String, FakeTransferDevice.sha256(data))
        // Every frame is a 16 KiB (or final) data frame; only the last carries eof.
        let frames = try device.framesFromController.map { try ControllerTransferFrame.parse($0).get() }
        XCTAssertTrue(frames.allSatisfy { $0.payload.count <= ControllerTransferFrame.sendPayloadBytes && !$0.isAck && !$0.isError })
        XCTAssertEqual(frames.filter(\.isEOF).count, 1)
        XCTAssertTrue(frames.last?.isEOF == true)
        XCTAssertEqual(progress.last?.0, UInt64(data.count))
        XCTAssertEqual(client.activeTransferCount, 0)
    }

    func testAnEmptyUploadSendsOneEmptyEOFFrame() async throws {
        let (client, device) = makeTransferClient()
        let source = file("empty")
        try Data().write(to: source)
        let result = try await client.upload(from: source, to: "/var/mobile/empty", overwrite: true, token: "tok")
        XCTAssertEqual(result.size, 0)
        let frames = try device.framesFromController.map { try ControllerTransferFrame.parse($0).get() }
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.isEOF, true)
        XCTAssertEqual(frames.first?.payload.count, 0)
        XCTAssertEqual(device.requests.first?.args["token"] as? String, "tok")
        XCTAssertEqual(device.requests.first?.args["overwrite"] as? Bool, true)
    }

    func testUploadWaitsForAcksBeyondTheWindow() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.unackedBytes = 64 * 1_024
        let (client, device) = makeTransferClient(limits: limits)
        device.sendAcks = false
        let data = randomData(256 * 1_024)
        let source = file("window.bin")
        try data.write(to: source)
        let task = Task { try await client.upload(from: source, to: "/var/mobile/window.bin") }
        try await device.waitFor { device.framesFromController.count >= 4 }
        try await Task.sleep(nanoseconds: 150_000_000)
        let sent = device.framesFromController.count
        XCTAssertEqual(sent, 4, "Exactly the unacknowledged window is in flight")
        device.sendAcks = true
        device.ackEvery = 16 * 1_024
        // The device acks what it has; the client continues.
        device.push(ControllerTransferFrame(flags: .ack, number: 1, offset: 64 * 1_024))
        let result = try await task.value
        XCTAssertEqual(result.size, UInt64(data.count))
        XCTAssertEqual(device.uploadedData, data)
    }

    func testADroppedFinalAckIsRecoveredFromTheStatus() async throws {
        let (client, device) = makeTransferClient()
        device.sendFinalAck = false
        let data = randomData(100_000)
        let source = file("noack.bin")
        try data.write(to: source)
        let started = Date()
        let result = try await client.upload(from: source, to: "/var/mobile/noack.bin")
        XCTAssertEqual(result.size, 100_000)
        XCTAssertTrue(device.operationNames.contains("transfer.status"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testCommitRetriesWhileBytesAreInFlight() async throws {
        let (client, device) = makeTransferClient()
        device.commitSizeMismatches = 2
        let source = file("retry.bin")
        try randomData(20_000).write(to: source)
        _ = try await client.upload(from: source, to: "/var/mobile/retry.bin")
        XCTAssertEqual(device.operationNames.filter { $0 == "files.upload.commit" }.count, 3)
    }

    func testUploadPausesWhileTheSendBufferIsFull() async throws {
        let (client, device) = makeTransferClient()
        device.setBuffered(300 * 1_024)
        let source = file("buffer.bin")
        try randomData(40_000).write(to: source)
        let task = Task { try await client.upload(from: source, to: "/var/mobile/buffer.bin") }
        try await device.waitFor { device.operationNames.contains("files.upload.begin") }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(device.framesFromController.isEmpty, "Nothing is sent above the high-water mark")
        device.setBuffered(0)
        _ = try await task.value
        XCTAssertEqual(device.framesFromController.count, 3)
    }

    func testCancellingAnUploadAbortsAndDeletesTheDeviceTemporary() async throws {
        let (client, device) = makeTransferClient()
        device.setBuffered(300 * 1_024)
        let source = file("cancel.bin")
        try randomData(40_000).write(to: source)
        let task = Task { try await client.upload(from: source, to: "/var/mobile/cancel.bin") }
        try await device.waitFor { device.operationNames.contains("files.upload.begin") }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        try await device.waitFor { device.operationNames.contains("files.upload.cancel") }
        let frames = try device.framesFromController.map { try ControllerTransferFrame.parse($0).get() }
        XCTAssertEqual(frames.last?.errorCode, .accessEnded, "An error frame stops the device writing at once")
        XCTAssertEqual(client.activeTransferCount, 0)
    }

    func testADeviceRefusalOfAnUploadFrameEndsTheUpload() async throws {
        let (client, device) = makeTransferClient()
        let source = file("refused.bin")
        try randomData(40_000).write(to: source)
        device.setBuffered(300 * 1_024)
        let task = Task { try await client.upload(from: source, to: "/var/mobile/refused.bin") }
        // The device answers frames; the upload is registered before any is sent.
        try await device.waitFor { client.activeTransferCount == 1 }
        device.push(.error(.insufficientSpace, number: 1, offset: 0))
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .refused(.insufficientSpace))
        }
    }

    func testAnUploadContinuesWhenTheDeviceSessionSurvivesAChannelDrop() async throws {
        let (client, device) = makeTransferClient()
        device.sendAcks = false
        var limits = client.limits
        limits.unackedBytes = 32 * 1_024
        let (paced, pacedDevice) = makeTransferClient(limits: limits)
        pacedDevice.sendAcks = false
        let data = randomData(64 * 1_024)
        let source = file("resume.bin")
        try data.write(to: source)
        let task = Task { try await paced.upload(from: source, to: "/var/mobile/resume.bin") }
        try await pacedDevice.waitFor { pacedDevice.framesFromController.count >= 2 }
        pacedDevice.closeChannel(keepSession: true)
        pacedDevice.sendAcks = true
        pacedDevice.openChannel()
        let result = try await task.value
        XCTAssertEqual(result.size, UInt64(data.count))
        XCTAssertEqual(pacedDevice.uploadedData, data)
        XCTAssertTrue(pacedDevice.operationNames.contains("transfer.status"))
        withExtendedLifetime((client, device)) {}
    }

    func testAnUploadFailsWhenANewDeviceSessionForgotIt() async throws {
        var limits = ControllerTransferClient.Limits()
        limits.unackedBytes = 32 * 1_024
        let (client, device) = makeTransferClient(limits: limits)
        device.sendAcks = false
        let source = file("lost.bin")
        try randomData(64 * 1_024).write(to: source)
        let task = Task { try await client.upload(from: source, to: "/var/mobile/lost.bin") }
        try await device.waitFor { device.framesFromController.count >= 2 }
        device.closeChannel()
        device.openChannel()
        do {
            _ = try await task.value
            XCTFail()
        } catch {
            XCTAssertEqual(error as? ControllerTransferError, .channelClosed)
        }
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(UInt64, UInt64)] = []

    func append(_ done: UInt64, _ total: UInt64) {
        lock.withLock { values.append((done, total)) }
    }

    var last: (UInt64, UInt64)? { lock.withLock { values.last } }
}

extension Data {
    init?(transferHex hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
