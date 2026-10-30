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
public final class FrameAccumulator {
    private var buffer = Data()
    private let maxFrameSize: Int

    public init(maxFrameSize: Int = WireFraming.maxFrameSize) {
        self.maxFrameSize = maxFrameSize
    }

    public enum FramingError: Error, Equatable { case frameTooLarge(Int) }

    /// Append freshly-received bytes and return every complete frame now available.
    public func push(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        while true {
            guard buffer.count >= 4 else { break }
            let len = buffer.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let length = Int(len)
            if length > maxFrameSize { throw FramingError.frameTooLarge(length) }
            guard buffer.count >= 4 + length else { break }
            let start = buffer.index(buffer.startIndex, offsetBy: 4)
            let end = buffer.index(start, offsetBy: length)
            frames.append(Data(buffer[start..<end]))
            buffer.removeSubrange(buffer.startIndex..<end)
        }
        return frames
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
