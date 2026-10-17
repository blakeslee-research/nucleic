import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// The session's open trace tail on a standby's lane (B5 lane tail; C3 §4.3): what the owner's
/// trace holds past its last seal, so the standby can vouch for an interrupted step the sealed
/// segments never reached.
///
/// Each standby gets a delta: the events after the last one it was sent (`afterSeq`), at most
/// ``maxEventsPerFrame`` events and ``maxPlaintextBytes`` bytes per frame and one frame per
/// pump, sent after the pump's file ops, native bytes and transcript, so a chatty step cannot
/// starve them. A frame that leaves events behind is `partial` and vouches for nothing new; a
/// quiet tail still sends its vouch (`liveThroughMs`) every ``vouchInterval``.
public enum LaneTraceTail {
    public static let maxEventsPerFrame = 256
    public static let maxPlaintextBytes = 256 * 1024
    public static let vouchInterval: TimeInterval = 1

    /// What one standby was last sent of the tail.
    public struct Position: Sendable, Equatable {
        /// The last event sent; a newer generation, or one the owner's tail no longer reaches,
        /// starts the standby over from the tail's base.
        public var through: HydrangeaTraceCursor
        /// The newest `liveThroughMs` sent.
        public var vouchMs: UInt64
        public var sentAt: Date

        public init(through: HydrangeaTraceCursor, vouchMs: UInt64, sentAt: Date) {
            self.through = through
            self.vouchMs = vouchMs
            self.sentAt = sentAt
        }
    }

    /// The delta for a standby at `position` (nil: nothing sent yet), or nil when there is
    /// nothing new and its vouch is fresh. `tail` is the producer's whole unsealed tail with its
    /// `afterSeq` (the seq its events follow).
    public static func delta(
        of tail: HydrangeaTraceTail, after position: Position?, now: Date,
        maxEvents: Int = maxEventsPerFrame, maxBytes: Int = maxPlaintextBytes
    ) -> HydrangeaTraceTail? {
        let base = tail.afterSeq ?? (tail.events.first.map { $0.seq - 1 } ?? 0)
        var after = base
        var events = tail.events
        if let position, position.through.generation == tail.generation,
            position.through.seq >= base
        {
            after = position.through.seq
            events = events.filter { $0.seq > after }
        }
        let sameGeneration = position?.through.generation == tail.generation
        if events.isEmpty, sameGeneration, let position,
            now.timeIntervalSince(position.sentAt) < vouchInterval
                || tail.liveThroughMs <= position.vouchMs
        {
            return nil
        }
        var partial = false
        if events.count > maxEvents {
            events = Array(events.prefix(maxEvents))
            partial = true
        }
        while events.count > 1, encodedSize(events) > maxBytes {
            events = Array(events.prefix(events.count / 2))
            partial = true
        }
        // A frame that leaves events behind vouches for nothing new: the producer's vouch covers
        // what it holds, and part of that is still on the owner.
        let vouch = partial
            ? (sameGeneration ? position?.vouchMs ?? 0 : 0) : tail.liveThroughMs
        return HydrangeaTraceTail(
            traceFormat: tail.traceFormat, sessionID: tail.sessionID, generation: tail.generation,
            events: events, liveThroughMs: vouch, afterSeq: after, partial: partial)
    }

    /// Where a standby stands after being sent `delta`.
    public static func position(after delta: HydrangeaTraceTail, now: Date) -> Position {
        let through = delta.events.last?.seq ?? delta.afterSeq ?? 0
        return Position(
            through: HydrangeaTraceCursor(generation: delta.generation, seq: through),
            vouchMs: delta.liveThroughMs, sentAt: now)
    }

    private static func encodedSize(_ events: [HydrangeaTraceEvent]) -> Int {
        events.reduce(0) { $0 + ((try? $1.encodedLine().count) ?? 0) + 1 }
    }
}

public extension LaneSealer {
    /// Seals a trace tail under this end's key generation, as `LaneFrame.traceTail` carries it.
    func seal(_ tail: HydrangeaTraceTail) throws -> Data {
        try key.seal(try ProtocolJSON.encode(tail))
    }

    /// Opens a frame's `traceTail` under the generation the frame names.
    func openTail(_ sealed: Data, keyGeneration: UInt64?) throws -> HydrangeaTraceTail {
        let generation = keyGeneration ?? 1
        guard let opener = opener(generation) else {
            throw LaneBatchError.keyGeneration(frame: generation, held: key.generation)
        }
        return try ProtocolJSON.decode(HydrangeaTraceTail.self, from: try opener.open(sealed))
    }
}
