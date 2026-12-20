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
        ControllerOperationsContract.operationsFeature, ControllerOperationsContract.transferFeature,
        RemoteFeatureContext.controllerIdentityFeature,
    ]
    private static let relayFeatures: Set<String> = [RemoteFeatureContext.controllerIdentityFeature]
    private static let channels: [String: RctlRealtimeChannelState] = [
        "control": .open, "pointer": .open, "pointer-motion": .open, "audio": .open, "room-mic": .open,
        "mic-in": .open, "state": .open, ControllerOperationsContract.operationsChannel: .open,
        ControllerOperationsContract.transferChannel: .open,
    ]
    /// Capabilities carried by operations of the transfer feature.
    private static let transferCapabilities: Set<RemoteCapability> = [
        .files, .filesWrite, .photos, .photosDelete, .cameraStill, .screenshotFull,
        .microphoneRecordingExport, .cameraRecordingExport, .respring, .systemDestructive,
    ]
    private static let scopes = RemoteRelayTestContext.allScopes

    private static func relay(scopes: Set<String> = scopes, features: Set<String>? = features,
                              channels: [String: RctlRealtimeChannelState] = channels,
                              showsCamera: Bool = false, relayFeatures: Set<String>? = relayFeatures) -> RemoteFeatureContext {
        RemoteFeatureContext(isLocal: false, scopes: scopes, deviceFeatures: features, channels: channels,
                             connected: true, showsCamera: showsCamera, relayFeatures: relayFeatures)
    }

    /// Stage 1: capabilities carried by operations alone. The terminal also
    /// needs its own channel (RemoteRelayTerminalGatingTests).
    private static var operationCapabilities: [RemoteCapability] {
        RemoteCapability.allCases.filter {
            let rule = RemoteFeatureContext.rule(for: $0)
            return !rule.relayOperations.isEmpty && rule.relayChannel == nil
        }
    }

    func testCapabilitiesCarriedByOperations() {
        XCTAssertEqual(Set(Self.operationCapabilities), Set<RemoteCapability>([
            .listen, .roomMicrophone, .talkRoute, .deviceSpeaker, .microphoneRecording, .cameraSwitch,
            .cameraRecording, .deviceInfo, .console, .clipboard, .orientation, .brightness, .system, .quality,
        ]).union(Self.transferCapabilities))
    }

    func testEveryRelayOperationIsATableEntryWithAScope() {
        let confirmed: Set<RemoteCapability> = [.filesWrite, .photosDelete, .respring, .systemDestructive]
        // The terminal has its own channel and suite.
        for capability in RemoteCapability.allCases where RemoteFeatureContext.rule(for: capability).relayChannel == nil {
            let rule = RemoteFeatureContext.rule(for: capability)
            for name in rule.relayOperations {
                let operation = ControllerOperationsContract.operation(named: name)
                XCTAssertNotNil(operation, "\(name) is not in protocol/controller-operations.json")
                XCTAssertNotEqual(operation?.feature, ControllerOperationsContract.terminalFeature, name)
                let transfer = operation?.feature == ControllerOperationsContract.transferFeature
                XCTAssertEqual(transfer, Self.transferCapabilities.contains(capability), "\(capability) \(name)")
                if operation?.confirmation != nil {
                    XCTAssertTrue(confirmed.contains(capability), "\(name) is confirmed: \(capability) must ask first")
                }
                XCTAssertNotNil(operation.flatMap { ControllerOperationsContract.scope(of: $0, kind: rule.relayKind) }, name)
            }
        }
    }

    func testRecordingExportsTakeTheScopeOfTheirKind() {
        XCTAssertEqual(Self.relay(scopes: Self.scopes.subtracting(["audio.listen"])).availability(of: .microphoneRecordingExport),
                       .unavailable(.missingScope("audio.listen")))
        XCTAssertEqual(Self.relay(scopes: Self.scopes.subtracting(["camera"])).availability(of: .cameraRecordingExport),
                       .unavailable(.missingScope("camera")))
        XCTAssertEqual(Self.relay(scopes: ["audio.listen"]).availability(of: .microphoneRecordingExport), .available)
        XCTAssertEqual(Self.relay(scopes: ["camera"]).availability(of: .cameraRecordingExport), .available)
    }

    func testTransferCapabilitiesNeedTheFeatureAndTheOpenChannel() {
        var olderDevice = Self.features
        olderDevice.remove(ControllerOperationsContract.transferFeature)
        var closed = Self.channels
        closed[ControllerOperationsContract.transferChannel] = .connecting
        var missing = Self.channels
        missing.removeValue(forKey: ControllerOperationsContract.transferChannel)
        for capability in Self.operationCapabilities {
            let transfer = Self.transferCapabilities.contains(capability)
            XCTAssertEqual(Self.relay(features: olderDevice).availability(of: capability),
                           transfer ? .unavailable(.deviceUpdateRequired(ControllerOperationsContract.transferFeature)) : .available,
                           "\(capability) on an older device")
            XCTAssertEqual(Self.relay(channels: closed).availability(of: capability),
                           transfer ? .unavailable(.notConnected) : .available, "\(capability) while the channel opens")
            XCTAssertEqual(Self.relay(channels: missing).availability(of: capability),
                           transfer ? .unavailable(.notConnected) : .available, "\(capability) without the channel")
        }
        for tool: RemoteTool in [.files, .photos] {
            XCTAssertEqual(Self.relay(features: olderDevice).availability(of: tool),
                           .unavailable(.deviceUpdateRequired(ControllerOperationsContract.transferFeature)))
        }
    }

    func testFilesAndPhotosScopes() {
        let readOnly = Self.relay(scopes: ["files.read"])
        XCTAssertEqual(readOnly.availability(of: RemoteCapability.files), .available)
        XCTAssertEqual(readOnly.availability(of: RemoteCapability.photos), .available)
        XCTAssertEqual(readOnly.availability(of: .filesWrite), .unavailable(.missingScope("files.write")))
        XCTAssertEqual(readOnly.availability(of: .photosDelete), .unavailable(.missingScope("files.write")))
        XCTAssertEqual(Self.relay(scopes: ["files.write"]).availability(of: RemoteCapability.files),
                       .unavailable(.missingScope("files.read")))
        XCTAssertEqual(Self.relay(scopes: ["screen.view"]).availability(of: .screenshotFull), .available)
        XCTAssertEqual(Self.relay(scopes: ["device.control"]).availability(of: .systemDestructive),
                       .unavailable(.missingScope("system.destructive")))
        XCTAssertEqual(Self.relay(scopes: ["device.control"]).availability(of: .respring),
                       .unavailable(.missingScope("system.destructive")))
        XCTAssertEqual(Self.relay(scopes: ["files.read"]).availability(of: RemoteTool.files), .available)
    }

    func testFullRelayOffersEveryOperationCapability() {
        for capability in Self.operationCapabilities {
            XCTAssertEqual(Self.relay().availability(of: capability), .available, "\(capability)")
        }
    }

    func testMissingFeatureOrUnknownFeaturesRequestDeviceUpdate() {
        var withoutFeature = Self.features
        withoutFeature.remove(ControllerOperationsContract.operationsFeature)
        for capability in Self.operationCapabilities {
            XCTAssertEqual(Self.relay(features: withoutFeature).availability(of: capability),
                           .unavailable(.deviceUpdateRequired(ControllerOperationsContract.operationsFeature)), "\(capability)")
            XCTAssertEqual(Self.relay(features: nil).availability(of: capability),
                           .unavailable(.deviceUpdateRequired(ControllerOperationsContract.operationsFeature)),
                           "Unknown features fail closed for \(capability)")
        }
    }

    func testEachScopeFromTheGeneratedTableIsRequired() {
        for capability in Self.operationCapabilities {
            let rule = RemoteFeatureContext.rule(for: capability)
            let needed = Set(rule.relayOperations.compactMap {
                ControllerOperationsContract.operation(named: $0).flatMap { ControllerOperationsContract.scope(of: $0, kind: rule.relayKind) }
            })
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
        // every transfer stay screen-only. With controller identity,
        // recordings belong to the controller and work there too.
        let screenOnly = Set<RemoteCapability>([.talkRoute, .listen, .roomMicrophone]).union(Self.transferCapabilities)
        for capability in Self.operationCapabilities {
            let expected: RemoteFeatureAvailability = screenOnly.contains(capability) ? .unavailable(.screenViewOnly) : .available
            XCTAssertEqual(Self.relay(showsCamera: true).availability(of: capability), expected, "\(capability) on the camera peer")
        }
        // Without identity a recording made there could never be exported.
        let olderRelay = Self.relay(showsCamera: true, relayFeatures: [])
        XCTAssertEqual(olderRelay.availability(of: .microphoneRecording), .unavailable(.screenViewOnly))
        XCTAssertEqual(olderRelay.availability(of: .cameraRecording),
                       .unavailable(.relayUpdateRequired(RemoteFeatureContext.controllerIdentityFeature)))
        // Older devices keep the screen-only rule.
        var channels = Self.channels
        channels.removeValue(forKey: ControllerOperationsContract.operationsChannel)
        XCTAssertEqual(Self.relay(channels: channels, showsCamera: true).availability(of: RemoteCapability.cameraSwitch), .unavailable(.screenViewOnly))
    }

    /// Camera recording over the relay needs the relay and the device to
    /// agree on controller identity; each side's absence explains itself.
    func testCameraRecordingNeedsControllerIdentityOnBothSides() {
        let identity = RemoteFeatureContext.controllerIdentityFeature
        for showsCamera in [false, true] {
            XCTAssertEqual(Self.relay(showsCamera: showsCamera).availability(of: .cameraRecording), .available)
            XCTAssertEqual(Self.relay(showsCamera: showsCamera, relayFeatures: []).availability(of: .cameraRecording),
                           .unavailable(.relayUpdateRequired(identity)))
            XCTAssertEqual(Self.relay(showsCamera: showsCamera, relayFeatures: nil).availability(of: .cameraRecording),
                           .unavailable(.relayUpdateRequired(identity)),
                           "Unknown relay features fail closed")
            var olderDevice = Self.features
            olderDevice.remove(identity)
            XCTAssertEqual(Self.relay(features: olderDevice, showsCamera: showsCamera).availability(of: .cameraRecording),
                           .unavailable(.deviceUpdateRequired(identity)))
        }
        XCTAssertTrue(Self.relay().sharesControllerResources)
        XCTAssertFalse(Self.relay(relayFeatures: []).sharesControllerResources)
        // Scope and channel still decide first and last.
        XCTAssertEqual(Self.relay(scopes: Self.scopes.subtracting(["camera"])).availability(of: .cameraRecording),
                       .unavailable(.missingScope("camera")))
        var closed = Self.channels
        closed[ControllerOperationsContract.operationsChannel] = .connecting
        XCTAssertEqual(Self.relay(channels: closed).availability(of: .cameraRecording), .unavailable(.notConnected))
        // Export is capture.download on the screen peer's transfer channel,
        // with the same identity rule; a direct connection is unaffected.
        XCTAssertEqual(Self.relay().availability(of: .cameraRecordingExport), .available)
        XCTAssertEqual(Self.relay(relayFeatures: []).availability(of: .cameraRecordingExport),
                       .unavailable(.relayUpdateRequired(identity)))
        var withoutIdentity = Self.features
        withoutIdentity.remove(identity)
        XCTAssertEqual(Self.relay(features: withoutIdentity).availability(of: .cameraRecordingExport),
                       .unavailable(.deviceUpdateRequired(identity)))
        XCTAssertEqual(Self.relay(showsCamera: true).availability(of: .cameraRecordingExport), .unavailable(.screenViewOnly))
        XCTAssertEqual(Self.relay(scopes: Self.scopes.subtracting(["camera"])).availability(of: .cameraRecordingExport),
                       .unavailable(.missingScope("camera")))
        let lan = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: Self.features, channels: [:], connected: true,
                                       relayFeatures: Self.relayFeatures)
        XCTAssertEqual(lan.availability(of: .cameraRecording), .available)
        XCTAssertFalse(lan.sharesControllerResources, "LAN has no relay principal")
    }

    func testScreenPeerOnlyOperations() {
        for shared in [false, true] {
            for operation in ["talk.route.set", "audio.playback.start", "audio.microphone.start", "capture.download", "files.open", "terminal.open"] {
                XCTAssertTrue(RemoteFeatureContext.isScreenPeerOnly(operation, sharedPrincipal: shared), operation)
            }
            for operation in ["camera.live.position", "camera.live.status", "audio.playback.stop", "clipboard.read"] {
                XCTAssertFalse(RemoteFeatureContext.isScreenPeerOnly(operation, sharedPrincipal: shared), operation)
            }
            for operation in ["camera.record.start", "camera.record.status", "audio.record.start", "audio.record.discard"] {
                XCTAssertEqual(RemoteFeatureContext.isScreenPeerOnly(operation, sharedPrincipal: shared), !shared, operation)
            }
        }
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

    func testAutomationAndAllToolsWorkOnFullRelay() {
        let full = Self.relay()
        XCTAssertEqual(full.availability(of: .automation), .available)
        XCTAssertEqual(Self.relay(scopes: ["screen.view"]).availability(of: .automation), .unavailable(.missingScope("device.control")))
        var noControl = Self.channels
        noControl.removeValue(forKey: "control")
        XCTAssertEqual(Self.relay(channels: noControl).availability(of: .automation), .unavailable(.notConnected))
        XCTAssertEqual(Self.relay(channels: noControl, showsCamera: true).availability(of: .automation), .unavailable(.screenViewOnly))
        for tool: RemoteTool in [.console, .system, .clipboard, .quality, .audio, .camera, .files, .photos, .screenshot] {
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
        let blocks: [RemoteFeatureBlock] = [
            .relayLater,
            .relayUpdateRequired("controller.identity_v1"),
            .deviceUpdateRequired("controller.operations_v1"),
            .screenViewOnly,
            .localNetworkOnly,
        ]
        for block in blocks {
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
