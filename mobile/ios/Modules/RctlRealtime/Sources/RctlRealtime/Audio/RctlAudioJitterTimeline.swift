import Accelerate
import Foundation

/// Where each decoded packet goes on a player's sample timeline.
///
/// Network audio arrives unevenly. Playing every packet the moment it is
/// decoded clicks on each late packet; queueing every packet lets latency
/// grow without bound after a stall. The timeline keeps a small lead instead:
///
/// - On start, and whenever playback has nearly caught up with the schedule
///   (an underrun after a gap), the next packet is placed `target` ahead of
///   the playhead, so a short silence buys back the cushion once.
/// - A packet that would start more than `hardCap` ahead is dropped. That is
///   a burst after a stall; playing it would only add delay.
/// - When the lead stays above `target + trimMargin` for `trimAfter`
///   consecutive packets, packets are dropped until the lead is back at
///   `target`, so a cushion inflated by jitter drains instead of persisting.
///
/// Positions are in frames of the player's 48 kHz timeline. Value type with
/// no clock of its own, so it is tested without audio hardware.
public struct RctlAudioJitterTimeline: Sendable, Equatable {
    public struct Policy: Sendable, Equatable {
        public var target: Int64
        public var underrunMargin: Int64
        public var hardCap: Int64
        public var trimMargin: Int64
        public var trimAfter: Int

        public init(target: Int64, underrunMargin: Int64, hardCap: Int64, trimMargin: Int64, trimAfter: Int) {
            self.target = target
            self.underrunMargin = underrunMargin
            self.hardCap = hardCap
            self.trimMargin = trimMargin
            self.trimAfter = trimAfter
        }

        /// 120 ms cushion, 20 ms underrun margin, 600 ms hard cap; a lead
        /// above 240 ms for one second (50 packets) is trimmed.
        public static let realtime = Policy(target: 5_760, underrunMargin: 960, hardCap: 28_800,
                                            trimMargin: 5_760, trimAfter: 50)
    }

    public enum Placement: Equatable, Sendable {
        /// Schedule at this player sample time. `primed` is true when the
        /// cushion was (re)built because playback had run dry.
        case schedule(at: Int64, primed: Bool)
        case drop(DropReason)
    }

    public enum DropReason: Equatable, Sendable {
        /// The packet would start beyond the hard cap.
        case overCap
        /// Draining a lead that stayed high.
        case trim
    }

    public let policy: Policy
    /// Sample time where the next packet starts; nil before the first one.
    public private(set) var nextStart: Int64?
    public private(set) var droppedPackets = 0
    public private(set) var underruns = 0
    private var highLeadStreak = 0
    private var trimming = false

    public init(policy: Policy = .realtime) {
        self.policy = policy
    }

    /// Lead of the schedule over the playhead at `now`, in frames.
    public func lead(at now: Int64) -> Int64 {
        guard let nextStart else { return 0 }
        return max(0, nextStart - now)
    }

    public mutating func place(frames: Int, now: Int64) -> Placement {
        let frames = Int64(max(0, frames))
        var primed = false
        if nextStart == nil || nextStart! < now + policy.underrunMargin {
            if nextStart != nil { underruns += 1 }
            nextStart = now + policy.target
            primed = true
            highLeadStreak = 0
            trimming = false
        }
        let start = nextStart!
        let lead = start - now
        if lead > policy.hardCap {
            droppedPackets += 1
            return .drop(.overCap)
        }
        if trimming {
            if lead > policy.target {
                droppedPackets += 1
                return .drop(.trim)
            }
            trimming = false
            highLeadStreak = 0
        } else if lead > policy.target + policy.trimMargin {
            highLeadStreak += 1
            if highLeadStreak >= policy.trimAfter {
                trimming = true
                droppedPackets += 1
                return .drop(.trim)
            }
        } else {
            highLeadStreak = 0
        }
        nextStart = start + frames
        return .schedule(at: start, primed: primed)
    }

    /// Forgets the schedule (player restarted or stream changed).
    public mutating func reset() {
        nextStart = nil
        highLeadStreak = 0
        trimming = false
    }
}

