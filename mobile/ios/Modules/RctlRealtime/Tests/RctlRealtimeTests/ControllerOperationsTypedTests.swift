@preconcurrency import Foundation
import XCTest
@testable import RctlRealtime

/// Typed Stage 1 operations: argument rules before sending, request shapes,
/// paging and strict result decoding.
final class ControllerOperationsTypedTests: XCTestCase {
    private func client(_ replies: @escaping @Sendable (FakeOperationsPeer.Request) -> String)
        -> (ControllerOperationsClient, FakeOperationsPeer) {
        makeOperationsClient { request in #"{"id":\#(request.id),"result":\#(replies(request))}"# }
    }

    func testTypedTextIsUSKeyboardOnlyAndBounded() async throws {
        let (client, peer) = client { request in #"{"typed":\#((request.args["text"] as? String)?.utf8.count ?? 0)}"# }
        let typed = try await client.typeText("Hello,\tworld\n")
        XCTAssertEqual(typed, 13)
        for text in ["caf\u{e9}", "emoji \u{1F600}", "", String(repeating: "a", count: 513)] {
            do { try await client.typeText(text); XCTFail(text) } catch {
                XCTAssertTrue(error is DeviceConsoleInputError, text)
            }
        }
        XCTAssertEqual(peer.requests.count, 1, "Refused text is never sent")
        XCTAssertEqual(peer.requests[0].op, "input.text")
    }

    func testURLAndBundleRulesMatchTheDevice() async throws {
        let (client, peer) = client { _ in #"{"ok":true}"# }
        try await client.openURL("prefs:root=General")
        try await client.openURL("https://example.com/path?q=1")
        for bad in ["FILE:///var/mobile", "https://user:secret@example.com/", "https://exa mple.com", "javascript:alert(1)",
                    "https://example.com/" + String(repeating: "a", count: 2_048)] {
            do { try await client.openURL(bad); XCTFail(bad) } catch {
                XCTAssertTrue(error is DeviceConsoleInputError, bad)
            }
        }
        try await client.launchApp(bundleID: "com.example.Notes-2")
        for bad in ["com.example/notes", "com example", ""] {
            do { try await client.launchApp(bundleID: bad); XCTFail(bad) } catch {}
        }
        XCTAssertEqual(peer.requests.map(\.op), ["apps.open_url", "apps.open_url", "apps.launch"])
        XCTAssertEqual(peer.requests[2].args["bundle"] as? String, "com.example.Notes-2")
    }

    func testEffectArgumentsAreClampedToTheContract() async throws {
        let (client, peer) = client { _ in #"{"ok":true}"# }
        try await client.playEffect(.say(text: "Hi", pitch: 5, rate: -1))
        try await client.playEffect(.flash(times: 99, hexColor: "#00FF00"))
        try await client.playEffect(.banner(text: "Note", seconds: 120))
        try await client.playEffect(.sound(id: 1007))
        try await client.playEffect(.spook(text: ""))
        let args = peer.requests.map(\.args)
        XCTAssertEqual(args[0]["pitch"] as? Double, 2)
        XCTAssertEqual(args[0]["rate"] as? Double, 0)
        XCTAssertEqual(args[1]["times"] as? Int, 20)
        XCTAssertEqual(args[1]["color"] as? String, "00ff00")
        XCTAssertEqual(args[2]["secs"] as? Double, 30)
        XCTAssertEqual(args[3]["id"] as? Int, 1007)
        XCTAssertEqual(args[4]["effect"] as? String, "spook")
        do { try await client.playEffect(.sound(id: 0)); XCTFail() } catch {}
        do { try await client.showAlert(title: "Two\nlines", message: ""); XCTFail() } catch {}
        do { try await client.showAlert(title: " ", message: " "); XCTFail() } catch {}
    }

    func testClipboardLimitAndTruncation() async throws {
        let (client, peer) = client { request in
            request.op == "clipboard.read" ? #"{"text":"abc","truncated":true,"bytes":70000}"# : #"{"ok":true}"#
        }
        let read = try await client.clipboard()
        XCTAssertEqual(read, ControllerClipboardText(text: "abc", truncated: true, bytes: 70_000))
        try await client.setClipboard(String(repeating: "a", count: 32_768))
        try await client.setClipboard("")
        do { try await client.setClipboard(String(repeating: "a", count: 32_769)); XCTFail() } catch {}
        XCTAssertEqual(peer.requests.count, 3)
    }

    func testQualityRangeAndStreamViewerRefusal() async throws {
        let (client, _) = makeOperationsClient { request in
            request.op == "screen.quality.get"
                ? #"{"id":\#(request.id),"result":{"scale":0.5,"fps":30,"bitrate":2500000,"stream_viewer_active":true}}"#
                : #"{"id":\#(request.id),"error":"stream_viewer_active"}"#
        }
        let quality = try await client.screenQuality()
        XCTAssertEqual(quality, ControllerScreenQuality(scale: 0.5, fps: 30, bitrate: 2_500_000, streamViewerActive: true))
        do { _ = try await client.setScreenQuality(DeviceQualityConfig(preset: .balanced)); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .refused(.streamViewerActive))
        }
        do { _ = try await client.setScreenQuality(DeviceQualityConfig(scale: 0.1, fps: 30, bitrate: 1_000_000)); XCTFail() } catch {
            XCTAssertTrue(error is DeviceConsoleInputError)
        }
    }

    func testAppsArePagedUntilNextIsNull() async throws {
        let (client, peer) = client { request in
            switch request.args["cursor"] as? Int {
            case 0: #"{"apps":[{"id":"com.example.a","name":"A"},{"id":"com.example.b","name":"B"}],"total":3,"next":2}"#
            default: #"{"apps":[{"id":"com.example.c","name":"C"},{"id":"com.example.a","name":"Dup"}],"total":3,"next":null}"#
            }
        }
        let apps = try await client.apps()
        XCTAssertEqual(apps.map(\.id), ["com.example.a", "com.example.b", "com.example.c"])
        XCTAssertEqual(peer.requests.map { $0.args["cursor"] as? Int }, [0, 2])
    }

    func testANonAdvancingCursorIsAnInvalidReplyNotALoop() async throws {
        let (client, peer) = client { _ in #"{"items":[],"total":9,"next":0}"# }
        do { _ = try await client.packages(); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply)
        }
        XCTAssertEqual(peer.requests.count, 1)
    }

    func testSystemInventoryDecodesTheLANShapes() async throws {
        let (client, peer) = client { request in
            switch (request.op, request.args["kind"] as? String) {
            case ("system.inventory", "packages"?):
                #"{"items":[{"id":"com.example.tool","name":"Tool","version":"1.0","size":10}],"total":1,"next":null}"#
            case ("system.inventory", "tweaks"?):
                #"{"items":[{"name":"Grid","path":"/Library/MobileSubstrate/DynamicLibraries/Grid.dylib","enabled":false}],"total":1,"next":null}"#
            case ("system.inventory", "dylibs"?):
                #"{"items":[{"name":"libz.dylib","path":"/usr/lib/libz.dylib","injected":false}],"total":1,"next":null}"#
            case ("system.pkg_files", _):
                #"{"files":["/usr/bin/tool"],"total":1,"next":null}"#
            case ("system.owner", _):
                #"{"package":"com.example.tool"}"#
            default:
                #"{"package":"com.example.tool","version":"1.0"}"#
            }
        }
        let packages = try await client.packages()
        XCTAssertEqual(packages.map(\.id), ["com.example.tool"])
        let tweaks = try await client.tweaks()
        XCTAssertEqual(tweaks.first?.enabled, false)
        let dylibs = try await client.dylibs()
        XCTAssertEqual(dylibs.process, "rctld")
        XCTAssertEqual(dylibs.dylibs.map(\.path), ["/usr/lib/libz.dylib"])
        let files = try await client.packageFiles(id: "com.example.tool")
        XCTAssertEqual(files, ["/usr/bin/tool"])
        let owner = try await client.packageOwner(path: "/usr/bin/tool")
        XCTAssertEqual(owner, "com.example.tool")
        _ = try await client.packageMeta(id: "com.example.tool")
        do { _ = try await client.packageOwner(path: "relative/path"); XCTFail() } catch {}
        do { _ = try await client.packageMeta(id: "bad id"); XCTFail() } catch {}
        XCTAssertEqual(peer.requests.count, 6)
    }

    func testListenRequiresTheRequestedState() async throws {
        let (client, peer) = client { request in
            request.op.hasSuffix(".start")
                ? #"{"listening":true,"capturing":true,"listeners":2}"#
                : #"{"listening":true,"capturing":true,"listeners":2}"#
        }
        let started = try await client.setListening(.playback, true)
        XCTAssertEqual(started.listeners, 2)
        do { _ = try await client.setListening(.roomMicrophone, false); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply, "A stop that still listens is not confirmed")
        }
        XCTAssertEqual(peer.requests.map(\.op), ["audio.playback.start", "audio.microphone.stop"])
    }

    func testRecordingOfAnotherSessionIsNotShown() async throws {
        let (client, _) = client { request in
            request.op == "audio.record.status"
                ? #"{"owned":false,"recording":true,"seconds":40,"bytes":9000,"available":false}"#
                : #"{"owned":true,"recording":false,"seconds":74,"bytes":592000}"#
        }
        let foreign = try await client.microphoneRecordingStatus()
        XCTAssertEqual(foreign, ControllerRecordingStatus(owned: false, recording: false, seconds: 0, bytes: 0, available: false))
        let stopped = try await client.setMicrophoneRecording(false)
        XCTAssertEqual(stopped, ControllerRecordingStatus(owned: true, recording: false, seconds: 74, bytes: 592_000))
    }

    func testTalkRouteRejectsUnknownModes() async throws {
        let (client, peer) = client { _ in #"{"mode":"both","session":true}"# }
        let route = try await client.setTalkRoute("both")
        XCTAssertEqual(route, ControllerTalkRoute(mode: "both", session: true))
        do { _ = try await client.setTalkRoute("loud"); XCTFail() } catch {}
        let (bad, _) = self.client { _ in #"{"mode":"loud","session":true}"# }
        do { _ = try await bad.talkRoute(); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply)
        }
        XCTAssertEqual(peer.requests.count, 1)
    }

    func testCameraStatusCarriesNoDevicePathAndHidesForeignRecordings() async throws {
        let (client, peer) = client { request in
            switch request.op {
            case "camera.live.position":
                #"{"enabled":true,"state":"live","position":"front","record_path":"/tmp/x.ts","recording":true,"record_ms":4000,"record_bytes":9000,"controlled":true,"available":true,"recording_owned":false}"#
            default:
                #"{"enabled":true,"state":"live","position":"back","recording":true,"record_ms":4000,"record_bytes":9000,"controlled":true,"available":true,"recording_owned":true}"#
            }
        }
        let switched = try await client.setCameraPosition(.front)
        XCTAssertEqual(switched.camera.position, .front)
        XCTAssertNil(switched.camera.recordPath)
        XCTAssertFalse(switched.camera.recording)
        XCTAssertEqual(switched.camera.recordBytes, 0)
        let recording = try await client.setCameraRecording(true)
        XCTAssertTrue(recording.camera.recording)
        XCTAssertEqual(recording.camera.recordMilliseconds, 4_000)
        XCTAssertTrue(recording.recordingOwned)
        XCTAssertEqual(peer.requests.map(\.op), ["camera.live.position", "camera.record.start"])
        XCTAssertEqual(peer.requests[0].args["position"] as? String, "front")

        let (bad, _) = self.client { _ in #"{"enabled":true,"state":"sideways","position":"back"}"# }
        do { _ = try await bad.cameraStatus(); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply)
        }
    }

    func testActionsRequireAnOKResult() async throws {
        let (client, _) = client { _ in #"{"ok":false}"# }
        do { try await client.setBrightness(0.5); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply)
        }
        let (missing, _) = self.client { _ in #"{}"# }
        do { try await missing.discardCameraRecording(); XCTFail() } catch {
            XCTAssertEqual(error as? ControllerOperationError, .invalidReply)
        }
    }
}
