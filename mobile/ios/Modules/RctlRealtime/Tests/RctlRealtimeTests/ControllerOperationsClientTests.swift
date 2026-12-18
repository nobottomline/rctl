@preconcurrency import Foundation
@preconcurrency import LiveKitWebRTC
import RctlProtocol
import XCTest
@testable import RctlRealtime

final class ControllerOperationsClientTests: XCTestCase {
    // MARK: Golden fixtures

    func testRequestFixtureMatchesEncodedRequest() async throws {
        let (client, peer) = makeOperationsClient { request in #"{"id":\#(request.id),"result":{"ok":true}}"# }
        try await client.setClipboard("hello")
        let sent = try XCTUnwrap(peer.requests.first)
        let fixture = try JSONSerialization.jsonObject(with: ProtocolFixtures.data("fixtures/controller-operations/request.json"))
        let encoded = try JSONSerialization.jsonObject(with: sent.raw)
        XCTAssertEqual(encoded as? NSDictionary, fixture as? NSDictionary)
        // Keys are sorted, so a request has one canonical form.
        XCTAssertEqual(String(decoding: sent.raw, as: UTF8.self), #"{"args":{"text":"hello"},"id":1,"op":"clipboard.write"}"#)
    }

    func testReplyFixtures() async throws {
        let replies: [(fixture: String, expected: Result<Void, ControllerOperationError>)] = [
            ("result.json", .success(())),
            ("future-field.json", .success(())),
            ("error.json", .failure(.refused(.permissionDenied))),
            ("invalid-result-and-error.json", .failure(.invalidReply)),
        ]
        for (fixture, expected) in replies {
            let reply = try ProtocolFixtures.string("fixtures/controller-operations/\(fixture)")
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
            let id = try XCTUnwrap((object["id"] as? NSNumber)?.uint64Value)
            let (client, peer) = makeOperationsClient()
            // Ids start at 1; consume ids until the fixture's id is next.
            for _ in 1..<id { _ = try? await client.perform("device.info", timeout: 0.001) }
            let task = Task { try await client.perform("device.info") }
            _ = try await peer.waitForRequests(Int(id))
            peer.reply(reply)
            switch (expected, await task.result) {
            case (.success, .success): break
            case let (.failure(error), .failure(actual)):
                XCTAssertEqual(actual as? ControllerOperationError, error, fixture)
            default:
                XCTFail("\(fixture) produced the wrong outcome")
            }
        }
    }

    func testUncorrelatedAndInvalidIDRepliesCompleteNothing() async throws {
        var limits = ControllerOperationsClient.Limits()
        limits.timeout = 0.3
        let (client, peer) = makeOperationsClient(limits: limits)
        let task = Task { try await client.perform("device.info") }
        _ = try await peer.waitForRequests(1)
        peer.reply(try ProtocolFixtures.string("fixtures/controller-operations/uncorrelated-error.json"))
        peer.reply(#"{"id":1.5,"result":{}}"#)
        peer.reply(#"{"id":0,"result":{}}"#)
        peer.reply(#"{"id":"1","result":{}}"#)
        peer.reply(#"{"id":true,"result":{}}"#)
        peer.reply(#"{"id":9007199254740992,"result":{}}"#)
        peer.reply(#"[{"id":1,"result":{}}]"#)
        XCTAssertEqual(client.outstandingCount, 1)
        peer.reply(#"{"id":1,"result":{"ok":true}}"#)
        _ = try await task.value
    }

    func testClientNeverSendsWhatTheContractRejects() async throws {
        let (client, peer) = makeOperationsClient()
        // invalid-op-case.json: names are case-sensitive.
        let fixture = try JSONSerialization.jsonObject(
            with: ProtocolFixtures.data("fixtures/controller-operations/invalid-op-case.json")) as? [String: Any]
        let op = try XCTUnwrap(fixture?["op"] as? String)
        await assertRefused(.unknownOperation) { try await client.perform(op) }
        await assertRefused(.unknownOperation) { try await client.perform("device.reboot") }
        for reserved in ControllerOperationsContract.reservedArguments {
            await assertRefused(.invalidArgument) { try await client.perform("device.info", [reserved: "x"]) }
        }
        await assertRefused(.invalidArgument) { try await client.perform("device.brightness", ["value": .number(.nan)]) }
        XCTAssertTrue(peer.requests.isEmpty)
        // invalid-args-array.json and the id fixtures cannot be produced: args
        // is a dictionary type and ids are allocated from 1.
    }

    /// Runs every dispatcher golden case through the client: requests the
    /// client must refuse locally are refused with the device's code;
    /// everything else is sent and the device's answer is mapped.
    func testDispatcherGoldenCases() async throws {
        struct Case: Decodable {
            let name: String
            let executor: String
        }
        let data = try ProtocolFixtures.data("fixtures/controller-operations-v1.json")
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        var checked = 0
        for testCase in cases {
            let name = testCase["name"] as? String ?? "?"
            let steps = testCase["steps"] as? [[String: Any]] ?? []
            let peer = FakeOperationsPeer()
            let client = ControllerOperationsClient(transport: peer)
            peer.client = client
            var token: String?
            for step in steps {
                guard let request = step["request"] as? [String: Any],
                      let op = request["op"] as? String,
                      let rawArgs = request["args"] as? [String: Any],
                      let expect = step["expect"] as? [String: Any] else { continue }
                if (request["id"] as? NSNumber)?.intValue == 0 { continue }
                var args = rawArgs.mapValues(operationValue)
                if args["token"] == .string("$token"), let token { args["token"] = .string(token) }
                if let size = (step["request_bytes"] as? NSNumber)?.intValue {
                    args["pad"] = .string(String(repeating: " ", count: try padding(op: op, args: args, total: size)))
                }
                let expectedError = (expect["error"] as? String).flatMap(ControllerOperationErrorCode.init(rawValue:))
                let before = peer.requests.count
                let captureToken = step["capture_token"] as? Bool ?? false
                peer.responder = { request in
                    if let expectedError { return #"{"id":\#(request.id),"error":"\#(expectedError.rawValue)"}"# }
                    let result = captureToken ? #"{"token":"t\#(request.id)","expires_in":30}"# : "{}"
                    return #"{"id":\#(request.id),"result":\#(result)}"#
                }
                do {
                    let result = try await client.perform(op, args)
                    XCTAssertNil(expectedError, "\(name): expected \(expectedError?.rawValue ?? "")")
                    if captureToken {
                        struct Token: Decodable { let token: String }
                        token = try result.decode(Token.self).token
                    }
                } catch let error as ControllerOperationError {
                    XCTAssertEqual(error, expectedError.map { .refused($0) }, name)
                    if peer.requests.count == before {
                        // Refused locally: only rules the client can know.
                        XCTAssertTrue([.unknownOperation, .invalidArgument, .requestTooLarge].contains(expectedError), name)
                    }
                }
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 35)
    }

    private func padding(op: String, args: ControllerOperationArguments, total: Int) throws -> Int {
        // The id of the next request is 1 in a fresh client.
        struct Request: Encodable { let id: UInt64; let op: String; let args: ControllerOperationArguments }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var empty = args
        empty["pad"] = ""
        return total - (try encoder.encode(Request(id: 1, op: op, args: empty)).count)
    }

    func testRequestSizeLimitIsExact() async throws {
        let (client, peer) = makeOperationsClient { request in #"{"id":\#(request.id),"result":{}}"# }
        let base = #"{"args":{"pad":""},"id":1,"op":"device.info"}"#.utf8.count
        _ = try await client.perform("device.info", ["pad": .string(String(repeating: "a", count: 49_152 - base))])
        XCTAssertEqual(peer.requests.last?.raw.count, 49_152)
        await assertRefused(.requestTooLarge) {
            try await client.perform("device.info", ["pad": .string(String(repeating: "a", count: 49_153 - base))])
        }
        XCTAssertEqual(peer.requests.count, 1)
    }

    func testErrorCodesMatchTheGeneratedContract() {
        XCTAssertEqual(Set(ControllerOperationErrorCode.allCases.map(\.rawValue)), ControllerOperationsContract.errors)
        for code in ControllerOperationErrorCode.allCases {
            let text = ControllerOperationError.refused(code).localizedDescription
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains("!"))
        }
    }

    // MARK: Correlation and strict replies

    func testOutOfOrderRepliesCompleteTheirOwnRequests() async throws {
        let (client, peer) = makeOperationsClient()
        let first = Task { try await client.clipboard() }
        _ = try await peer.waitForRequests(1)
        let second = Task { try await client.clipboard() }
        _ = try await peer.waitForRequests(2)
        let third = Task { try await client.clipboard() }
        let requests = try await peer.waitForRequests(3)
        for request in requests.reversed() {
            peer.reply(to: request, result: #"{"text":"r\#(request.id)","truncated":false,"bytes":2}"#)
        }
        let texts = [try await first.value.text, try await second.value.text, try await third.value.text]
        XCTAssertEqual(texts, requests.map { "r\($0.id)" })
    }

    func testStrictResultDecoding() async throws {
        let cases: [(String, ControllerOperationError?)] = [
            (#""result":{"text":"a","truncated":false,"bytes":1,"future":[1,2]}"#, nil),
            (#""result":{"text":5,"truncated":false,"bytes":1}"#, .invalidReply),
            (#""result":{"truncated":false}"#, .invalidReply),
            (#""result":[]"#, .invalidReply),
            (#""result":null"#, .invalidReply),
            (#""error":5"#, .invalidReply),
            (#""error":"""#, .invalidReply),
            (#""note":"neither""#, .invalidReply),
            (#""error":"a_code_from_the_future""#, .unrecognized("a_code_from_the_future")),
        ]
        for (body, expected) in cases {
            let (client, peer) = makeOperationsClient { request in #"{"id":\#(request.id),\#(body)}"# }
            do {
                _ = try await client.clipboard()
                XCTAssertNil(expected, body)
            } catch {
                XCTAssertEqual(error as? ControllerOperationError, expected, body)
            }
            XCTAssertEqual(peer.requests.count, 1)
        }
    }

    func testOversizedReplyFailsItsRequestAtOnce() async throws {
        var limits = ControllerOperationsClient.Limits()
        limits.timeout = 30
        let (client, peer) = makeOperationsClient(limits: limits)
        let task = Task { try await client.perform("device.info") }
        let request = try await peer.waitForRequests(1)[0]
        let padding = String(repeating: "x", count: 65_536)
        peer.reply(to: request, result: #"{"pad":"\#(padding)"}"#)
        do {
            _ = try await task.value
            XCTFail("An oversized reply must not complete the request")
        } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply, "failed at once, not after the timeout")
        }
        XCTAssertEqual(client.outstandingCount, 0, "the slot is free again")
    }

    func testMalformedReplyWithReadableIDFailsItsRequestAtOnce() async throws {
        var limits = ControllerOperationsClient.Limits()
        limits.timeout = 30
        let (client, peer) = makeOperationsClient(limits: limits)
        let task = Task { try await client.perform("device.info") }
        let request = try await peer.waitForRequests(1)[0]
        peer.reply(#"{"id":\#(request.id),"result":{"name":"#)
        do {
            _ = try await task.value
            XCTFail("A malformed reply must not complete the request")
        } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply)
        }
        XCTAssertEqual(client.outstandingCount, 0)
    }

    func testLeadingIDIsReadOnlyFromTheStartOfTheObject() {
        XCTAssertEqual(ControllerOperationsClient.leadingID(in: Data(#"{"id":42,"result":"#.utf8)), 42)
        XCTAssertEqual(ControllerOperationsClient.leadingID(in: Data(" {\n \"id\" : 7 }".utf8)), 7)
        XCTAssertNil(ControllerOperationsClient.leadingID(in: Data(#"{"result":1,"id":42}"#.utf8)))
        XCTAssertNil(ControllerOperationsClient.leadingID(in: Data(#"{"id":"42"}"#.utf8)))
        XCTAssertNil(ControllerOperationsClient.leadingID(in: Data(#"{"id":12345678901234567}"#.utf8)), "beyond 16 digits")
        XCTAssertNil(ControllerOperationsClient.leadingID(in: Data(#"{"id":4"#.utf8)), "cut off")
        XCTAssertNil(ControllerOperationsClient.leadingID(in: Data()))
    }

    // MARK: Limits

    func testInFlightLimitRefusesWithoutSending() async throws {
        let (client, peer) = makeOperationsClient()
        var tasks: [Task<ControllerOperationResult, Error>] = []
        for index in 0..<WireLimits.controllerInFlight {
            // One at a time, so task N owns request N.
            tasks.append(Task { try await client.perform("device.info", timeout: 30) })
            _ = try await peer.waitForRequests(index + 1)
        }
        let requests = peer.requests
        await assertRefused(.busy) { try await client.perform("device.info") }
        XCTAssertEqual(peer.requests.count, WireLimits.controllerInFlight)
        peer.reply(to: requests[0], result: "{}")
        _ = try await tasks[0].value
        let next = Task { try await client.perform("device.info", timeout: 30) }
        let more = try await peer.waitForRequests(WireLimits.controllerInFlight + 1)
        peer.reply(to: more.last!, result: "{}")
        _ = try await next.value
        client.transportDidClose()
        for task in tasks.dropFirst() { _ = await task.result }
    }

    func testRateLimitUsesASlidingSecond() async throws {
        var limits = ControllerOperationsClient.Limits()
        limits.inFlight = 1_000
        let clock = ManualClock()
        let (client, peer) = makeOperationsClient(limits: limits, clock: clock) { request in
            #"{"id":\#(request.id),"result":{}}"#
        }
        for _ in 0..<WireLimits.controllerRequestsPerSecond {
            _ = try await client.perform("device.info")
        }
        await assertRefused(.rateLimited) { try await client.perform("device.info") }
        clock.advance(0.5)
        await assertRefused(.rateLimited) { try await client.perform("device.info") }
        clock.advance(0.51)
        _ = try await client.perform("device.info")
        XCTAssertEqual(peer.requests.count, WireLimits.controllerRequestsPerSecond + 1)
    }

    func testBusyIsRetriedOnlyWhenAsked() async throws {
        var limits = ControllerOperationsClient.Limits()
        limits.busyRetryDelays = [0.01, 0.01]
        let answers = Counter()
        let (client, peer) = makeOperationsClient(limits: limits) { request in
            answers.increment() == 1 ? #"{"id":\#(request.id),"error":"busy"}"# : #"{"id":\#(request.id),"result":{}}"#
        }
        _ = try await client.perform("device.info", retryingBusy: true)
        XCTAssertEqual(peer.requests.count, 2)

        let (plain, plainPeer) = makeOperationsClient { request in #"{"id":\#(request.id),"error":"busy"}"# }
        await assertRefused(.busy) { try await plain.perform("device.brightness", ["value": 0.5]) }
        XCTAssertEqual(plainPeer.requests.count, 1, "Actions are never repeated implicitly")
    }

    // MARK: Timeouts, cancellation, channel loss

    func testTimeoutKeepsTheSlotUntilTheLateReply() async throws {
        var limits = ControllerOperationsClient.Limits()
        limits.timeout = 0.05
        let (client, peer) = makeOperationsClient(limits: limits)
        do {
            _ = try await client.perform("device.info")
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertEqual(error as? ControllerOperationError, .timedOut)
        }
        XCTAssertEqual(client.outstandingCount, 1, "The device still runs the request")
        let late = try XCTUnwrap(peer.requests.first)
        let next = Task { try await client.perform("device.info", timeout: 5) }
        let requests = try await peer.waitForRequests(2)
        peer.reply(to: late, result: #"{"late":true}"#)
        XCTAssertEqual(client.outstandingCount, 1, "The late reply only released its own slot")
        peer.reply(to: requests[1], result: #"{"late":false}"#)
        struct Late: Decodable { let late: Bool }
        let value = try await next.value.decode(Late.self)
        XCTAssertFalse(value.late)
    }

    func testAbandonedSlotIsReleasedAfterTheGracePeriod() async throws {
        var limits = ControllerOperationsClient.Limits()
        limits.timeout = 0.01
        limits.abandonedGrace = 15
        let clock = ManualClock()
        let (client, _) = makeOperationsClient(limits: limits, clock: clock)
        _ = try? await client.perform("device.info")
        XCTAssertEqual(client.outstandingCount, 1)
        clock.advance(15.1)
        XCTAssertEqual(client.outstandingCount, 0)
    }

    func testCancellingTheCallerFailsAtOnceAndDropsTheLateReply() async throws {
        let (client, peer) = makeOperationsClient()
        let task = Task { try await client.perform("device.info") }
        let request = try await peer.waitForRequests(1)[0]
        task.cancel()
        let result = await task.result
        XCTAssertTrue((try? result.get()) == nil)
        if case let .failure(error) = result { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(client.outstandingCount, 1)
        peer.reply(to: request, result: "{}")
        XCTAssertEqual(client.outstandingCount, 0)
    }

    func testAlreadyCancelledCallerSendsNothing() async throws {
        let (client, peer) = makeOperationsClient()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.perform("device.info")
        }
        let result = await task.result
        if case let .failure(error) = result { XCTAssertTrue(error is CancellationError) } else { XCTFail() }
        XCTAssertTrue(peer.requests.isEmpty)
    }

    func testChannelCloseFailsEveryPendingRequest() async throws {
        var limits = ControllerOperationsClient.Limits()
        limits.timeout = 0.01
        let (client, peer) = makeOperationsClient(limits: limits)
        _ = try? await client.perform("device.info")
        let tasks = (0..<3).map { _ in Task { try await client.perform("device.info", timeout: 30) } }
        _ = try await peer.waitForRequests(4)
        client.transportDidClose()
        for task in tasks {
            do {
                _ = try await task.value
                XCTFail("Expected channelClosed")
            } catch {
                XCTAssertEqual(error as? ControllerOperationError, .channelClosed)
            }
        }
        XCTAssertEqual(client.outstandingCount, 0, "Abandoned slots end with the device session")
    }

    func testClosedOrCongestedTransportReleasesTheSlot() async throws {
        let (client, peer) = makeOperationsClient()
        peer.sendResult = .closed
        do { _ = try await client.perform("device.info"); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .channelClosed)
        }
        peer.sendResult = .congested
        do { _ = try await client.perform("device.info"); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .congested)
        }
        XCTAssertEqual(client.outstandingCount, 0)
    }

    func testSessionClientFailsFastWithoutAChannel() async throws {
        let session = RctlRealtimeSession { _ in }
        XCTAssertFalse(session.isChannelOpen(ControllerOperationsContract.operationsChannel))
        do { _ = try await session.controllerOperations.deviceInfo(); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .channelClosed)
        }
    }

    func testAuxiliaryRefusesChannelsFromBeforeAReset() throws {
        let session = RctlRealtimeSession { _ in }
        let peer = try RctlPeerConnectionFactory().makePeerConnection(delegate: session)
        defer { peer.close() }
        let auxiliary = RealtimeAuxiliaryChannels()
        let label = ControllerOperationsContract.operationsChannel
        let early = try XCTUnwrap(peer.dataChannel(forLabel: label, configuration: LKRTCDataChannelConfiguration()))

        // A `didOpen` read the generation, then `stop()` reset the registry
        // before the queued adoption ran.
        let staleGeneration = auxiliary.currentGeneration
        auxiliary.reset()
        XCTAssertEqual(auxiliary.adopt(early, generation: staleGeneration), .stale)
        XCTAssertFalse(auxiliary.isAdopted(early))

        let current = try XCTUnwrap(peer.dataChannel(forLabel: "pointer", configuration: LKRTCDataChannelConfiguration()))
        XCTAssertEqual(auxiliary.adopt(current, generation: auxiliary.currentGeneration), .adopted)
        XCTAssertTrue(auxiliary.isAdopted(current))
        auxiliary.reset()
        XCTAssertFalse(auxiliary.isAdopted(current), "reset detaches every channel")
    }

    func testAuxiliaryNeverAdoptsAClosedChannel() async throws {
        let session = RctlRealtimeSession { _ in }
        let peer = try RctlPeerConnectionFactory().makePeerConnection(delegate: session)
        defer { peer.close() }
        let auxiliary = RealtimeAuxiliaryChannels()
        let channel = try XCTUnwrap(peer.dataChannel(forLabel: "mic-in", configuration: LKRTCDataChannelConfiguration()))
        channel.close()
        let deadline = Date().addingTimeInterval(2)
        while channel.readyState != .closed, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(channel.readyState, .closed)
        XCTAssertEqual(auxiliary.adopt(channel, generation: auxiliary.currentGeneration), .closed)
        XCTAssertFalse(auxiliary.isAdopted(channel))
    }

    func testAuxiliaryResetFailsPendingOperations() async throws {
        let auxiliary = RealtimeAuxiliaryChannels()
        let peer = FakeOperationsPeer()
        let client = ControllerOperationsClient(transport: peer)
        peer.client = client
        auxiliary.setOperationsClient(client)
        let task = Task { try await client.perform("device.info") }
        _ = try await peer.waitForRequests(1)
        auxiliary.reset()
        do { _ = try await task.value; XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .channelClosed)
        }
    }

    // MARK: Confirmation

    func testConfirmationHelper() async throws {
        let (client, peer) = makeOperationsClient { request in
            if request.op == "confirmation.issue" {
                return #"{"id":\#(request.id),"result":{"token":"tok-1","expires_in":30}}"#
            }
            return #"{"id":\#(request.id),"result":{"ok":true}}"#
        }
        await assertRefused(.invalidConfirmation) { try await client.issueConfirmation(for: "device.info", arguments: [:]) }
        await assertRefused(.invalidArgument) {
            try await client.issueConfirmation(for: "system.respring", arguments: ["token": "x"])
        }
        XCTAssertTrue(peer.requests.isEmpty)

        // A non-overwrite upload outside /var/mobile still needs a token; the
        // device resolves the target, so the client must not refuse locally.
        _ = try await client.issueConfirmation(for: "files.upload.begin", arguments: ["path": "/tmp/a", "size": 1, "overwrite": false])
        XCTAssertEqual(peer.requests.map(\.op), ["confirmation.issue"])

        _ = try await client.performConfirmed("system.tweak_toggle", ["name": "ExampleTweak", "enabled": false])
        let requests = Array(peer.requests.dropFirst())
        XCTAssertEqual(requests.map(\.op), ["confirmation.issue", "system.tweak_toggle"])
        XCTAssertEqual(requests[0].args["operation"] as? String, "system.tweak_toggle")
        XCTAssertEqual((requests[0].args["args"] as? NSDictionary), ["name": "ExampleTweak", "enabled": false] as NSDictionary)
        XCTAssertEqual(requests[1].args["token"] as? String, "tok-1")
        XCTAssertEqual(requests[1].args["name"] as? String, "ExampleTweak")

        let upload = try await client.issueConfirmation(
            for: "files.upload.begin", arguments: ["path": "/tmp/a", "size": 1, "overwrite": true])
        XCTAssertEqual(upload, ControllerOperationConfirmation(token: "tok-1", expiresIn: 30))
    }

    func testMalformedConfirmationIsRejected() async throws {
        let (client, _) = makeOperationsClient { request in #"{"id":\#(request.id),"result":{"token":"","expires_in":30}}"# }
        do { _ = try await client.issueConfirmation(for: "system.respring", arguments: [:]); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply)
        }
    }

    // MARK: Helpers

    private func assertRefused<T>(_ code: ControllerOperationErrorCode, file: StaticString = #filePath, line: UInt = #line,
                                  _ work: () async throws -> T) async {
        do {
            _ = try await work()
            XCTFail("Expected \(code.rawValue)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ControllerOperationError, .refused(code), file: file, line: line)
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}
