import Foundation

/// Compact formatting helpers shared across remote tools (Files and Photos).
enum RemoteFormatters {
    static func byteCount(_ bytes: Int64) -> String {
        guard bytes >= 0 else { return "0 B" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var index = 0
        while value >= 1024, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if index == 0 { return "\(bytes) B" }
        let formatted = value >= 10 ? String(format: "%.0f", value) : String(format: "%.1f", value)
        return "\(formatted) \(units[index])"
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
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    @MainActor
    static func mediaDate(_ timestamp: Int64) -> String {
        mediaDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }
}
