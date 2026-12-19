import Foundation
import RctlProtocol

/// A non-blocking notice when the device speaks a different protocol feature
/// level than this app. A different major version never connects (the LAN
/// capabilities probe and the relay device list both refuse it), so only the
/// minor level is reported here. The native app's own version is not tied to
/// the device's daemon version, unlike the browser client served by the
/// daemon itself, so versions alone are not compared.
enum RemoteCompatibilityNotice {
    static func message(device: WireProtocolVersion?, app: WireProtocolVersion = .current) -> String? {
        guard let device else { return nil }
        switch app.compatibility(with: device) {
        case .compatible, .incompatibleMajor:
            return nil
        case let .minorDifference(local, remote):
            return remote > local
                ? "The device is newer than this app (feature level \(remote), app \(local)). Update the app for every tool."
                : "The device software is older than this app (feature level \(remote), app \(local)). Some tools may be unavailable."
        }
    }

    /// The relay device list reports the device's protocol as two optional numbers.
    static func version(major: Int?, minor: Int?) -> WireProtocolVersion? {
        guard let major, let minor, major > 0, minor >= 0 else { return nil }
        return WireProtocolVersion(major: major, minor: minor)
    }
}
