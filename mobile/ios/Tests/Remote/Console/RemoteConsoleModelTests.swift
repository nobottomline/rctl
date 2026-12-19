import RctlRealtime
import UIKit
import XCTest
@testable import Rctl

@MainActor
final class RemoteConsoleModelTests: XCTestCase {
    private static let fullLAN = RemoteFeatureContext(
        isLocal: true,
        scopes: nil,
        deviceFeatures: ["screen.webrtc", "destructive.confirmation"],
        channels: ["control": .open],
        connected: true
    )

    private func makeServices(context: RemoteFeatureContext = fullLAN, isDemo: Bool = false) -> RemoteDeviceServices {
        RemoteDeviceServices(
            http: nil,
            realtime: RctlRealtimeSession { _ in },
            deviceName: "Lab iPad",
            featureContext: context,
            isDemo: isDemo
        )
    }

    func testBrightnessCoalescesRapidUpdatesWhileRequestIsInFlight() async {
        let stub = ScriptedConsoleService()
        var firstContinuation: CheckedContinuation<Void, Never>?
        var brightnessCalls: [Double] = []
        let firstStarted = expectation(description: "first brightness request started")
        let secondFinished = expectation(description: "coalesced brightness request finished")

        stub.onSetBrightness = { value in
            brightnessCalls.append(value)
            if brightnessCalls.count == 1 {
                firstStarted.fulfill()
                await withCheckedContinuation { cont in
                    firstContinuation = cont
                }
            } else if brightnessCalls.count == 2 {
                secondFinished.fulfill()
            }
        }

        let model = RemoteConsoleModel(services: makeServices(), service: stub)
        model.setBrightness(0.2)
        await fulfillment(of: [firstStarted], timeout: 2)

        // Rapid slider drag while 0.2 is still in flight; intermediate values must collapse to 0.85.
        model.setBrightness(0.4)
        model.setBrightness(0.6)
        model.setBrightness(0.85)
        XCTAssertEqual(model.brightness, 0.85, accuracy: 0.001)

        firstContinuation?.resume()
        await fulfillment(of: [secondFinished], timeout: 2)

        XCTAssertEqual(brightnessCalls, [0.2, 0.85])
    }

    func testBrightnessIgnoresUpdatesWhenCapabilityUnavailableOrInvalidated() async {
        let stub = ScriptedConsoleService()
        var calls: [Double] = []
        stub.onSetBrightness = { calls.append($0) }

        let relayContext = RemoteFeatureContext(
            isLocal: false,
            scopes: ["screen.view", "device.control"],
            deviceFeatures: ["destructive.confirmation"],
            channels: ["control": .open],
            connected: true
        )
        let services = makeServices(context: relayContext)
        let model = RemoteConsoleModel(services: services, service: stub)
        model.setBrightness(0.75)
        await Task.yield()
        XCTAssertTrue(calls.isEmpty, "Brightness is LAN-only and must not send on relay")

        let lanServices = makeServices()
        let lanModel = RemoteConsoleModel(services: lanServices, service: stub)
        lanServices.invalidate()
        XCTAssertTrue(lanModel.isStopped)
        lanModel.setBrightness(0.9)
        await Task.yield()
        XCTAssertTrue(calls.isEmpty, "Invalidated model must not send requests")
    }

    func testResolveBundleIDAndAppFiltering() {
        let apps = [
            DeviceApp(id: "com.apple.Preferences", name: "Settings"),
            DeviceApp(id: "com.apple.mobilesafari", name: "Safari"),
            DeviceApp(id: "org.coolstar.SileoStore", name: "Sileo"),
        ]

        XCTAssertEqual(RemoteConsoleModel.resolveBundleID(for: "settings", in: apps), "com.apple.Preferences")
        XCTAssertEqual(RemoteConsoleModel.resolveBundleID(for: "  Safari ", in: apps), "com.apple.mobilesafari")
        XCTAssertEqual(RemoteConsoleModel.resolveBundleID(for: "com.custom.app", in: apps), "com.custom.app")

        XCTAssertEqual(RemoteConsoleModel.filterApps(apps, query: "sileo").map(\.id), ["org.coolstar.SileoStore"])
        XCTAssertEqual(RemoteConsoleModel.filterApps(apps, query: "mobilesafari").map(\.id), ["com.apple.mobilesafari"])
        XCTAssertEqual(RemoteConsoleModel.filterApps(apps, query: "   ").count, 3)
    }

    func testDiagnosticsRunsOnDemandSurfacesFailureAndRecovers() async throws {
        let stub = ScriptedConsoleService()
        stub.diagnosticsResult = .failure(LocalDeviceAPIError.http(status: 500, message: "diagnostics failed"))
        let model = RemoteConsoleModel(services: makeServices(), service: stub)

        XCTAssertEqual(model.diagnostics, .idle)

        model.runDiagnostics()
        try await waitUntil { model.diagnostics.errorMessage != nil }
        XCTAssertTrue(model.diagnostics.errorMessage?.contains("diagnostics failed") == true)

        let expected = DeviceDiagnostics(categories: [
            .init(title: "Jailbreak", fields: [.init(label: "Type", value: "rootful")]),
        ])
        stub.diagnosticsResult = .success(expected)
        model.runDiagnostics()
        try await waitUntil { model.diagnostics == .loaded(expected) }
        XCTAssertEqual(model.diagnostics, .loaded(expected))
    }

