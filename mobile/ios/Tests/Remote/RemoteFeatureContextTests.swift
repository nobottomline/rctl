import RctlRealtime
import XCTest
@testable import Rctl

final class RemoteFeatureContextTests: XCTestCase {
    private static let allKnownFeatures: Set<String> = [
        "screen.webrtc",
        "camera.live",
        "audio.playback",
        "audio.room_mic",
        "audio.virtual_mic",
        "files.streaming",
        "media.library",
        "terminal.pty",
        "destructive.confirmation",
    ]

    private static let allChannelsOpen: [String: RctlRealtimeChannelState] = [
        "control": .open,
        "pointer": .open,
        "pointer-motion": .open,
        "audio": .open,
        "room-mic": .open,
        "mic-in": .open,
        "state": .open,
    ]

    private static let allScopes: Set<String> = [
        "screen.view",
        "device.control",
        "audio.listen",
        "microphone.talk",
        "camera",
        "files.read",
        "files.write",
        "terminal",
        "system.destructive",
    ]

    // MARK: - Complete capability gating matrix

    func testEveryCapabilityMatrixAcrossAccessPathScopesFeaturesChannelsAndConnection() {
        for capability in RemoteCapability.allCases {
            let rule = RemoteFeatureContext.rule(for: capability)

            // 1. Fully connected LAN with all features and channels open -> always available.
            let fullLAN = RemoteFeatureContext(
                isLocal: true,
                scopes: nil,
                deviceFeatures: Self.allKnownFeatures,
                channels: Self.allChannelsOpen,
                connected: true
            )
            XCTAssertEqual(fullLAN.availability(of: capability), .available, "Full LAN should allow \(capability)")

            // 2. LAN with unknown (nil) device features still allows when channel/peer satisfied.
            let unknownFeaturesLAN = RemoteFeatureContext(
                isLocal: true,
                scopes: nil,
                deviceFeatures: nil,
                channels: Self.allChannelsOpen,
                connected: true
            )
            XCTAssertEqual(unknownFeaturesLAN.availability(of: capability), .available, "Unknown device features should not block \(capability)")

            // 3. LAN with empty known device features blocks iff rule requires a deviceFeature.
            let emptyFeaturesLAN = RemoteFeatureContext(
                isLocal: true,
                scopes: nil,
                deviceFeatures: [],
                channels: Self.allChannelsOpen,
                connected: true
            )
            if let feature = rule.deviceFeature {
                XCTAssertEqual(
                    emptyFeaturesLAN.availability(of: capability),
                    .unavailable(.deviceUnsupported(feature)),
                    "Missing feature \(feature) must block \(capability)"
                )
            } else {
                XCTAssertEqual(emptyFeaturesLAN.availability(of: capability), .available, "No feature required for \(capability)")
            }

            // 4. LAN with channels closed / disconnected peer.
            for closedState in [RctlRealtimeChannelState.connecting, .closing, .closed] {
                // Every required channel blocks on its own.
                for requiredChannel in rule.channels {
                    var channels = Self.allChannelsOpen
                    channels[requiredChannel] = closedState
                    let context = RemoteFeatureContext(
                        isLocal: true, scopes: nil, deviceFeatures: Self.allKnownFeatures,
                        channels: channels, connected: true
                    )
                    XCTAssertEqual(context.availability(of: capability), .unavailable(.notConnected),
                                   "\(requiredChannel) in state \(closedState) must block \(capability)")
                }
                var channels = Self.allChannelsOpen
                if let requiredChannel = rule.channels.first {
                    channels[requiredChannel] = closedState
                }
                let context = RemoteFeatureContext(
                    isLocal: true,
                    scopes: nil,
                    deviceFeatures: Self.allKnownFeatures,
                    channels: channels,
                    connected: true
                )
                if !rule.channels.isEmpty {
                    XCTAssertEqual(
                        context.availability(of: capability),
                        .unavailable(.notConnected),
                        "Channel in state \(closedState) must block \(capability)"
                    )
                } else {
                    XCTAssertEqual(context.availability(of: capability), .available)
                }
            }

            let disconnectedLAN = RemoteFeatureContext(
                isLocal: true,
                scopes: nil,
                deviceFeatures: Self.allKnownFeatures,
                channels: Self.allChannelsOpen,
                connected: false
            )
            if rule.requiresPeer {
                XCTAssertEqual(disconnectedLAN.availability(of: capability), .unavailable(.notConnected), "Disconnected peer must block \(capability)")
            } else {
                XCTAssertEqual(disconnectedLAN.availability(of: capability), .available)
            }

            // 5. Relay with all scopes, features, channels, connected.
            let fullRelay = RemoteFeatureContext(
                isLocal: false,
                scopes: Self.allScopes,
                deviceFeatures: Self.allKnownFeatures,
                channels: Self.allChannelsOpen,
                connected: true
            )
            if rule.relay {
                XCTAssertEqual(fullRelay.availability(of: capability), .available, "Full relay should allow \(capability)")
            } else if rule.relayLater {
                XCTAssertEqual(fullRelay.availability(of: capability), .unavailable(.relayLater), "\(capability) is not on the relay yet")
            } else if !rule.relayOperations.isEmpty {
                // Capabilities carried by controller operations require an updated
                // device advertising `controller.operations_v1`.
                XCTAssertEqual(
                    fullRelay.availability(of: capability),
                    .unavailable(.deviceUpdateRequired("controller.operations_v1")),
                    "Older device without controller.operations_v1 must ask to update device for \(capability)"
                )
            } else {
                XCTAssertEqual(fullRelay.availability(of: capability), .unavailable(.localNetworkOnly), "Relay must reject LAN-only \(capability)")
            }

            // 6. Relay scope gating: removing each required scope fails closed with missingScope.
            if rule.relay {
                for requiredScope in rule.scopes {
                    var reduced = Self.allScopes
                    reduced.remove(requiredScope)
                    let missingScopeRelay = RemoteFeatureContext(
                        isLocal: false,
                        scopes: reduced,
                        deviceFeatures: Self.allKnownFeatures,
                        channels: Self.allChannelsOpen,
                        connected: true
                    )
                    XCTAssertEqual(
                        missingScopeRelay.availability(of: capability),
                        .unavailable(.missingScope(requiredScope)),
                        "Missing scope \(requiredScope) must block \(capability) on relay"
                    )
                }

                // Nil scopes on relay also fails closed.
                if let firstScope = rule.scopes.first {
                    let nilScopeRelay = RemoteFeatureContext(
                        isLocal: false,
                        scopes: nil,
                        deviceFeatures: Self.allKnownFeatures,
                        channels: Self.allChannelsOpen,
                        connected: true
                    )
                    XCTAssertEqual(nilScopeRelay.availability(of: capability), .unavailable(.missingScope(firstScope)))
                }

                // On the relay the device list is the only answer: an unknown
                // feature fails closed (docs/MOBILE.md), unlike on LAN.
                let unknownFeaturesRelay = RemoteFeatureContext(
                    isLocal: false,
                    scopes: Self.allScopes,
                    deviceFeatures: nil,
                    channels: Self.allChannelsOpen,
                    connected: true
                )
                if let feature = rule.deviceFeature {
                    XCTAssertEqual(unknownFeaturesRelay.availability(of: capability), .unavailable(.deviceUnsupported(feature)),
                                   "\(capability)")
                } else {
                    XCTAssertEqual(unknownFeaturesRelay.availability(of: capability), .available, "\(capability)")
                }

                // Relay with empty known device features blocks when deviceFeature required.
                let emptyFeaturesRelay = RemoteFeatureContext(
                    isLocal: false,
                    scopes: Self.allScopes,
                    deviceFeatures: [],
                    channels: Self.allChannelsOpen,
                    connected: true
                )
                if let feature = rule.deviceFeature {
                    XCTAssertEqual(emptyFeaturesRelay.availability(of: capability), .unavailable(.deviceUnsupported(feature)))
                } else {
                    XCTAssertEqual(emptyFeaturesRelay.availability(of: capability), .available)
                }
            }
        }
    }

