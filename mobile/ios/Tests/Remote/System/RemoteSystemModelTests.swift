import RctlRealtime
import XCTest
@testable import Rctl

@MainActor
final class RemoteSystemModelTests: XCTestCase {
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

    // MARK: - Pure filtering, sorting, formatting

    func testPackageFilteringAndSorting() {
        let packages = [
            DevicePackage(id: "com.a.user", name: "Beta", section: "Tweaks", size: 500, role: "", installed: 100),
            DevicePackage(id: "com.b.user", name: "Alpha", section: "Utilities", size: 2000, role: "", installed: 300),
            DevicePackage(id: "org.dev", name: "DevKit", section: "Development", size: 9000, role: "developer", installed: 400),
            DevicePackage(id: "org.cydia", name: "CydiaBase", section: "Packaging", size: 100, role: "cydia", installed: 200),
            DevicePackage(id: "org.hacker", name: "CoreTools", section: "System", size: 400, role: "hacker", installed: 250),
        ]

        // User hides developer/cydia/hacker, sorted by name.
        let userByName = RemoteSystemPresentation.filterPackages(packages, query: "", filter: .user, sort: .name)
        XCTAssertEqual(userByName.map(\.id), ["com.b.user", "com.a.user"])

        // Expert shows all, sorted by size descending.
        let expertBySize = RemoteSystemPresentation.filterPackages(packages, query: "", filter: .expert, sort: .size)
        XCTAssertEqual(expertBySize.map(\.id), ["org.dev", "com.b.user", "com.a.user", "org.hacker", "org.cydia"])

        // Recent shows all sorted by install date descending regardless of sort picker.
        let recent = RemoteSystemPresentation.filterPackages(packages, query: "", filter: .recent, sort: .name)
        XCTAssertEqual(recent.map(\.id), ["org.dev", "com.b.user", "org.hacker", "org.cydia", "com.a.user"])

        // Search matches section / identifier / name case-insensitively.
        let search = RemoteSystemPresentation.filterPackages(packages, query: "packaging", filter: .expert, sort: .name)
        XCTAssertEqual(search.map(\.id), ["org.cydia"])
    }

    func testTweakAndDylibFilteringAndFormatting() {
        let tweaks = [
            DeviceTweak(name: "BetaTweak", path: "/Library/MobileSubstrate/DynamicLibraries/BetaTweak.dylib", bundles: ["com.apple.springboard"], executables: [], enabled: true),
            DeviceTweak(name: "AlphaTweak", path: "/Library/MobileSubstrate/DynamicLibraries/AlphaTweak.dylib.disabled", bundles: [], executables: ["mediaserverd"], enabled: false),
            DeviceTweak(name: "GlobalTweak", path: "/Library/MobileSubstrate/DynamicLibraries/GlobalTweak.dylib", bundles: [], executables: [], enabled: true),
        ]

        XCTAssertEqual(RemoteSystemPresentation.filterTweaks(tweaks, query: "", filter: .enabled).map(\.name), ["BetaTweak", "GlobalTweak"])
        XCTAssertEqual(RemoteSystemPresentation.filterTweaks(tweaks, query: "", filter: .disabled).map(\.name), ["AlphaTweak"])
        XCTAssertEqual(RemoteSystemPresentation.filterTweaks(tweaks, query: "mediaserverd", filter: .all).map(\.name), ["AlphaTweak"])

        XCTAssertEqual(RemoteSystemPresentation.targetSummary(for: tweaks[0]), "1 app")
        XCTAssertEqual(RemoteSystemPresentation.targetSummary(for: tweaks[1]), "1 target")
        XCTAssertEqual(RemoteSystemPresentation.targetSummary(for: tweaks[2]), "Global · no filter")

        let dylibs = [
            DeviceDylib(name: "Spring.dylib", path: "/Library/MobileSubstrate/DynamicLibraries/Spring.dylib", size: 512, injected: true),
            DeviceDylib(name: "Foundation", path: "/System/Library/Frameworks/Foundation.framework/Foundation", size: 2_097_152, injected: false),
        ]
        XCTAssertEqual(RemoteSystemPresentation.filterDylibs(dylibs, query: "", filter: .injected).map(\.name), ["Spring.dylib"])
        XCTAssertEqual(RemoteSystemPresentation.filterDylibs(dylibs, query: "", filter: .system).map(\.name), ["Foundation"])
        XCTAssertEqual(RemoteSystemPresentation.formatBytes(512), "512 B")
        XCTAssertEqual(RemoteSystemPresentation.formatBytes(2048), "2 KB")
        XCTAssertEqual(RemoteSystemPresentation.formatBytes(2_097_152), "2.0 MB")
    }

