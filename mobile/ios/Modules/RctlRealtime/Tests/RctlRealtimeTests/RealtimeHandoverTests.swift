@preconcurrency import Foundation
@preconcurrency import LiveKitWebRTC
@preconcurrency import Network
import RctlProtocol
import XCTest
@testable import RctlRealtime

/// Make before break for a media switch: the previous peer stays connected,
/// detached from the app, until the next one is up, and never longer than
/// its bound or past a failure or stop. Each "device" is a loopback
/// WebSocket signaling endpoint with a real offering PeerConnection, so the
/// session negotiates exactly as against rctld, without a network.
@MainActor
final class RealtimeHandoverTests: XCTestCase {
    private var events: [RctlRealtimeEvent] = []

    private func makeSession() -> RctlRealtimeSession {
        RctlRealtimeSession { [weak self] event in self?.events.append(event) }
    }

    private var connectedCount: Int { events.filter { $0 == .connection(.connected) }.count }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testThePreviousPeerStaysUntilTheNextOneConnects() async throws {
        let screen = try LoopbackSignalingDevice()
        // Loopback negotiation takes milliseconds; the camera offers only
        // after the test looked at the switch in progress.
        let camera = try LoopbackSignalingDevice(holdOffer: true)
        defer { screen.stop(); camera.stop() }
        let session = makeSession()
        defer { session.stop() }
        try session.start(with: URLRequest(url: try await screen.start()))
        try await waitUntil("the screen peer") { connectedCount == 1 && screen.peerConnected }

        session.retainCurrentPeerForHandover(limit: 15)
        XCTAssertTrue(session.hasRetainedPeer)
        try session.start(with: URLRequest(url: try await camera.start()))
        // While the camera peer negotiates, the screen peer is still the device's.
        try await waitUntil("the camera to begin") { camera.signalingOpen }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(screen.signalingOpen, "The previous signaling stays open during the switch")
        XCTAssertTrue(screen.peerConnected, "The previous peer stays connected during the switch")
        XCTAssertEqual(connectedCount, 1)
        camera.releaseOffer()

        try await waitUntil("the camera peer") { connectedCount == 2 }
        try await waitUntil("the screen peer to close") { !screen.signalingOpen && !screen.peerConnected }
        XCTAssertFalse(session.hasRetainedPeer)
        XCTAssertTrue(camera.peerConnected)
        XCTAssertEqual(events.filter { $0 == .connection(.closed) }.count, 0, "The switch is not reported as a close")
    }

    func testTheRetainedPeerIsBoundedWhenTheNextNeverConnects() async throws {
        let screen = try LoopbackSignalingDevice()
        let silent = try LoopbackSignalingDevice(offers: false)
        defer { screen.stop(); silent.stop() }
        let session = makeSession()
        defer { session.stop() }
        try session.start(with: URLRequest(url: try await screen.start()))
        try await waitUntil("the screen peer") { connectedCount == 1 && screen.peerConnected }

        session.retainCurrentPeerForHandover(limit: 0.4)
        try session.start(with: URLRequest(url: try await silent.start()))
        try await waitUntil("the bound", timeout: 3) { !screen.signalingOpen && !screen.peerConnected }
        XCTAssertFalse(session.hasRetainedPeer)
        XCTAssertTrue(silent.signalingOpen, "Only the previous peer ends at the bound")
    }

    func testStopAndFailureReleaseTheRetainedPeer() async throws {
        let screen = try LoopbackSignalingDevice()
        defer { screen.stop() }
        let session = makeSession()
        try session.start(with: URLRequest(url: try await screen.start()))
        try await waitUntil("the screen peer") { connectedCount == 1 && screen.peerConnected }
        session.retainCurrentPeerForHandover(limit: 30)
        XCTAssertTrue(session.hasRetainedPeer)
        session.stop()
        try await waitUntil("stop to release") { !screen.signalingOpen }
        XCTAssertFalse(session.hasRetainedPeer)

        // A next peer that fails (its signaling ends) releases the previous one too.
        let second = try LoopbackSignalingDevice()
        let refusing = try LoopbackSignalingDevice(offers: false)
        defer { second.stop(); refusing.stop() }
        try session.start(with: URLRequest(url: try await second.start()))
        try await waitUntil("the second peer") { connectedCount == 2 && second.peerConnected }
        session.retainCurrentPeerForHandover(limit: 30)
        try session.start(with: URLRequest(url: try await refusing.start()))
        try await waitUntil("the refusing device to answer") { refusing.signalingOpen }
        refusing.dropConnections()
        try await waitUntil("the failure") { events.contains(.connection(.failed)) }
        try await waitUntil("the failure to release") { !second.signalingOpen && !second.peerConnected }
        XCTAssertFalse(session.hasRetainedPeer)
        session.stop()
    }