    func testBlockPrecedenceOrdersRelayPathBeforeScopeBeforeDeviceFeatureBeforeChannel() {
        // Operation-backed capability on an older relay device -> deviceUpdateRequired wins.
        let relayClosed = RemoteFeatureContext(isLocal: false, scopes: [], deviceFeatures: [], channels: [:], connected: false)
        XCTAssertEqual(relayClosed.availability(of: RemoteCapability.listen), .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertEqual(relayClosed.availability(of: RemoteCapability.console), .unavailable(.deviceUpdateRequired("controller.operations_v1")))
        XCTAssertEqual(relayClosed.availability(of: RemoteCapability.system), .unavailable(.deviceUpdateRequired("controller.operations_v1")))

        // Relay capability missing both scope and feature/channel -> missingScope wins.
        XCTAssertEqual(relayClosed.availability(of: .cameraLive), .unavailable(.missingScope("camera")))
        XCTAssertEqual(relayClosed.availability(of: .talk), .unavailable(.missingScope("microphone.talk")))
        XCTAssertEqual(relayClosed.availability(of: .screenshotFrame), .unavailable(.missingScope("screen.view")))

        // Relay capability with scope present, missing feature and closed channel -> deviceUnsupported wins.
        let relayScopedNoFeatures = RemoteFeatureContext(
            isLocal: false,
            scopes: ["camera"],
            deviceFeatures: [],
            channels: [:],
            connected: false
        )
        XCTAssertEqual(relayScopedNoFeatures.availability(of: .cameraLive), .unavailable(.deviceUnsupported("camera.live")))

        // LAN capability with missing feature and closed channel -> deviceUnsupported wins over notConnected.
        let lanNoFeatures = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: [], channels: [:], connected: false)
        XCTAssertEqual(lanNoFeatures.availability(of: .listen), .unavailable(.deviceUnsupported("audio.playback")))
    }

