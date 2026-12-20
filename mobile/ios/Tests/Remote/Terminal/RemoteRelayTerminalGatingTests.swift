import RctlProtocol
import RctlRealtime
import XCTest
@testable import Rctl

/// The relay terminal exists only when the device advertises
/// `controller.terminal_v1` (and the operations channel it opens with), the
/// controller holds `terminal`, and both channels are open on the screen peer.
final class RemoteRelayTerminalGatingTests: XCTestCase {
    private static let features: Set<String> = [
        "terminal.pty", ControllerOperationsContract.operationsFeature, ControllerOperationsContract.terminalFeature,
    ]
    private static let channels: [String: RctlRealtimeChannelState] = [
        ControllerOperationsContract.operationsChannel: .open, ControllerOperationsContract.terminalChannel: .open,
    ]

    private static func relay(scopes: Set<String> = ["screen.view", "terminal"], features: Set<String>? = features,
                              channels: [String: RctlRealtimeChannelState] = channels,
                              showsCamera: Bool = false) -> RemoteFeatureContext {
        RemoteFeatureContext(isLocal: false, scopes: scopes, deviceFeatures: features, channels: channels,
                             connected: true, showsCamera: showsCamera)
    }

    func testTerminalOperationsComeFromTheGeneratedTable() {
        let rule = RemoteFeatureContext.rule(for: RemoteCapability.terminal)
        XCTAssertEqual(rule.relayChannel, ControllerOperationsContract.terminalChannel)
        for name in rule.relayOperations {
            let operation = ControllerOperationsContract.operation(named: name)
            XCTAssertEqual(operation?.scope, "terminal", name)
            XCTAssertEqual(operation?.feature, ControllerOperationsContract.terminalFeature, name)
        }
        XCTAssertEqual(ControllerOperationsContract.operation(named: "terminal.open")?.confirmation, "always")
    }

    func testFullGrantOpensTheTerminalOnTheRelay() {
        XCTAssertEqual(Self.relay().availability(of: RemoteCapability.terminal), .available)
        XCTAssertEqual(Self.relay().availability(of: RemoteTool.terminal), .available)
    }

    func testGatingMatrix() {
        var noTerminalFeature = Self.features
        noTerminalFeature.remove(ControllerOperationsContract.terminalFeature)
        var noOperationsFeature = Self.features
        noOperationsFeature.remove(ControllerOperationsContract.operationsFeature)
        var noPTY = Self.features
        noPTY.remove("terminal.pty")
        var terminalClosed = Self.channels
        terminalClosed[ControllerOperationsContract.terminalChannel] = .closed
        var terminalMissing = Self.channels
        terminalMissing.removeValue(forKey: ControllerOperationsContract.terminalChannel)
        var terminalConnecting = Self.channels
        terminalConnecting[ControllerOperationsContract.terminalChannel] = .connecting
        var operationsClosed = Self.channels
        operationsClosed[ControllerOperationsContract.operationsChannel] = .closed

        let cases: [(String, RemoteFeatureContext, RemoteFeatureAvailability)] = [
            ("older device", Self.relay(features: noTerminalFeature), .unavailable(.deviceUpdateRequired(ControllerOperationsContract.terminalFeature))),
            ("no operations feature", Self.relay(features: noOperationsFeature), .unavailable(.deviceUpdateRequired(ControllerOperationsContract.operationsFeature))),
            ("unknown features", Self.relay(features: nil), .unavailable(.deviceUpdateRequired(ControllerOperationsContract.operationsFeature))),
            ("no PTY", Self.relay(features: noPTY), .unavailable(.deviceUnsupported("terminal.pty"))),
            ("no terminal scope", Self.relay(scopes: ["screen.view", "device.control"]), .unavailable(.missingScope("terminal"))),
            ("terminal channel closed", Self.relay(channels: terminalClosed), .unavailable(.notConnected)),
            ("terminal channel missing", Self.relay(channels: terminalMissing), .unavailable(.notConnected)),
            ("terminal channel connecting", Self.relay(channels: terminalConnecting), .unavailable(.notConnected)),
            ("operations channel closed", Self.relay(channels: operationsClosed), .unavailable(.notConnected)),
            ("camera peer", Self.relay(showsCamera: true), .unavailable(.screenViewOnly)),
            ("camera peer, older device", Self.relay(channels: terminalMissing, showsCamera: true), .unavailable(.screenViewOnly)),
        ]
        for (name, context, expected) in cases {
            XCTAssertEqual(context.availability(of: RemoteCapability.terminal), expected, name)
        }
    }

    func testLANKeepsTheWebSocketTerminalAndIgnoresRelayChannels() {
        let lan = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: ["terminal.pty"], channels: [:],
                                       connected: false, showsCamera: true)
        XCTAssertEqual(lan.availability(of: RemoteCapability.terminal), .available)
        let older = RemoteFeatureContext(isLocal: true, scopes: nil, deviceFeatures: [], channels: [:], connected: true)
        XCTAssertEqual(older.availability(of: RemoteCapability.terminal), .unavailable(.deviceUnsupported("terminal.pty")))
    }

    @MainActor
    func testServicesHandOutTheOperationsClientOnlyWhileTheTerminalIsAvailable() {
        let client = RemoteFakeOperationsPeer.makeClient().client
        let services = RemoteDeviceServices(http: nil, operations: client, realtime: RctlRealtimeSession { _ in },
                                            deviceName: "Lab iPad", featureContext: Self.relay())
        XCTAssertTrue(services.operations(for: RemoteCapability.terminal) === client)
        XCTAssertTrue(RemoteToolServiceFactory(services: services).terminalChannel() === services.realtime,
                      "a live relay session attaches to its screen peer")
        var closed = Self.channels
        closed[ControllerOperationsContract.terminalChannel] = .closed
        services.updateFeatureContext(Self.relay(channels: closed))
        XCTAssertNil(services.operations(for: RemoteCapability.terminal))
        services.invalidate()
        XCTAssertEqual(services.availability(of: RemoteCapability.terminal), .unavailable(.notConnected))
    }
}