/// Cuts a continuous mono sample stream into exact Opus frames. The backlog
/// is bounded: when more than `capacity` frames are waiting (the encoder or
/// network fell behind), the oldest samples are discarded, because stale
/// speech is worse than a gap.
public struct RctlAudioFrameChunker: Sendable {
    public let frameLength: Int
    public let capacity: Int
    public private(set) var discardedSamples = 0
    private var pending: [Float] = []
    private var head = 0

    public init(frameLength: Int = RctlOpus.framesPerPacket, capacity: Int = 10) {
        self.frameLength = max(1, frameLength)
        self.capacity = max(1, capacity)
        pending.reserveCapacity(self.frameLength * (self.capacity + 2))
    }

    public var pendingSamples: Int { pending.count - head }

    /// Appends samples and returns every complete frame, oldest first.
    public mutating func append<S: Collection>(_ samples: S) -> [[Float]] where S.Element == Float {
        if head > 0 && head == pending.count {
            pending.removeAll(keepingCapacity: true)
            head = 0
        }
        pending.append(contentsOf: samples)
        trimOverflow()
        let count = (pending.count - head) / frameLength
        guard count > 0 else { return [] }
        var frames: [[Float]] = []
        frames.reserveCapacity(count)
        let base = head
        for index in 0..<count {
            let start = base + index * frameLength
            frames.append(Array(pending[start..<(start + frameLength)]))
        }
        consume(count * frameLength)
        return frames
    }

    /// Zero-allocation streaming path for internal audio capture: invokes `emit`
    /// with a borrowed pointer to each complete frame in order.
    mutating func append(_ samples: UnsafeBufferPointer<Float>, emit: (UnsafeBufferPointer<Float>) -> Void) {
        guard !samples.isEmpty else { return }
        if head > 0 && head == pending.count {
            pending.removeAll(keepingCapacity: true)
            head = 0
        }
        // Fast path: empty backlog and at least one full frame arrives directly.
        if head == pending.count && samples.count >= frameLength {
            let limit = frameLength * capacity
            var offset = 0
            if samples.count > limit {
                let excess = samples.count - limit
                let removed = (excess / frameLength) * frameLength
                if removed > 0 {
                    offset = removed
                    discardedSamples += removed
                }
            }
            let remaining = samples.count - offset
            let fullFrames = remaining / frameLength
            if let base = samples.baseAddress {
                for index in 0..<fullFrames {
                    emit(UnsafeBufferPointer(start: base.advanced(by: offset + index * frameLength), count: frameLength))
                }
                let tailOffset = offset + fullFrames * frameLength
                let tailCount = samples.count - tailOffset
                if tailCount > 0 {
                    pending.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: tailOffset), count: tailCount))
                }
            }
            return
        }

        pending.append(contentsOf: samples)
        trimOverflow()
        let count = (pending.count - head) / frameLength
        guard count > 0 else { return }
        let baseIndex = head
        pending.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            for index in 0..<count {
                emit(UnsafeBufferPointer(start: ptr.advanced(by: baseIndex + index * frameLength), count: frameLength))
            }
        }
        consume(count * frameLength)
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: true)
        head = 0
    }

    private mutating func trimOverflow() {
        let available = pending.count - head
        let limit = frameLength * capacity
        if available > limit {
            let excess = available - limit
            // Whole frames only, so frame boundaries stay aligned to the
            // stream; at most `capacity` complete frames survive.
            let removed = (excess / frameLength) * frameLength
            if removed > 0 {
                head += removed
                discardedSamples += removed
            }
        }
    }

    private mutating func consume(_ samples: Int) {
        head += samples
        if head >= pending.count {
            pending.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= frameLength * 4 {
            pending.removeFirst(head)
            head = 0
        }
    }
}

/// Peak level of a block of samples in 0...1, for activity indication.
enum RctlAudioLevel {
    static func peak(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard let base = samples.baseAddress, !samples.isEmpty else { return 0 }
        var peak: Float = 0
        vDSP_maxmgv(base, 1, &peak, vDSP_Length(samples.count))
        if peak.isFinite {
            return min(1, peak)
        }
        // Fallback preserves exact handling of NaN / +/-Inf samples.
        peak = 0
        for sample in samples {
            let magnitude = abs(sample)
            if magnitude > peak { peak = magnitude }
        }
        return min(1, peak.isFinite ? peak : 0)
    }
}