    func testConsoleViewControllerLoadsDemoAndGatesRespringWithoutConfirmationFeature() async throws {
        let noDestructive = RemoteFeatureContext(
            isLocal: true,
            scopes: nil,
            deviceFeatures: ["screen.webrtc"],
            channels: ["control": .open],
            connected: true
        )
        let services = makeServices(context: noDestructive, isDemo: true)
        let model = RemoteConsoleModel(services: services)
        let controller = RemoteConsoleViewController(model: model)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()

        try await waitUntil { model.deviceInfo.value != nil }
        controller.view.layoutIfNeeded()

        let respring = findButton(identifier: "console-respring", in: controller.view)
        XCTAssertNotNil(respring)
        XCTAssertFalse(respring?.isEnabled ?? true, "Respring must be disabled without destructive.confirmation")
    }

    // MARK: - Helpers

    private func waitUntil(timeout: TimeInterval = 2, condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func findButton(identifier: String, in root: UIView) -> RCButton? {
        if let button = root as? RCButton, button.accessibilityIdentifier == identifier { return button }
        for subview in root.subviews {
            if let found = findButton(identifier: identifier, in: subview) { return found }
        }
        return nil
    }
}

@MainActor
private final class ScriptedConsoleService: RemoteConsoleServicing {
    var infoResult: Result<DeviceInfo, Error> = .success(DeviceInfo(name: "Lab iPad", ios: "14.8", brightness: 0.5))
    var audioResult: Result<DeviceAudioOutputInfo, Error> = .success(DeviceAudioOutputInfo(deviceEnabled: true, volume: 0.4))
    var diagnosticsResult: Result<DeviceDiagnostics, Error> = .success(DeviceDiagnostics(categories: []))
    var appsResult: Result<[DeviceApp], Error> = .success([])
    var onSetBrightness: (@MainActor (Double) async -> Void)?
    var onDiagnostics: (@MainActor () async -> Void)?

    func deviceInfo() async throws -> DeviceInfo { try infoResult.get() }
    func audioOutputInfo() async throws -> DeviceAudioOutputInfo { try audioResult.get() }
    func setBrightness(_ value: Double) async throws { await onSetBrightness?(value) }
    func diagnostics() async throws -> DeviceDiagnostics {
        await onDiagnostics?()
        return try diagnosticsResult.get()
    }
    func apps() async throws -> [DeviceApp] { try appsResult.get() }
    func launchApp(bundleID: String) async throws {}
    func openURL(_ urlString: String) async throws {}
    func typeText(_ text: String) async throws {}
    func showAlert(title: String, message: String) async throws {}
    func showToast(_ text: String) async throws {}
    func showBanner(_ text: String, seconds: Double) async throws {}
    func speak(_ text: String, pitch: Double?, rate: Double?) async throws {}
    func playSound(id: UInt32) async throws {}
    func flashScreen(times: Int, hexColor: String) async throws {}
    func spook(_ text: String) async throws {}
    func runScript(_ jsonString: String) async throws {}
    func respring() async throws {}
}

extension RemoteConsoleModelTests {
    func testCancelledSendFinishingLateDoesNotUnblockTheNextSend() async {
        let stub = ScriptedConsoleService()
        var calls: [Double] = []
        var waiting: [CheckedContinuation<Void, Never>] = []
        stub.onSetBrightness = { value in
            calls.append(value)
            await withCheckedContinuation { waiting.append($0) }
        }
        let model = RemoteConsoleModel(services: makeServices(), service: stub)
        model.setBrightness(0.2)
        let firstStarted = await waitFor { calls.count == 1 }
        XCTAssertTrue(firstStarted)

        // Backgrounding cancels; on return the slider sends again.
        model.cancelInFlightWork()
        model.setBrightness(0.7)
        let secondStarted = await waitFor { calls.count == 2 }
        XCTAssertTrue(secondStarted)

        // The cancelled first send answers now. It must not clear the flags
        // of the second, so the next value waits instead of being sent.
        waiting.removeFirst().resume()
        try? await Task.sleep(nanoseconds: 50_000_000)
        model.setBrightness(0.9)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(calls, [0.2, 0.7], "one brightness request at a time")

        waiting.removeFirst().resume()
        let coalesced = await waitFor { calls == [0.2, 0.7, 0.9] }
        XCTAssertTrue(coalesced)
        waiting.forEach { $0.resume() }
        model.stop()
    }

    func testLoadsCutShortByBackgroundingDoNotStayLoading() async {
        let stub = ScriptedConsoleService()
        var release: CheckedContinuation<Void, Never>?
        stub.onDiagnostics = { await withCheckedContinuation { release = $0 } }
        let model = RemoteConsoleModel(services: makeServices(), service: stub)
        model.runDiagnostics()
        let loading = await waitFor { model.diagnostics.isLoading && release != nil }
        XCTAssertTrue(loading)

        model.cancelInFlightWork()
        XCTAssertEqual(model.diagnostics, .idle, "a cancelled load returns to idle")
        release?.resume()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.diagnostics, .idle, "its late answer is ignored")

        stub.onDiagnostics = nil
        model.runDiagnostics()
        let loaded = await waitFor { model.diagnostics.value != nil }
        XCTAssertTrue(loaded)
        model.stop()
    }

    private func waitFor(_ timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }
}
