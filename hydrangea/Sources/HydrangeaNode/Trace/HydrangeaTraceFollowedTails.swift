import Foundation
import HydrangeaProtocol

/// The open trace tails a standby received on its lanes (B5 lane tail; C3 §4.3), per followed
/// session: the owner's events past its last seal, and how far the owner vouched for them. The
/// N5 reads join a tail to the sealed chain this host holds, so a followed session reads as
/// `liveThrough(ownerClock)` where the tail is joined, and an interrupted step the tail covered
/// is no longer `unknown(openTail)`.
///
/// **Joining.** Every tail frame says which of the producer's seqs its events follow
/// (`afterSeq`). A frame that continues what is held appends; one that skips ahead (the standby
/// re-attached, or the owner sealed past a backlog) replaces it and starts unjoined. A tail is
/// *joined* once its base is at or below the newest seq the chain holds for its generation (or it
/// starts the generation), and stays joined while frames continue it.
///
/// **Replacement.** Events the chain holds sealed are dropped as segments replicate, and a chain
/// that moved to a newer generation (a successor sealed) drops the whole tail. Held in memory
/// only, bounded per session and in sessions: a standby that restarts has no tail until the next
/// frame, and its reads fall back to the sealed chain.
struct HydrangeaTraceFollowedTails: Sendable {
    static let maxEventsPerSession = 16_384
    static let maxSessions = 128

    struct Entry: Sendable, Equatable {
        var projectUUID: UUID
        var generation: UInt64
        /// The seq the held events follow with nothing between.
        var baseSeq: UInt64
        /// Dense, ascending from `baseSeq + 1`.
        var events: [HydrangeaTraceEvent]
        /// The newest time the owner vouched it had delivered everything it received.
        var liveThroughMs: UInt64
        /// The owner's last frame left events behind: nothing past what is held is vouched for.
        var partial: Bool
        /// The base is proven continuous with the chain (see the type's comment).
        var joined: Bool
        var touched: UInt64

        var throughSeq: UInt64 { baseSeq + UInt64(events.count) }
    }

    /// What a read of one session's tail contributes.
    struct Read: Sendable, Equatable {
        /// Events past the chain's newest sealed one, in seq order.
        var events: [HydrangeaTraceEvent]
        /// Nil: the tail is not joined to the chain, so it vouches for nothing.
        var completeness: HydrangeaTraceCompleteness?
    }

    private(set) var entries: [SessionID: Entry] = [:]
    private var counter: UInt64 = 0

    /// Takes in one frame's tail. Returns the events that were new, for live subscribers.
    @discardableResult
    mutating func ingest(_ tail: HydrangeaTraceTail, projectUUID: UUID) -> [HydrangeaTraceEvent] {
        counter += 1
        let after = tail.afterSeq ?? tail.events.first.map { $0.seq - 1 } ?? 0
        // Only a dense run in the tail's own generation joins; anything else is dropped from
        // the point it stops being one.
        var run: [HydrangeaTraceEvent] = []
        var expected = after + 1
        for event in tail.events where event.generation == tail.generation && event.seq >= expected {
            guard event.seq == expected else { break }
            run.append(event)
            expected += 1
        }
        var entry: Entry
        var fresh: [HydrangeaTraceEvent]
        if var held = entries[tail.sessionID], held.generation >= tail.generation {
            guard held.generation == tail.generation else { return [] }
            if after <= held.throughSeq {
                fresh = run.filter { $0.seq > held.throughSeq }
                held.events += fresh
                held.liveThroughMs = max(held.liveThroughMs, tail.liveThroughMs)
            } else {
                // A hole between what is held and this frame: start over from it, unjoined.
                fresh = run
                held = Entry(
                    projectUUID: projectUUID, generation: tail.generation, baseSeq: after,
                    events: run, liveThroughMs: max(held.liveThroughMs, tail.liveThroughMs),
                    partial: tail.partial, joined: after == 0, touched: counter)
            }
            held.partial = tail.partial
            held.projectUUID = projectUUID
            entry = held
        } else {
            fresh = run
            entry = Entry(
                projectUUID: projectUUID, generation: tail.generation, baseSeq: after,
                events: run, liveThroughMs: tail.liveThroughMs, partial: tail.partial,
                joined: after == 0, touched: counter)
        }
        if entry.events.count > Self.maxEventsPerSession {
            // The oldest go; a chain that has not sealed them yet leaves the tail unjoined.
            let drop = entry.events.count - Self.maxEventsPerSession
            entry.events.removeFirst(drop)
            entry.baseSeq += UInt64(drop)
            entry.joined = false
        }
        entry.touched = counter
        entries[tail.sessionID] = entry
        if entries.count > Self.maxSessions,
            let oldest = entries.min(by: { $0.value.touched < $1.value.touched })?.key
        {
            entries[oldest] = nil
        }
        return fresh
    }

    /// The tail's part of a read against a chain whose newest sealed event is `lastSealed`.
    /// Drops what the chain now holds, and the whole tail once a newer generation sealed.
    mutating func read(_ sessionID: SessionID, lastSealed: HydrangeaTraceCursor?) -> Read? {
        guard var entry = entries[sessionID] else { return nil }
        if let lastSealed, lastSealed.generation > entry.generation {
            entries[sessionID] = nil
            return nil
        }
        if let lastSealed, lastSealed.generation == entry.generation {
            if lastSealed.seq >= entry.baseSeq { entry.joined = true }
            if lastSealed.seq > entry.baseSeq {
                let drop = min(Int(lastSealed.seq - entry.baseSeq), entry.events.count)
                entry.events.removeFirst(drop)
                entry.baseSeq = lastSealed.seq
            }
        }
        entries[sessionID] = entry
        let completeness: HydrangeaTraceCompleteness?
        if !entry.joined {
            completeness = nil
        } else if entry.partial {
            completeness = .openTail(lastMs: entry.events.last?.atMs ?? entry.liveThroughMs)
        } else {
            completeness = .liveThrough(ms: entry.liveThroughMs)
        }
        return Read(events: entry.events, completeness: completeness)
    }

    func projectUUID(of sessionID: SessionID) -> UUID? { entries[sessionID]?.projectUUID }

    func entry(_ sessionID: SessionID) -> Entry? { entries[sessionID] }
}