    /// S2-I3: the retained peer stops carrying bulk bytes at once. The device
    /// stops streaming a channel that is not open; the PeerConnection (and
    /// with it the controller's session and recording) stays.
    func testTheRetainedPeerClosesItsTransferChannelButStaysConnected() async throws {
        let screen = try LoopbackSignalingDevice()
        let camera = try LoopbackSignalingDevice(holdOffer: true)
        defer { screen.stop(); camera.stop() }
        let session = makeSession()
        defer { session.stop() }
        try session.start(with: URLRequest(url: try await screen.start()))
        try await waitUntil("the screen peer") { connectedCount == 1 && screen.peerConnected && screen.transferChannelOpen }
        session.retainCurrentPeerForHandover(limit: 15)
        try session.start(with: URLRequest(url: try await camera.start()))
        try await waitUntil("the transfer channel to close") { screen.transferChannelClosed }
        XCTAssertTrue(screen.peerConnected, "The PeerConnection and its other channels stay")
        XCTAssertTrue(screen.signalingOpen)
        camera.releaseOffer()
        try await waitUntil("the camera peer") { connectedCount == 2 }
        try await waitUntil("the screen peer to close") { !screen.signalingOpen }
    }

    /// S2-I7: the model asks to retain on every switch; a peer that is still
    /// connecting is stopped, never retained.
    func testRetainingAPeerThatNeverConnectedStopsIt() async throws {
        let silent = try LoopbackSignalingDevice(offers: false)
        defer { silent.stop() }
        let session = makeSession()
        defer { session.stop() }
        try session.start(with: URLRequest(url: try await silent.start()))
        try await waitUntil("the silent device") { silent.signalingOpen }
        session.retainCurrentPeerForHandover(limit: 15)
        XCTAssertFalse(session.hasRetainedPeer)
        try await waitUntil("the unconnected peer to stop") { !silent.signalingOpen }
    }

    /// S2-I7: a second switch before the first connected keeps the retained peer.
    func testANeverConnectedPeerDoesNotReplaceTheRetainedOne() async throws {
        let screen = try LoopbackSignalingDevice()
        let silent = try LoopbackSignalingDevice(offers: false)
        let camera = try LoopbackSignalingDevice()
        defer { screen.stop(); silent.stop(); camera.stop() }
        let session = makeSession()
        defer { session.stop() }
        try session.start(with: URLRequest(url: try await screen.start()))
        try await waitUntil("the screen peer") { connectedCount == 1 && screen.peerConnected }
        session.retainCurrentPeerForHandover(limit: 15)
        try session.start(with: URLRequest(url: try await silent.start()))
        try await waitUntil("the silent device") { silent.signalingOpen }
        // A second switch before the first finished keeps the established peer.
        session.retainCurrentPeerForHandover(limit: 15)
        try await waitUntil("the unconnected peer to stop") { !silent.signalingOpen }
        XCTAssertTrue(screen.signalingOpen && screen.peerConnected)
        try session.start(with: URLRequest(url: try await camera.start()))
        try await waitUntil("the camera peer") { connectedCount == 2 }
        try await waitUntil("the screen peer to close") { !screen.signalingOpen }
    }
}

