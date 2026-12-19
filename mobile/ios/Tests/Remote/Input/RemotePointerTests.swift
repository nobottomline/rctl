import XCTest
@testable import Rctl

@MainActor
private final class FakePointerTransport: RemotePointerTransport {
    var reliableOpen = true
    var motionOpen = true
    var acceptsReliable = true
    var reliable: [[String: Any]] = []
    var motion: [[String: Any]] = []

    func sendReliable(_ data: Data) -> Bool {
        guard reliableOpen, acceptsReliable else { return false }
        XCTAssertLessThanOrEqual(data.count, RemotePointerRequest.maximumBytes)
        reliable.append(try! JSONSerialization.jsonObject(with: data) as! [String: Any])
        return true
    }

    func sendMotion(_ data: Data) -> Bool {
        guard motionOpen else { return false }
        motion.append(try! JSONSerialization.jsonObject(with: data) as! [String: Any])
        return true
    }

    func id(_ index: Int) -> Int { reliable[index]["id"] as! Int }
    func actions() -> [String] { reliable.map { $0["action"] as! String } }
}

private func reply(id: Int, active: Bool = true, sequence: Int = 0) -> Data {
    Data("{\"id\":\(id),\"ok\":true,\"pointer_version\":1,\"active\":\(active),\"lease_ms\":1500,\"sequence\":\(sequence)}".utf8)
}

final class RemotePointerProtocolTests: XCTestCase {
    private let owner = String(repeating: "ab", count: 16)

    func testRequestsEncodeTheWireContract() throws {
        let acquire = try JSONSerialization.jsonObject(with: RemotePointerRequest.acquire(owner: owner).encoded(id: 7)) as! [String: Any]
        XCTAssertEqual(acquire["id"] as? Int, 7)
        XCTAssertEqual(acquire["action"] as? String, "acquire")
        XCTAssertEqual(acquire["owner"] as? String, owner)

        let state = RemotePointerRequest.state(owner: owner, sequence: 3, buttons: 5, dx: 1.25, dy: -0.5, wheel: 0)
        XCTAssertEqual(String(decoding: state.encoded(id: 9), as: UTF8.self),
                       "{\"id\":9,\"action\":\"state\",\"owner\":\"\(owner)\",\"sequence\":3,\"buttons\":5,\"dx\":1.25,\"dy\":-0.5,\"wheel\":0}")
        let move = try JSONSerialization.jsonObject(with: RemotePointerRequest.move(owner: owner, sequence: 4, dx: 3, dy: 4, wheel: -2.5).encoded(id: 4)) as! [String: Any]
        XCTAssertNil(move["buttons"], "Motion cannot change held buttons")
        XCTAssertEqual(move["wheel"] as? Double, -2.5)
    }

    func testNumbersAreClampedFiniteAndShort() {
        XCTAssertEqual(RemotePointerRequest.number(5000, limit: 2048), "2048")
        XCTAssertEqual(RemotePointerRequest.number(-5000, limit: 2048), "-2048")
        XCTAssertEqual(RemotePointerRequest.number(.infinity, limit: 2048), "0")
        XCTAssertEqual(RemotePointerRequest.number(.nan, limit: 2048), "0")
        XCTAssertEqual(RemotePointerRequest.number(0.0004, limit: 2048), "0")
        XCTAssertEqual(RemotePointerRequest.number(-0.25, limit: 2048), "-0.25")
        XCTAssertEqual(RemotePointerRequest.number(1.0 / 3.0, limit: 2048), "0.333")
        XCTAssertEqual(RemotePointerRequest.number(200, limit: 120), "120")
        let buttons = RemotePointerRequest.state(owner: owner, sequence: 1, buttons: 99, dx: 0, dy: 0, wheel: 0).encoded(id: 1)
        XCTAssertTrue(String(decoding: buttons, as: UTF8.self).contains("\"buttons\":31"))
    }

    func testRepliesParseStrictly() {
        XCTAssertEqual(RemotePointerReply.parse(reply(id: 3, sequence: 2)), .success(id: 3, active: true, sequence: 2))
        XCTAssertEqual(RemotePointerReply.parse(Data("{\"id\":4,\"error\":\"pointer_busy\"}".utf8)), .failure(id: 4, code: "pointer_busy"))
        // Wrong version, lease or types are a failure for that request, not success.
        XCTAssertEqual(RemotePointerReply.parse(Data("{\"id\":5,\"ok\":true,\"pointer_version\":2,\"active\":true,\"lease_ms\":1500,\"sequence\":0}".utf8)),
                       .failure(id: 5, code: "invalid_pointer_response"))
        XCTAssertEqual(RemotePointerReply.parse(Data("{\"id\":5,\"ok\":1,\"pointer_version\":1,\"active\":true,\"lease_ms\":1500,\"sequence\":0}".utf8)),
                       .failure(id: 5, code: "invalid_pointer_response"))
        XCTAssertEqual(RemotePointerReply.parse(Data("{\"id\":5,\"ok\":true,\"pointer_version\":1,\"active\":1,\"lease_ms\":1500,\"sequence\":0}".utf8)),
                       .failure(id: 5, code: "invalid_pointer_response"))
        // Malformed envelopes acknowledge nothing.
        XCTAssertNil(RemotePointerReply.parse(Data("not json".utf8)))
        XCTAssertNil(RemotePointerReply.parse(Data("[1,2]".utf8)))
        XCTAssertNil(RemotePointerReply.parse(Data("{\"id\":true,\"ok\":true}".utf8)))
        XCTAssertNil(RemotePointerReply.parse(Data("{\"id\":-1,\"error\":\"x\"}".utf8)))
        XCTAssertNil(RemotePointerReply.parse(Data("{\"id\":1.5,\"error\":\"x\"}".utf8)))
        XCTAssertNil(RemotePointerReply.parse(Data(repeating: 0x20, count: 3000)))
        XCTAssertNil(RemotePointerReply.parse(Data()))
    }

