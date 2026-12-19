#if DEBUG
import Foundation
import RctlRealtime

/// An in-memory device behind the `controller-operations` channel, for the
/// relay demo (`--rctl-remote-demo-path=relay`) and UI tests. It answers the
/// Stage 1 operations with invented data after a short delay, like a device
/// across the relay, and hands transfer operations to its
/// `controller-transfer` side. No network, no real identifiers.
final class RemoteRelayDemoOperations: ControllerOperationsTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.greatlove.rctl.demo-operations")
    private weak var client: ControllerOperationsClient?
    /// The same device's `controller-terminal` channel and shell.
    let terminal = RemoteRelayDemoTerminal()

    private var clipboard = "https://example.invalid/relay-notes"
    private var quality: (scale: Double, fps: Int, bitrate: Int) = (0.5, 30, 2_500_000)
    private var orientation = (locked: false, value: 0)
    private var speaker = true
    private var talkRoute = "speaker"
    private var talkRouteChosen = false
    private var listening: [String: Bool] = ["playback": false, "microphone": false]
    private var recordingStartedAt: Date?
    private var recordedSeconds = 63
    private var recordingOwned = true
    private var cameraPosition = "back"
    private var cameraRecording = false
    /// A stopped recording stays on the device, owned, until it is discarded.
    private var cameraRecordingKept = false

    /// The transfer side: files, Photos, snapshots, recordings and the
    /// confirmed destructive operations.
    private let transfers = RemoteRelayDemoTransfers()

    /// A client bound to a fresh demo device.
    static func makeClient() -> ControllerOperationsClient {
        makeDevice().client
    }

    /// Operations and transfer clients bound to one fresh demo device, and
    /// that device's terminal channel.
    static func makeDevice() -> (client: ControllerOperationsClient, transfers: ControllerTransferClient,
                                 terminal: RemoteRelayDemoTerminal) {
        let peer = RemoteRelayDemoOperations()
        let client = ControllerOperationsClient(transport: peer)
        peer.client = client
        let transfers = ControllerTransferClient(operations: client, transport: peer.transfers)
        peer.transfers.client = transfers
        return (client, transfers, peer.terminal)
    }

    func sendControllerOperation(_ request: Data) -> ControllerOperationsSendResult {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.uint64Value,
              let op = object["op"] as? String,
              let args = object["args"] as? [String: Any] else { return .closed }
        // The terminal answers its own confirmation (`terminal.open`); the
        // transfer side every other confirmed or transfer operation.
        let terminalConfirmation = op == "confirmation.issue" && args["operation"] as? String == "terminal.open"
        if !terminalConfirmation, RemoteRelayDemoTransfers.operations.contains(op) {
            transfers.handle(id: id, op, args) { [weak self] reply in self?.client?.receive(reply) }
            return .sent
        }
        lock.lock()
        let reply: Reply = switch terminal.answer(op, args) {
        case let .success(result)?: .success(result)
        case let .failure(refusal)?: .failure(refusal.code)
        case nil: answer(op, args)
        }
        lock.unlock()
        let body: [String: Any] = switch reply {
        case let .success(result): ["id": id, "result": result]
        case let .failure(code): ["id": id, "error": code]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return .closed }
        let delay: Double = op.hasPrefix("audio.playback.start") ? 0.6 : 0.12
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.client?.receive(data)
        }
        return .sent
    }

    private enum Reply {
        case success([String: Any])
        case failure(String)
    }

    // Called with the lock held.
    private func answer(_ op: String, _ args: [String: Any]) -> Reply {
        switch op {
        case "device.info": return .success(Self.deviceInfo)
        case "device.diagnostics": return .success(Self.diagnostics)
        case "screen.quality.get": return .success(qualityState)
        case "screen.quality.set":
            guard let scale = (args["scale"] as? NSNumber)?.doubleValue, let fps = (args["fps"] as? NSNumber)?.intValue,
                  let bitrate = (args["bitrate"] as? NSNumber)?.intValue else { return .failure("invalid_argument") }
            quality = (scale, fps, bitrate)
            return .success(qualityState)
        case "input.text": return .success(["typed": (args["text"] as? String)?.utf8.count ?? 0])
        case "device.brightness", "apps.launch", "apps.open_url", "device.alert", "device.toast", "device.fx":
            return .success(["ok": true])
        case "device.orientation.get": return .success(orientationState)
        case "device.orientation.set":
            let value = (args["orientation"] as? NSNumber)?.intValue ?? 0
            orientation = (value != 0, value)
            return .success(orientationState)
        case "apps.list":
            let cursor = (args["cursor"] as? NSNumber)?.intValue ?? 0
            let page = Array(Self.apps.dropFirst(cursor).prefix(8))
            let next: Any = cursor + page.count < Self.apps.count ? cursor + page.count : NSNull()
            return .success(["apps": page, "total": Self.apps.count, "next": next])
        case "clipboard.read":
            return .success(["text": clipboard, "truncated": false, "bytes": clipboard.utf8.count])
        case "clipboard.write":
            clipboard = args["text"] as? String ?? ""
            return .success(["ok": true])
        case "audio.output.get": return .success(outputState)
        case "audio.output.set":
            speaker = args["enabled"] as? Bool ?? true
            return .success(outputState)
        case "system.inventory":
            let kind = args["kind"] as? String ?? "packages"
            let items: [[String: Any]] = switch kind {
            case "tweaks": Self.tweaks
            case "dylibs": Self.dylibs
            default: Self.packages
            }
            return .success(["items": items, "total": items.count, "next": NSNull()])
        case "system.pkg_meta":
            let id = args["id"] as? String ?? ""
            return .success(["package": id, "version": "1.0.0", "maintainer": "Example Maintainer",
                             "description": "Invented package metadata for the relay demo."])
        case "system.pkg_files":
            return .success(["files": ["/Library/Application Support/Example/settings.plist", "/usr/bin/example-tool"],
                             "total": 2, "next": NSNull()])
        case "system.owner": return .success(["package": "com.example.tool"])
        case "audio.playback.start", "audio.playback.stop", "audio.microphone.start", "audio.microphone.stop":
            let parts = op.split(separator: ".")
            let source = String(parts[1])
            listening[source] = parts[2] == "start"
            return .success(listenState(source))
        case "audio.playback.status": return .success(listenState("playback").merging(["available": true]) { $1 })
        case "audio.microphone.status": return .success(listenState("microphone").merging(["available": true]) { $1 })
        case "audio.record.status": return .success(recordingState)
        case "audio.record.start":
            recordingOwned = true
            recordedSeconds = 0
            recordingStartedAt = Date()
            return .success(recordingState)
        case "audio.record.stop":
            if let started = recordingStartedAt { recordedSeconds += Int(Date().timeIntervalSince(started)) }
            recordingStartedAt = nil
            return .success(recordingState)
        case "audio.record.discard":
            recordingStartedAt = nil
            recordedSeconds = 0
            recordingOwned = false
            return .success(["ok": true])
        case "talk.route.get": return .success(["mode": talkRoute, "session": talkRouteChosen])
        case "talk.route.set":
            talkRoute = args["mode"] as? String ?? talkRoute
            talkRouteChosen = true
            return .success(["mode": talkRoute, "session": true])
        case "camera.live.status": return .success(cameraState)
        case "camera.live.position":
            cameraPosition = args["position"] as? String ?? cameraPosition
            return .success(cameraState)
        case "camera.record.start":
            cameraRecording = true
            cameraRecordingKept = true
            return .success(cameraState)
        case "camera.record.stop":
            cameraRecording = false
            return .success(cameraState)
        case "camera.record.discard":
            cameraRecording = false
            cameraRecordingKept = false
            return .success(["ok": true])
        case "camera.record.status":
            return .success(["owned": cameraRecordingKept, "recording": cameraRecording,
                             "record_ms": cameraRecordingKept ? 4_000 : 0, "record_bytes": cameraRecordingKept ? 73_728 : 0])
        default:
            return .failure("operation_unavailable")
        }
    }

    private var qualityState: [String: Any] {
        ["scale": quality.scale, "fps": quality.fps, "bitrate": quality.bitrate, "stream_viewer_active": false]
    }

    private var orientationState: [String: Any] {
        ["supported": true, "locked": orientation.locked, "orientation": orientation.value]
    }

    private var outputState: [String: Any] { ["device": speaker, "volume": 0.6, "saved": 0.6] }

    private func listenState(_ source: String) -> [String: Any] {
        let on = listening[source] ?? false
        return ["listening": on, "capturing": on, "listeners": on ? 1 : 0]
    }

    private var recordingState: [String: Any] {
        guard recordingOwned else { return ["owned": false, "recording": false, "available": true] }
        let running = recordingStartedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let seconds = recordedSeconds + running
        return ["owned": true, "recording": recordingStartedAt != nil, "seconds": seconds, "bytes": seconds * 8_000]
    }

    /// The demo camera runs (another viewer keeps it live), so switching and
    /// recording can be tried from the screen view.
    private var cameraState: [String: Any] {
        ["enabled": true, "state": "live", "position": cameraPosition, "fps": 10, "bitrate": 1_500_000,
         "recording": cameraRecording, "record_ms": cameraRecordingKept ? 4_000 : 0, "record_bytes": cameraRecordingKept ? 73_728 : 0,
         "controlled": true, "available": true, "recording_owned": cameraRecordingKept]
    }

    // MARK: Invented fixtures

    private static var deviceInfo: [String: Any] { [
        "name": "Studio iPad", "model": "iPad", "model_id": "iPad13,1", "ios": "14.8", "build": "18H17",
        "battery": "84%", "battery_state": "charging", "brightness": 0.72, "cpu": "arm64e · 8 cores",
        "memory": "8 GB", "storage": "184 GB free of 256 GB", "uptime": "4d 11h",
    ] }

    private static var diagnostics: [String: Any] { ["categories": [
        ["title": "Jailbreak", "fields": [["label": "Type", "value": "rootful"], ["label": "Packages", "value": "142"]]],
        ["title": "Performance", "fields": [["label": "Load avg", "value": "0.74 · 0.62 · 0.58"]]],
        ["title": "Storage", "fields": [["label": "Data", "value": "184.2 GB free of 256.0 GB"]]],
    ]] }

    private static let apps: [[String: String]] = [
        ["id": "com.apple.mobilecal", "name": "Calendar"], ["id": "com.apple.camera", "name": "Camera"],
        ["id": "com.apple.mobiletimer", "name": "Clock"], ["id": "com.apple.DocumentsApp", "name": "Files"],
        ["id": "com.apple.mobilemail", "name": "Mail"], ["id": "com.apple.MobileSMS", "name": "Messages"],
        ["id": "com.apple.Music", "name": "Music"], ["id": "com.apple.mobilenotes", "name": "Notes"],
        ["id": "com.apple.mobileslideshow", "name": "Photos"], ["id": "com.apple.mobilesafari", "name": "Safari"],
        ["id": "com.apple.Preferences", "name": "Settings"], ["id": "com.apple.weather", "name": "Weather"],
    ]

    private static var packages: [[String: Any]] { [
        ["id": "com.example.rctl", "name": "rctl", "version": "0.4.0", "section": "Networking",
         "author": "rctl contributors", "desc": "Remote screen, input, and system control daemon.", "size": 2_840_576],
        ["id": "com.example.springgrid", "name": "SpringGrid", "version": "2.1.4", "section": "Tweaks",
         "author": "Example Author", "desc": "Adjusts Home Screen icon spacing.", "size": 184_320],
        ["id": "com.example.tool", "name": "Example Tool", "version": "1.0.0", "section": "Utilities",
         "author": "Example Maintainer", "desc": "Command line helpers.", "size": 98_304],
    ] }

    private static var tweaks: [[String: Any]] { [
        ["name": "SpringGrid", "path": "/Library/MobileSubstrate/DynamicLibraries/SpringGrid.dylib",
         "bundles": ["com.apple.springboard"], "size": 98_304, "present": true, "enabled": true],
    ] }

    private static var dylibs: [[String: Any]] { [
        ["name": "libz.1.dylib", "path": "/usr/lib/libz.1.dylib", "size": 96_000, "injected": false],
    ] }
}
#endif
