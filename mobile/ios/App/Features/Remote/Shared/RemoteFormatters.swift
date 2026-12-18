import Foundation

/// Compact formatting helpers shared across remote tools (Files and Photos).
enum RemoteFormatters {
    private static let units = ["B", "KB", "MB", "GB", "TB"]

    static func byteCount(_ bytes: Int64) -> String {
        guard bytes >= 0 else { return "0 B" }
        if bytes < 1_024 { return "\(bytes) B" }
        var value = Double(bytes) / 1_024.0
        var index = 1
        while value >= 1_024.0, index < 4 {
            value /= 1_024.0
            index += 1
        }
        let unit = units[index]
        if value >= 10.0 {
            let rounded = Int64(value.rounded(.toNearestOrEven))
            return "\(rounded) \(unit)"
        }
        let tenths = Int64((value * 10.0).rounded(.toNearestOrEven))
        return "\(tenths / 10).\(tenths % 10) \(unit)"
    }

    static func transferProgress(completed: Int64, total: Int64?) -> (detail: String, fraction: Double?) {
        if let total, total > 0 {
            let clamped = min(max(completed, 0), total)
            let fraction = Double(clamped) / Double(total)
            let percent = Int((fraction * 100).rounded())
            return ("\(byteCount(clamped)) of \(byteCount(total)) · \(percent)%", fraction)
        }
        return (byteCount(max(0, completed)), nil)
    }

    /// Formats video durations to match the web client (`0:12`, `1:05:09`).
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let rounded = Int(seconds.rounded())
        let hours = rounded / 3600
        let minutes = (rounded % 3600) / 60
        let secs = rounded % 60
        let tail = secs < 10 ? "0\(secs)" : "\(secs)"
        if hours > 0 {
            let mid = minutes < 10 ? "0\(minutes)" : "\(minutes)"
            return "\(hours):\(mid):\(tail)"
        }
        return "\(minutes):\(tail)"
    }

    @MainActor
    private static let mediaDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    @MainActor
    static func mediaDate(_ timestamp: Int64) -> String {
        mediaDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }
}
