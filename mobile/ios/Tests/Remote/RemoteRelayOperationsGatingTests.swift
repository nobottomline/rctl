import Combine
import RctlProtocol
import RctlRealtime
import XCTest
@testable import Rctl

/// Relay capabilities carried by controller operations: offered only when
/// the device advertises the operation's feature, the controller holds its
/// scope (both from the generated table) and the channel is open.
final class RemoteRelayOperationsGatingTests: XCTestCase {
    private static let features: Set<String> = [
        "screen.webrtc", "camera.live", "audio.playback", "audio.room_mic", "audio.virtual_mic",
        "files.streaming", "media.library", "terminal.pty", "destructive.confirmation",
        ControllerOperationsContract.operationsFeature,
    ]
    private static let channels: [String: RctlRealtimeChannelState] = [
        "control": .open, "pointer": .open, "pointer-motion": .open, "audio": .open, "room-mic": .open,
        "mic-in": .open, "state": .open, ControllerOperationsContract.operationsChannel: .open,
    ]
    private static let scopes = RemoteRelayTestContext.allScopes

    private static func relay(scopes: Set<String> = scopes, features: Set<String>? = features,
                              channels: [String: RctlRealtimeChannelState] = channels,
                              showsCamera: Bool = false) -> RemoteFeatureContext {
        RemoteFeatureContext(isLocal: false, scopes: scopes, deviceFeatures: features, channels: channels,
                             connected: true, showsCamera: showsCamera)
    }

    /// Stage 1: capabilities carried by operations alone. The terminal also
    /// needs its own channel (RemoteRelayTerminalGatingTests).
    private static var operationCapabilities: [RemoteCapability] {
        RemoteCapability.allCases.filter {
            let rule = RemoteFeatureContext.rule(for: $0)
            return !rule.relayOperations.isEmpty && rule.relayChannel == nil
        }
    }

    func testStageOneCapabilitiesAreTheOnesCarriedByOperations() {
        XCTAssertEqual(Set(Self.operationCapabilities), [
            .listen, .roomMicrophone, .talkRoute, .deviceSpeaker, .microphoneRecording, .cameraSwitch,
            .deviceInfo, .console, .clipboard, .orientation, .brightness, .system, .quality,
        ])
    }

    func testEveryRelayOperationIsAStageOneTableEntry() {
        for capability in RemoteCapability.allCases where RemoteFeatureContext.rule(for: capability).relayChannel == nil {
            for name in RemoteFeatureContext.rule(for: capability).relayOperations {
                let operation = ControllerOperationsContract.operation(named: name)
                XCTAssertNotNil(operation, "\(name) is not in protocol/controller-operations.json")
                // Transfer operations must not light up a capability here;
                // the terminal has its own channel and suite.
                XCTAssertEqual(operation?.feature, ControllerOperationsContract.operationsFeature, name)
                XCTAssertNil(operation?.confirmation, "\(name) would need a confirmation flow")
                XCTAssertNotNil(operation?.scope, name)
            }
        }
    }

    func testFullRelayOffersEveryOperationCapability() {
        for capability in Self.operationCapabilities {
            XCTAssertEqual(Self.relay().availability(of: capability), .available, "\(capability)")
        }
    }

    func testMissingFeatureOrUnknownFeaturesStayLocalNetworkOnly() {
        var withoutFeature = Self.features
        withoutFeature.remove(ControllerOperationsContract.operationsFeature)
        for capability in Self.operationCapabilities {
            XCTAssertEqual(Self.relay(features: withoutFeature).availability(of: capability),
                           .unavailable(.localNetworkOnly), "\(capability)")
            XCTAssertEqual(Self.relay(features: nil).availability(of: capability),
                           .unavailable(.localNetworkOnly), "Unknown features fail closed for \(capability)")
        }
    }