    func testOwnersAreFreshHexTokens() {
        let first = RemotePointerClient.randomOwner()
        let second = RemotePointerClient.randomOwner()
        XCTAssertEqual(first.count, 32)
        XCTAssertTrue(first.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertNotEqual(first, second)
    }
}

@MainActor
final class RemotePointerClientTests: XCTestCase {
    private var transport: FakePointerTransport!
    private var client: RemotePointerClient!
    private var statuses: [RemotePointerStatus] = []

    override func setUp() async throws {
        transport = FakePointerTransport()
        client = RemotePointerClient(transport: transport, makeOwner: { String(repeating: "0f", count: 16) })
        statuses = []
        client.onStatusChange = { [unowned self] in self.statuses.append($0) }
    }

    private func activate(at now: TimeInterval = 0) {
        client.start(now: now)
        XCTAssertEqual(client.status.mode, .connecting)
        client.receive(reply(id: transport.id(0)), now: now)
        XCTAssertEqual(client.status.mode, .active)
    }

    /// Answers every outstanding state request in order.
    private func acknowledgeStates(from index: Int, now: TimeInterval) {
        for request in transport.reliable[index...] where request["action"] as? String == "state" {
            client.receive(reply(id: request["id"] as! Int, sequence: request["sequence"] as! Int), now: now)
        }
    }

    func testAcquireThenActive() {
        activate()
        XCTAssertEqual(transport.actions(), ["acquire"])
        XCTAssertEqual(transport.reliable[0]["owner"] as? String, String(repeating: "0f", count: 16))
        XCTAssertTrue(client.needsTicks)
    }

    func testStartWithoutBothLanesFailsClosed() {
        transport.motionOpen = false
        client = RemotePointerClient(transport: transport)
        client.start(now: 0)
        XCTAssertEqual(client.status.mode, .error)
        XCTAssertEqual(client.status.error, "unavailable")
        XCTAssertTrue(transport.reliable.isEmpty, "No acquire without the motion lane")
    }

    func testBusyDeviceIsAnError() {
        client.start(now: 0)
        client.receive(Data("{\"id\":\(transport.id(0)),\"error\":\"pointer_busy\"}".utf8), now: 0.1)
        XCTAssertEqual(client.status.mode, .error)
        XCTAssertEqual(client.status.message, "The mouse is in use by another controller.")
        XCTAssertEqual(transport.actions().last, "release", "An owner that never got the lease still releases best effort")
    }

    func testButtonTransitionsKeepOrderWithTwoInFlight() {
        activate()
        client.button(.left, down: true, now: 0.01)
        client.button(.left, down: false, now: 0.02)
        client.button(.right, down: true, now: 0.03)
        client.button(.right, down: false, now: 0.04)
        let states = transport.reliable.filter { $0["action"] as? String == "state" }
        XCTAssertEqual(states.map { $0["buttons"] as! Int }, [1, 0], "At most two reliable states in flight")
        acknowledgeStates(from: 1, now: 0.05)
        let after = transport.reliable.filter { $0["action"] as? String == "state" }
        XCTAssertEqual(after.map { $0["buttons"] as! Int }, [1, 0, 2, 0], "Queued transitions follow in order")
        XCTAssertEqual(after.map { $0["sequence"] as! Int }, [1, 2, 3, 4], "Sequences strictly increase")
    }

    func testMotionIsCoalescedPerTickOnTheLossyLane() {
        activate()
        client.move(dx: 1, dy: 2, now: 0.001)
        client.move(dx: 3, dy: 4, now: 0.008)
        XCTAssertTrue(transport.motion.isEmpty, "Nothing is sent between ticks")
        client.tick(now: 0.016)
        XCTAssertEqual(transport.motion.count, 1)
        XCTAssertEqual(transport.motion[0]["dx"] as? Double, 4)
        XCTAssertEqual(transport.motion[0]["dy"] as? Double, 6)
        XCTAssertEqual(transport.motion[0]["action"] as? String, "move")
        client.move(dx: 1, dy: 0, now: 0.02)
        client.tick(now: 0.032)
        XCTAssertEqual(transport.motion.map { $0["sequence"] as! Int }, [1, 2])
        XCTAssertFalse(transport.actions().contains("move"), "Motion never enters the reliable lane")
    }