    // MARK: - Model state machine & races

    func testStaleTabResponseDoesNotOverwriteNewerRefresh() async {
        let stub = ScriptedSystemService()
        var firstContinuation: CheckedContinuation<[DevicePackage], Error>?
        let firstStarted = expectation(description: "first packages load started")
        var callCount = 0

        stub.onPackages = {
            callCount += 1
            if callCount == 1 {
                firstStarted.fulfill()
                return try await withCheckedThrowingContinuation { cont in
                    firstContinuation = cont
                }
            }
            return [DevicePackage(id: "com.new.pkg", name: "Fresh")]
        }

        let model = RemoteSystemModel(services: makeServices(), service: stub)
        let first = Task { await model.loadTabAsync(.packages, force: true) }
        await fulfillment(of: [firstStarted], timeout: 2)

        // Second refresh finishes first with fresh data.
        await model.loadTabAsync(.packages, force: true)
        XCTAssertEqual(model.packages?.map(\.id), ["com.new.pkg"])

        // Late first response must be discarded.
        firstContinuation?.resume(returning: [DevicePackage(id: "com.old.pkg", name: "Stale")])
        await first.value

        XCTAssertEqual(model.packages?.map(\.id), ["com.new.pkg"])
        XCTAssertFalse(model.isBusy(.packages))
    }

    func testRefreshFailureRetainsCachedDataAndIsolatesPerTabErrors() async {
        let stub = ScriptedSystemService()
        stub.onPackages = { [DevicePackage(id: "com.a", name: "PkgA")] }
        stub.onTweaks = { throw LocalDeviceAPIError.http(status: 500, message: "tweaks failed") }

        let model = RemoteSystemModel(services: makeServices(), service: stub)
        await model.loadTabAsync(.packages, force: true)
        await model.loadTabAsync(.tweaks, force: true)

        XCTAssertEqual(model.packages?.count, 1)
        XCTAssertNil(model.error(for: .packages))
        XCTAssertNotNil(model.error(for: .tweaks))

        // Failing refresh on packages keeps cached packages visible alongside error.
        stub.onPackages = { throw LocalDeviceAPIError.http(status: 503, message: "busy") }
        await model.loadTabAsync(.packages, force: true)
        XCTAssertEqual(model.packages?.count, 1)
        XCTAssertTrue(model.error(for: .packages)?.contains("busy") == true)
    }

    func testToggleTweakRemovePackageAndRespringUpdateStateInDemoService() async throws {
        let services = makeServices(isDemo: true)
        let model = RemoteSystemModel(services: services)

        await model.loadTabAsync(.packages)
        await model.loadTabAsync(.tweaks)
        await model.loadTabAsync(.dylibs)

        let initialPackages = try XCTUnwrap(model.packages)
        let springGridTweak = try XCTUnwrap(model.tweaks?.first { $0.name == "SpringGrid" })
        XCTAssertTrue(springGridTweak.enabled)
        XCTAssertFalse(model.needsRespring)

        // Toggle tweak off -> updates tweak and prompts respring.
        let toggleResult = try await model.toggleTweak(springGridTweak)
        XCTAssertTrue(toggleResult.ok)
        XCTAssertFalse(toggleResult.enabled)
        XCTAssertTrue(model.needsRespring)
        let updatedTweak = try XCTUnwrap(model.tweaks?.first { $0.name == "SpringGrid" })
        XCTAssertFalse(updatedTweak.enabled)
        XCTAssertTrue(updatedTweak.path.hasSuffix(".dylib.disabled"))

        // Owner lookup works even on a .disabled tweak path.
        let owner = try await model.lookupOwner(path: updatedTweak.path)
        XCTAssertEqual(owner, "com.example.springgrid")

        // Remove package -> removes package and its tweak.
        let removeResult = try await model.removePackage(id: "com.example.springgrid")
        XCTAssertTrue(removeResult.ok)
        XCTAssertEqual(model.packages?.count, initialPackages.count - 1)
        XCTAssertNil(model.tweaks?.first { $0.name == "SpringGrid" })

        // Respring clears respring prompt.
        try await model.respring()
        XCTAssertFalse(model.needsRespring)
    }