    func testRemoteToolAggregationAcrossLANAndRelay() {
        let fullLAN = RemoteFeatureContext(
            isLocal: true,
            scopes: nil,
            deviceFeatures: Self.allKnownFeatures,
            channels: Self.allChannelsOpen,
            connected: true
        )
        for tool in RemoteTool.allCases {
            XCTAssertEqual(fullLAN.availability(of: tool), .available, "All tools available on full LAN: \(tool)")
        }

        // Full relay on an older device without controller.operations_v1: tools
        // with at least one DataChannel-backed capability stay available;
        // operation-only tools explain that the device needs an update.
        let fullRelay = RemoteFeatureContext(
            isLocal: false,
            scopes: Self.allScopes,
            deviceFeatures: Self.allKnownFeatures,
            channels: Self.allChannelsOpen,
            connected: true
        )
        let relayTools: Set<RemoteTool> = [.audio, .camera, .console, .screenshot, .pointer, .macros]
        for tool in RemoteTool.allCases {
            if relayTools.contains(tool) {
                XCTAssertEqual(fullRelay.availability(of: tool), .available, "Expected \(tool) available on full relay")
            } else {
                XCTAssertEqual(
                    fullRelay.availability(of: tool),
                    .unavailable(.deviceUpdateRequired("controller.operations_v1")),
                    "Expected \(tool) to report deviceUpdateRequired on older relay device"
                )
            }
        }

        // A relay tool whose relay-capable capability is blocked reports that
        // actionable reason, not "Local network only" from a LAN-only sibling.
        var relayWithoutTalk = fullRelay
        relayWithoutTalk.scopes = Self.allScopes.subtracting(["microphone.talk"])
        XCTAssertEqual(relayWithoutTalk.availability(of: RemoteTool.audio), .unavailable(.missingScope("microphone.talk")))
        var relayDisconnected = fullRelay
        relayDisconnected.connected = false
        XCTAssertEqual(relayDisconnected.availability(of: RemoteTool.screenshot), .unavailable(.notConnected))

        // Console and System stay available on LAN even if destructive.confirmation is absent,
        // because non-destructive capabilities (.console / .system) remain available.
        let lanWithoutDestructive = RemoteFeatureContext(
            isLocal: true,
            scopes: nil,
            deviceFeatures: [],
            channels: Self.allChannelsOpen,
            connected: true
        )
        XCTAssertEqual(lanWithoutDestructive.availability(of: RemoteTool.console), .available)
        XCTAssertEqual(lanWithoutDestructive.availability(of: RemoteTool.system), .available)
        XCTAssertEqual(lanWithoutDestructive.availability(of: RemoteCapability.respring), .unavailable(.deviceUnsupported("destructive.confirmation")))
        XCTAssertEqual(lanWithoutDestructive.availability(of: RemoteCapability.systemDestructive), .unavailable(.deviceUnsupported("destructive.confirmation")))

        // Tool with single unavailable capability returns that capability's block.
        XCTAssertEqual(lanWithoutDestructive.availability(of: RemoteTool.terminal), .unavailable(.deviceUnsupported("terminal.pty")))
        XCTAssertEqual(lanWithoutDestructive.availability(of: RemoteTool.files), .unavailable(.deviceUnsupported("files.streaming")))
        XCTAssertEqual(lanWithoutDestructive.availability(of: RemoteTool.photos), .unavailable(.deviceUnsupported("media.library")))
    }

    @MainActor
    func testRemoteDeviceServicesInvalidationFailsClosedAndRunsCleanups() throws {
        let address = try LocalDeviceAddress("10.0.1.99:8080")
        let http = LocalDeviceHTTP(address: address)
        let context = RemoteFeatureContext(
            isLocal: true,
            scopes: nil,
            deviceFeatures: Self.allKnownFeatures,
            channels: Self.allChannelsOpen,
            connected: true
        )
        let services = RemoteDeviceServices(
            http: http,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Test iPad",
            featureContext: context
        )

        XCTAssertNotNil(services.http(for: .console))
        XCTAssertNotNil(services.http(for: .system))

        var order: [Int] = []
        services.onInvalidate { order.append(1) }
        services.onInvalidate { order.append(2) }

        services.invalidate()
        XCTAssertEqual(order, [2, 1], "Cleanups run in LIFO order")
        XCTAssertEqual(services.availability(of: RemoteCapability.console), .unavailable(.notConnected))
        XCTAssertEqual(services.availability(of: RemoteTool.console), .unavailable(.notConnected))
        XCTAssertNil(services.http(for: .console))

        var immediate = false
        services.onInvalidate { immediate = true }
        XCTAssertTrue(immediate, "Cleanup registered after invalidation runs immediately")
    }
}