    func testStaleMotionIsDroppedNotReplayed() {
        activate()
        client.move(dx: 10, dy: 10, now: 0.01)
        client.tick(now: 0.2)
        XCTAssertTrue(transport.motion.isEmpty, "A delta older than 150 ms is dropped")
        client.move(dx: 1, dy: 1, now: 0.21)
        client.tick(now: 0.22)
        XCTAssertEqual(transport.motion.count, 1)
        XCTAssertEqual(transport.motion[0]["dx"] as? Double, 1, "The dropped delta is not added later")
    }

    func testButtonFlushesPendingMotionFirst() {
        activate()
        client.move(dx: 5, dy: 0, now: 0.01)
        client.button(.left, down: true, now: 0.012)
        XCTAssertEqual(transport.motion.count, 1, "Motion before a click lands before the click")
        XCTAssertEqual(transport.actions().last, "state")
    }

    func testKeepaliveRenewsTheLeaseWhenIdle() {
        activate(at: 0)
        client.tick(now: 0.1)
        XCTAssertEqual(transport.actions(), ["acquire"])
        client.tick(now: 0.31)
        XCTAssertEqual(transport.actions(), ["acquire", "state"])
        XCTAssertEqual(transport.reliable[1]["buttons"] as? Int, 0)
    }

    func testRequestTimeoutStopsAndReleases() {
        activate()
        client.button(.left, down: true, now: 0.01)
        client.tick(now: 1.42)
        XCTAssertEqual(client.status.mode, .error)
        XCTAssertEqual(client.status.error, "timeout")
        XCTAssertEqual(transport.actions().last, "release")
        XCTAssertEqual(client.buttons, 0)
        XCTAssertFalse(client.needsTicks)
    }

    func testMismatchedStateSequenceIsRejected() {
        activate()
        client.button(.left, down: true, now: 0.01)
        let state = transport.reliable[1]
        client.receive(reply(id: state["id"] as! Int, sequence: 99), now: 0.02)
        XCTAssertEqual(client.status.error, "invalid_pointer_response")
    }

    func testQueueOverflowStopsInsteadOfLosingARelease() {
        activate()
        for index in 0..<40 {
            client.button(.left, down: index % 2 == 0, now: 0.01)
            if client.status.mode != .active { break }
        }
        XCTAssertEqual(client.status.error, "too_slow")
        XCTAssertEqual(transport.actions().last, "release")
    }

    func testChannelLossEndsTheSession() {
        activate()
        transport.motionOpen = false
        client.refreshAvailability(now: 0.1)
        XCTAssertEqual(client.status.mode, .error)
        XCTAssertEqual(client.status.error, "connection_lost")
        XCTAssertFalse(client.status.available)
        transport.motionOpen = true
        client.refreshAvailability(now: 0.2)
        XCTAssertEqual(client.status.mode, .idle, "Reopened lanes allow a new explicit start")
        XCTAssertTrue(client.status.available)
    }

    func testStopReleasesOnceAndIgnoresLateReplies() {
        activate()
        client.button(.left, down: true, now: 0.01)
        let pendingState = transport.reliable[1]
        client.stop(now: 0.02)
        client.stop(now: 0.03)
        XCTAssertEqual(transport.actions().filter { $0 == "release" }.count, 1)
        XCTAssertEqual(client.status.mode, .idle)
        // A reply for the old session cannot reactivate anything.
        client.receive(reply(id: pendingState["id"] as! Int, sequence: 1), now: 0.04)
        XCTAssertEqual(client.status.mode, .idle)
        client.move(dx: 5, dy: 5, now: 0.05)
        client.tick(now: 0.06)
        XCTAssertTrue(transport.motion.isEmpty, "No input after stop")
    }

    func testOversizedAccumulatedMotionStops() {
        activate()
        client.move(dx: 2100, dy: 0, now: 0.01)
        XCTAssertEqual(client.status.error, "buffer")
    }

    func testRestartUsesAFreshOwnerAndSequence() {
        var owners = ["aa", "bb"].map { String(repeating: $0, count: 16) }
        client = RemotePointerClient(transport: transport, makeOwner: { owners.removeFirst() })
        activate()
        client.button(.left, down: true, now: 0.01)
        client.stop(now: 0.02)
        let before = transport.reliable.count
        client.start(now: 1)
        XCTAssertEqual(transport.reliable[before]["owner"] as? String, String(repeating: "bb", count: 16))
        client.receive(reply(id: transport.id(before)), now: 1)
        client.button(.left, down: true, now: 1.01)
        XCTAssertEqual(transport.reliable.last?["sequence"] as? Int, 1)
    }
}