/// A device for one signaling connection at a time: it sends `ready`, then
/// (unless `offers` is false) an offer from a real PeerConnection with a
/// `state` channel, and trades candidates. It reports whether the
/// controller's signaling is open and whether its peer is connected.
private final class LoopbackSignalingDevice: NSObject, LKRTCPeerConnectionDelegate, @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "rctl.tests.handover-device")
    private let offers: Bool
    private let factory = RctlPeerConnectionFactory()
    private let lock = NSLock()
    private var connection: NWConnection?
    private var peer: LKRTCPeerConnection?
    private var channel: LKRTCDataChannel?
    private var remoteSet = false
    private var pendingCandidates: [LKRTCIceCandidate] = []
    private var open = false
    private var connected = false

    private var offerHeld: Bool
    private var offerWaiting = false

    init(offers: Bool = true, holdOffer: Bool = false) throws {
        self.offers = offers
        offerHeld = holdOffer
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        listener = try NWListener(using: parameters)
        super.init()
    }

    var signalingOpen: Bool { lock.withLock { open } }
    /// The PeerConnection is connected and its channel open: the remote
    /// closing either (an SCTP abort closes the channel at once) ends it.
    var peerConnected: Bool { lock.withLock { connected && channelOpen } }
    private var channelOpen = false
    private lazy var channelObserver = ChannelObserver { [weak self] state in
        self?.lock.withLock { self?.channelOpen = state == .open }
    }
    /// The device's `controller-transfer` channel, as rctld opens it on a
    /// screen peer.
    private var transferChannel: LKRTCDataChannel?
    private var transferState: LKRTCDataChannelState = .connecting
    private lazy var transferObserver = ChannelObserver { [weak self] state in
        self?.lock.withLock { self?.transferState = state }
    }
    var transferChannelOpen: Bool { lock.withLock { transferState == .open } }
    var transferChannelClosed: Bool { lock.withLock { transferState == .closed || transferState == .closing } }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/ws/signal")!)
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [self] connection in self.accept(connection) }
            listener.start(queue: queue)
        }
    }

    func dropConnections() {
        queue.sync {
            connection?.cancel()
            lock.withLock { open = false }
        }
    }

    func stop() {
        queue.sync {
            listener.newConnectionHandler = nil
            listener.stateUpdateHandler = nil
            listener.cancel()
            connection?.cancel()
            connection = nil
        }
        channel?.close()
        peer?.close()
    }

    private func accept(_ connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.lock.withLock { self?.open = true }
                self?.begin()
            case .failed, .cancelled:
                self?.lock.withLock { self?.open = false }
            default: break
            }
        }
        connection.start(queue: queue)
        receive(on: connection)
    }

    /// Sends the offer a `holdOffer` device kept back.
    func releaseOffer() {
        queue.async { [self] in
            offerHeld = false
            if offerWaiting { offerWaiting = false; makeOffer() }
        }
    }

    private func begin() {
        send(.ready([]))
        guard offers else { return }
        guard !offerHeld else {
            offerWaiting = true
            return
        }
        makeOffer()
    }

    private func makeOffer() {
        guard let peer = try? factory.makePeerConnection(delegate: self) else { return }
        self.peer = peer
        let configuration = LKRTCDataChannelConfiguration()
        configuration.isOrdered = true
        channel = peer.dataChannel(forLabel: "state", configuration: configuration)
        channel?.delegate = channelObserver
        transferChannel = peer.dataChannel(forLabel: "controller-transfer", configuration: configuration)
        transferChannel?.delegate = transferObserver
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        peer.offer(for: constraints) { [weak self] description, _ in
            guard let self, let description else { return }
            let sdp = description.sdp
            peer.setLocalDescription(description) { [weak self] _ in
                guard let self else { return }
                self.queue.async { [weak self] in self?.send(.offer(sdp: sdp)) }
            }
        }
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error != nil || metadata?.opcode == .close {
                self.lock.withLock { self.open = false }
                return
            }
            if let data, let message = try? WireJSON.decode(SignalingMessage.self, from: data) {
                self.handle(message)
            }
            self.receive(on: connection)
        }
    }

    private func handle(_ message: SignalingMessage) {
        guard let peer else { return }
        switch message {
        case let .answer(sdp):
            peer.setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: sdp)) { [weak self] _ in
                guard let self else { return }
                let queued = self.lock.withLock { () -> [LKRTCIceCandidate] in
                    self.remoteSet = true
                    defer { self.pendingCandidates.removeAll() }
                    return self.pendingCandidates
                }
                queued.forEach { peer.add($0) { _ in } }
            }
        case let .candidate(candidate, mid):
            let ice = LKRTCIceCandidate(sdp: candidate, sdpMLineIndex: 0, sdpMid: mid)
            let ready = lock.withLock { () -> Bool in
                if !remoteSet { pendingCandidates.append(ice) }
                return remoteSet
            }
            if ready { peer.add(ice) { _ in } }
        default:
            break
        }
    }

    private func send(_ message: SignalingMessage) {
        guard let connection, let data = try? JSONEncoder().encode(message) else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "signal", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    // MARK: LKRTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        queue.async { [weak self] in self?.send(.candidate(candidate: candidate.sdp, mid: candidate.sdpMid ?? "0")) }
    }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        lock.withLock { connected = newState == .connected }
    }
}

private final class ChannelObserver: NSObject, LKRTCDataChannelDelegate, @unchecked Sendable {
    private let onState: @Sendable (LKRTCDataChannelState) -> Void
    init(onState: @escaping @Sendable (LKRTCDataChannelState) -> Void) { self.onState = onState }
    func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) { onState(dataChannel.readyState) }
    func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {}
}