    func testServiceInvalidationStopsSystemModel() {
        let services = makeServices(isDemo: true)
        let model = RemoteSystemModel(services: services)
        XCTAssertEqual(model.availability(of: .system), .available)

        services.invalidate()
        XCTAssertTrue(model.isStopped)
        XCTAssertEqual(model.availability(of: .system), .unavailable(.notConnected))
        XCTAssertEqual(model.availability(of: .systemDestructive), .unavailable(.notConnected))
    }
}

@MainActor
private final class ScriptedSystemService: RemoteSystemServicing {
    var onPackages: (@MainActor () async throws -> [DevicePackage]) = { [] }
    var onTweaks: (@MainActor () async throws -> [DeviceTweak]) = { [] }
    var onDylibs: (@MainActor () async throws -> DeviceDylibList) = { DeviceDylibList(process: "rctld", dylibs: []) }

    func packages() async throws -> [DevicePackage] { try await onPackages() }
    func packageMeta(id: String) async throws -> DevicePackageMeta { DevicePackageMeta() }
    func packageFiles(id: String) async throws -> [String] { [] }
    func packageOwner(path: String) async throws -> String? { nil }
    func tweaks() async throws -> [DeviceTweak] { try await onTweaks() }
    func dylibs() async throws -> DeviceDylibList { try await onDylibs() }
    var toggleOK = true
    var toggles: [(path: String, enabled: Bool)] = []
    func toggleTweak(path: String, enabled: Bool) async throws -> DeviceTweakToggleResult {
        toggles.append((path, enabled))
        return DeviceTweakToggleResult(ok: toggleOK, enabled: toggleOK ? enabled : !enabled)
    }
    func removePackage(id: String) async throws -> DevicePackageRemoveResult { DevicePackageRemoveResult(ok: true, output: "") }
    func respring() async throws {}
}

extension RemoteSystemModelTests {
    func testTweakToggleTheDeviceRefusedIsAnErrorAndShowsTheRealState() async throws {
        let service = ScriptedSystemService()
        let tweak = DeviceTweak(name: "ExampleTweak", path: "/Library/MobileSubstrate/DynamicLibraries/ExampleTweak.dylib",
                                bundles: [], executables: [], size: 1, present: true, enabled: true)
        service.onTweaks = { [tweak] }
        service.toggleOK = false
        let model = RemoteSystemModel(services: makeServices(), service: service)
        await model.loadTabAsync(.tweaks)

        do {
            _ = try await model.toggleTweak(tweak)
            XCTFail("ok: false must not read as success")
        } catch {
            XCTAssertEqual(error as? RemoteSystemError, .tweakNotChanged("ExampleTweak"))
        }
        XCTAssertFalse(model.needsRespring, "nothing changed, so no respring is offered")
        XCTAssertEqual(service.toggles.count, 1)
        XCTAssertEqual(model.currentTweak(for: tweak)?.enabled, true, "the re-read list is what the detail shows")
    }

    func testCurrentTweakFindsEitherPathVariant() async {
        let service = ScriptedSystemService()
        let disabled = DeviceTweak(name: "ExampleTweak", path: "/Library/MobileSubstrate/DynamicLibraries/ExampleTweak.dylib.disabled",
                                   bundles: [], executables: [], size: 1, present: true, enabled: false)
        service.onTweaks = { [disabled] }
        let model = RemoteSystemModel(services: makeServices(), service: service)
        await model.loadTabAsync(.tweaks)
        let asked = DeviceTweak(name: "ExampleTweak", path: "/Library/MobileSubstrate/DynamicLibraries/ExampleTweak.dylib",
                                bundles: [], executables: [], size: 1, present: true, enabled: true)
        XCTAssertEqual(model.currentTweak(for: asked)?.path, disabled.path)
    }

    func testTabCutShortByBackgroundingLoadsAgainOnReturn() async {
        let service = ScriptedSystemService()
        var release: CheckedContinuation<Void, Never>?
        service.onPackages = {
            await withCheckedContinuation { release = $0 }
            return []
        }
        let model = RemoteSystemModel(services: makeServices(), service: service)
        model.loadTab(.packages)
        let deadline = Date().addingTimeInterval(2)
        while release == nil, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        model.cancelInFlightWork()
        XCTAssertFalse(model.isLoaded(.packages))
        XCTAssertFalse(model.isBusy(.packages))

        service.onPackages = { [DevicePackage(id: "com.example.one", name: "One", section: "Tweaks", size: 1, role: "", installed: 1)] }
        release?.resume()
        model.resumeFromBackground()
        let reloadDeadline = Date().addingTimeInterval(2)
        while !model.isLoaded(.packages), Date() < reloadDeadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.packages?.count, 1, "the skeleton does not stay forever")
    }
}
