import Foundation

/// The device PTY bridge's WebSocket framing (docs/TERMINAL.md): binary
/// frames `[1][UTF-8 input]` and `[2][cols BE16][rows BE16]` to the device;
/// raw PTY bytes back.
public enum TerminalFraming {
    public static let inputTag: UInt8 = 1
    public static let resizeTag: UInt8 = 2
    /// Input is split into frames of at most this many payload bytes, so one
    /// large paste never becomes one huge frame.
    public static let maxInputPayload = 16 * 1024

    public static func inputFrames(_ bytes: [UInt8]) -> [Data] {
        guard !bytes.isEmpty else { return [] }
        var frames: [Data] = []
        frames.reserveCapacity(bytes.count / maxInputPayload + 1)
        var start = 0
        while start < bytes.count {
            var end = min(start + maxInputPayload, bytes.count)
            // Never split a UTF-8 sequence across frames: back up to a lead byte.
            if end < bytes.count {
                var cut = end
                while cut > start, bytes[cut] & 0xC0 == 0x80 { cut -= 1 }
                if cut > start { end = cut }
            }
            var frame = Data(capacity: end - start + 1)
            frame.append(inputTag)
            frame.append(contentsOf: bytes[start..<end])
            frames.append(frame)
            start = end
        }
        return frames
    }

    public static func resizeFrame(_ size: TerminalGridSize) -> Data {
        let columns = UInt16(size.columns)
        let rows = UInt16(size.rows)
        return Data([resizeTag, UInt8(columns >> 8), UInt8(columns & 0xFF), UInt8(rows >> 8), UInt8(rows & 0xFF)])
    }
}