    func testEachScopeFromTheGeneratedTableIsRequired() {
        for capability in Self.operationCapabilities {
            let needed = Set(RemoteFeatureContext.rule(for: capability).relayOperations
                .compactMap { ControllerOperationsContract.operation(named: $0)?.scope })
            XCTAssertFalse(needed.isEmpty)
            for scope in needed {
                let context = Self.relay(scopes: Self.scopes.subtracting([scope]))
                XCTAssertEqual(context.availability(of: capability), .unavailable(.missingScope(scope)), "\(capability) without \(scope)")
            }
        }
        // Scope by scope, as the contract assigns them.
        let viewOnly = Self.relay(scopes: ["screen.view"])
        XCTAssertEqual(viewOnly.availability(of: .deviceInfo), .available)
        XCTAssertEqual(viewOnly.availability(of: RemoteCapability.quality), .available)
        XCTAssertEqual(viewOnly.availability(of: RemoteCapability.console), .unavailable(.missingScope("device.control")))
        XCTAssertEqual(viewOnly.availability(of: RemoteCapability.clipboard), .unavailable(.missingScope("device.control")))
        XCTAssertEqual(viewOnly.availability(of: .listen), .unavailable(.missingScope("audio.listen")))
        XCTAssertEqual(viewOnly.availability(of: .talkRoute), .unavailable(.missingScope("microphone.talk")))
        XCTAssertEqual(viewOnly.availability(of: .cameraSwitch), .unavailable(.missingScope("camera")))
        XCTAssertEqual(viewOnly.availability(of: RemoteTool.console), .available, "Device info alone opens Console")
    }

    func testClosedChannelAndCameraPeer() {
        for state in [RctlRealtimeChannelState.connecting, .closing, .closed] {
            var channels = Self.channels
            channels[ControllerOperationsContract.operationsChannel] = state
            for capability in Self.operationCapabilities {
                XCTAssertEqual(Self.relay(channels: channels).availability(of: capability), .unavailable(.notConnected))
            }
        }
        var noChannel = Self.channels
        noChannel.removeValue(forKey: ControllerOperationsContract.operationsChannel)
        XCTAssertEqual(Self.relay(channels: noChannel).availability(of: RemoteCapability.clipboard), .unavailable(.notConnected))
        // An older device's camera peer has no operations channel at all.
        for capability in Self.operationCapabilities {
            XCTAssertEqual(Self.relay(channels: noChannel, showsCamera: true).availability(of: capability), .unavailable(.screenViewOnly))
        }
        // A missing scope still explains more than the camera view.
        XCTAssertEqual(Self.relay(scopes: ["screen.view"], channels: noChannel, showsCamera: true).availability(of: RemoteCapability.clipboard),
                       .unavailable(.missingScope("device.control")))
    }

    func testDevicesWithCameraOperationsKeepOperationsWhileShowingTheCamera() {
        // The camera peer opened its own operations channel. It has no audio,
        // room-mic or transfer channel: Talk routing, listening starts and
        // recordings stay screen-only.
        let screenOnly: Set<RemoteCapability> = [.talkRoute, .listen, .roomMicrophone, .microphoneRecording]
        for capability in Self.operationCapabilities {
            let expected: RemoteFeatureAvailability = screenOnly.contains(capability) ? .unavailable(.screenViewOnly) : .available
            XCTAssertEqual(Self.relay(showsCamera: true).availability(of: capability), expected, "\(capability) on the camera peer")
        }
        // Older devices keep the screen-only rule.
        var channels = Self.channels
        channels.removeValue(forKey: ControllerOperationsContract.operationsChannel)
        XCTAssertEqual(Self.relay(channels: channels, showsCamera: true).availability(of: RemoteCapability.cameraSwitch), .unavailable(.screenViewOnly))
    }

