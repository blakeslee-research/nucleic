import Foundation

/// Length-prefixed framing for the byte stream (SYNC_PROTOCOL §4.4: "length-prefixed AEAD
/// ciphertext"). TCP/WS guarantee in-order bytes but not message boundaries, so each frame
/// is a 4-byte big-endian length followed by that many payload bytes. The payload is an
/// encrypted `Frame` once `SecureChannel` is in play; pre-handshake bytes use the same shape.
public enum WireFraming {
    /// Hard cap so a malicious/corrupt length can't make us buffer unboundedly. Transcript
    /// event batches are small; 16 MiB is far above any legitimate frame.
    public static let maxFrameSize = 16 * 1024 * 1024

    public static func frame(_ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 4)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}

/// Reassembles whole frames from arbitrarily-chunked stream reads. Not thread-safe by
/// itself — drive it from the transport's serial receive path.
///
/// Consumed bytes are skipped with a read offset instead of being cut from the front of the
/// buffer after every frame (that made one push of many small frames quadratic: each removal
/// moved everything still buffered). The consumed prefix is cut off only once it is worth a move
/// (`compactIfWorthwhile`), so each byte is moved a constant number of times and the buffer is at
/// most twice what is unconsumed plus one compaction floor. The frames returned, their order,
/// `frameTooLarge` and the bytes that stay buffered after it are exactly what the
/// cut-after-every-frame form gave.
public final class FrameAccumulator {
    private var buffer = Data()
    /// Bytes of `buffer` already handed out as frames. Always in `0...buffer.count`.
    private var readOffset = 0
    private let maxFrameSize: Int

    /// The consumed prefix is cut off once it reaches this and is at least half the buffer.
    private static let compactionFloor = 64 * 1024
    /// A buffer that held more than this and has shrunk to a quarter of it or less is copied
    /// into a fresh allocation, so one large frame does not pin its high-water mark for good.
    private static let releaseThreshold = 256 * 1024

    public init(maxFrameSize: Int = WireFraming.maxFrameSize) {
        self.maxFrameSize = maxFrameSize
    }

    public enum FramingError: Error, Equatable { case frameTooLarge(Int) }

    /// Bytes the accumulator currently holds, consumed prefix included. Read by tests: it stays
    /// within twice what is still unconsumed plus `compactionFloor`.
    package var heldByteCount: Int { buffer.count }
    /// `compactionFloor`, for the same tests.
    package static var heldByteSlack: Int { compactionFloor }

    /// Append freshly-received bytes and return every complete frame now available.
    public func push(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        defer { compactIfWorthwhile() }
        while true {
            let available = buffer.count - readOffset
            guard available >= 4 else { break }
            let base = buffer.startIndex + readOffset
            var len: UInt32 = 0
            for index in base..<(base + 4) { len = (len << 8) | UInt32(buffer[index]) }
            let length = Int(len)
            if length > maxFrameSize { throw FramingError.frameTooLarge(length) }
            guard available - 4 >= length else { break }
            let start = base + 4
            frames.append(buffer.subdata(in: start..<(start + length)))
            readOffset += 4 + length
        }
        return frames
    }

    /// Drops the consumed prefix once all of the buffer is consumed, or once the prefix is both at
    /// least `compactionFloor` and at least half the buffer. After a large buffer has shrunk to a
    /// quarter or less the remainder is copied out and the large allocation released.
    private func compactIfWorthwhile() {
        guard readOffset > 0 else { return }
        let before = buffer.count
        if readOffset == before {
            if before > Self.releaseThreshold {
                buffer = Data()
            } else {
                buffer.removeAll(keepingCapacity: true)
            }
            readOffset = 0
            return
        }
        guard readOffset >= Self.compactionFloor, readOffset * 2 >= before else { return }
        let first = buffer.startIndex + readOffset
        if before > Self.releaseThreshold, (before - readOffset) * 4 <= before {
            buffer = buffer.subdata(in: first..<(buffer.startIndex + before))
        } else {
            buffer.removeSubrange(buffer.startIndex..<first)
        }
        readOffset = 0
    }
}

// MARK: - Sender-side frame cap

extension WireFraming {
    /// Above this a sealed frame is worth one log line (kind and size): every reply that ever
    /// tripped a receiver's `frameTooLarge` crossed it first, so the line names the culprit.
    public static let largeFrameNoticeSize = 1024 * 1024

    /// A frame the sender refused to seal: its payload would exceed every receiver's
    /// `maxFrameSize`, and a receiver closes the connection on such a length prefix. Thrown
    /// before any cipher state moves, so the connection stays usable for the next frame.
    public struct OutboundFrameTooLarge: Error, Equatable, Sendable {
        /// The message kind, when the caller named one (log vocabulary only).
        public let kind: String
        /// The frame payload the sender would have written, length prefix excluded.
        public let size: Int
        public let limit: Int

        public init(kind: String, size: Int, limit: Int = WireFraming.maxFrameSize) {
            self.kind = kind
            self.size = size
            self.limit = limit
        }
    }
}

/// The sender's view of every frame it seals: refuses one over the cap, and turns one over
/// `largeFrameNoticeSize` into a log line, rate-limited per kind so a fan-out of large frames
/// logs once per window rather than once per frame. Pure bookkeeping: the caller owns the
/// logger and the clock.
public struct OutboundFrameSizeMonitor: Sendable {
    public static let defaultNoticeInterval: Duration = .seconds(60)

    private let noticeInterval: Duration
    private var lastNoticeAt: [String: ContinuousClock.Instant] = [:]
    private var suppressed: [String: Int] = [:]

    public init(noticeInterval: Duration = OutboundFrameSizeMonitor.defaultNoticeInterval) {
        self.noticeInterval = noticeInterval
    }

    /// One frame payload of `size` bytes (length prefix excluded). Returns the line to log, if
    /// any; throws `OutboundFrameTooLarge` when the frame must not be sealed (log that with
    /// `noteRefusal`).
    public mutating func admit(
        kind: String, size: Int, now: ContinuousClock.Instant = .now
    ) throws -> String? {
        if size > WireFraming.maxFrameSize {
            throw WireFraming.OutboundFrameTooLarge(kind: kind, size: size)
        }
        guard size > WireFraming.largeFrameNoticeSize else { return nil }
        return line(key: kind, now: now, "large frame: \(kind) \(size) bytes")
    }

    /// The line for a frame the sender refused to seal, under the same per-kind rate limit.
    public mutating func noteRefusal(
        _ refused: WireFraming.OutboundFrameTooLarge, now: ContinuousClock.Instant = .now
    ) -> String? {
        line(
            key: "refused \(refused.kind)", now: now,
            "refused to seal \(refused.kind): \(refused.size) bytes is over the "
                + "\(refused.limit) byte frame cap")
    }

    private mutating func line(
        key: String, now: ContinuousClock.Instant, _ text: String
    ) -> String? {
        if let last = lastNoticeAt[key], last.duration(to: now) < noticeInterval {
            suppressed[key, default: 0] += 1
            return nil
        }
        lastNoticeAt[key] = now
        guard let skipped = suppressed.removeValue(forKey: key), skipped > 0 else { return text }
        return text + " (\(skipped) more since the last line)"
    }
}