    func testRelayCameraLiveFailsClosedWhileTheDeviceFeaturesAreUnknown() {
        XCTAssertEqual(Self.relay(features: nil).availability(of: RemoteCapability.cameraLive),
                       .unavailable(.deviceUnsupported("camera.live")))
        XCTAssertEqual(Self.relay().availability(of: RemoteCapability.cameraLive), .available)
        let lan = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: nil, channels: [:], connected: true)
        XCTAssertEqual(lan.availability(of: RemoteCapability.cameraLive), .available, "LAN waits for the device's answer")
    }

    func testDeviceFeatureAndMediaChannelStillApplyOnTheRelay() {
        var features = Self.features
        features.remove("audio.playback")
        XCTAssertEqual(Self.relay(features: features).availability(of: .listen), .unavailable(.deviceUnsupported("audio.playback")))
        var channels = Self.channels
        channels["audio"] = .closed
        XCTAssertEqual(Self.relay(channels: channels).availability(of: .listen), .unavailable(.notConnected))
    }

    func testStageTwoAndLANOnlyCapabilitiesStayOffTheRelay() {
        let full = Self.relay()
        for capability: RemoteCapability in [.files, .filesWrite, .photos, .photosDelete, .automation,
                                             .respring, .systemDestructive, .cameraStill, .screenshotFull] {
            XCTAssertEqual(full.availability(of: capability), .unavailable(.localNetworkOnly), "\(capability)")
        }
        XCTAssertEqual(full.availability(of: .microphoneRecordingExport), .unavailable(.relayLater))
        XCTAssertEqual(full.availability(of: .cameraRecordingExport), .unavailable(.relayLater))
        for tool: RemoteTool in [.files, .photos] {
            XCTAssertEqual(full.availability(of: tool), .unavailable(.localNetworkOnly), "\(tool)")
        }
        for tool: RemoteTool in [.console, .system, .clipboard, .quality, .audio, .camera] {
            XCTAssertEqual(full.availability(of: tool), .available, "\(tool)")
        }
    }

    func testLANIgnoresTheOperationsChannelAndCameraView() {
        let lan = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: Self.features, channels: [:],
                                       connected: true, showsCamera: true)
        for capability in Self.operationCapabilities where RemoteFeatureContext.rule(for: capability).channels.isEmpty {
            XCTAssertEqual(lan.availability(of: capability), .available, "\(capability)")
        }
        XCTAssertEqual(lan.availability(of: .microphoneRecordingExport), .available)
        XCTAssertEqual(lan.availability(of: .cameraRecordingExport), .available)
    }

    func testBlockCopyIsShortAndPlain() {
        for block: RemoteFeatureBlock in [.relayLater, .screenViewOnly] {
            XCTAssertFalse(block.message.contains("!"))
            XCTAssertLessThanOrEqual(block.shortLabel.count, 24)
        }
    }

    // MARK: Services

    @MainActor
    func testAvailabilityInsideAContextSinkSeesTheNewContext() {
        var closed = Self.channels
        closed[ControllerOperationsContract.operationsChannel] = .connecting
        let services = RemoteDeviceServices(http: nil, operations: RemoteFakeOperationsPeer.makeClient().client,
                                            realtime: RctlRealtimeSession { _ in }, deviceName: "Lab iPad",
                                            featureContext: Self.relay(channels: closed))
        var seen: [RemoteFeatureAvailability] = []
        let observation = services.$featureContext.dropFirst().sink { _ in
            seen.append(services.availability(of: RemoteCapability.clipboard))
        }
        services.updateFeatureContext(Self.relay())
        XCTAssertEqual(seen, [.available])
        withExtendedLifetime(observation) {}
    }

    @MainActor
    func testLANServicesNeverHoldTheOperationsClient() throws {
        let http = LocalDeviceHTTP(address: try LocalDeviceAddress("10.0.1.99:8080"))
        let session = RctlRealtimeSession { _ in }
        let services = RemoteDeviceServices(http: http, operations: session.controllerOperations, realtime: session,
                                            deviceName: "Lab iPad", featureContext: .disconnectedLocal)
        XCTAssertNil(services.operations)
        guard case .lan = RemoteToolServiceFactory(services: services).route else { return XCTFail("Expected the LAN route") }
    }

    @MainActor
    func testInvalidationFailsPendingOperations() async throws {
        let (client, peer) = RemoteFakeOperationsPeer.makeClient()
        let services = RemoteDeviceServices(http: nil, operations: client, realtime: RctlRealtimeSession { _ in },
                                            deviceName: "Lab iPad", featureContext: Self.relay())
        let pending = Task { try await client.deviceInfo() }
        try await peer.waitForRequests(1)
        services.invalidate()
        do { _ = try await pending.value; XCTFail("Expected channelClosed") } catch {
            XCTAssertEqual(error as? ControllerOperationError, .channelClosed)
        }
        XCTAssertEqual(services.availability(of: RemoteCapability.clipboard), .unavailable(.notConnected))
        XCTAssertNil(services.operations(for: RemoteCapability.clipboard))
    }
}
