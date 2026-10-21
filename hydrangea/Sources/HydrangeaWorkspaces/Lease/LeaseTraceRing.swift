import Foundation
import HydrangeaProtocol

/// The grantor's bounded ring of a lease's undelivered trace events (hydrangea/docs/
/// HYDRANGEA_LEASES_C5_PLAN.md §1.8, §8.16): what the leased guest's gate, exec records and DNS
/// answers produced that the lease's owner has not yet acknowledged ingesting. It is held only for
/// resume and adoption, never durably: the session's trace is the owner's chain.
///
/// - **Numbering.** Each event is renumbered with the ring's position in its `seq` (from 1,
///   `generation` 0, the form the wire carries; the owner's producer assigns the real position when
///   it records the event). A chunk is a contiguous run, so the owner deduplicates and acknowledges
///   by `seq`.
/// - **Bounds.** At most ``Limits/maxEvents`` events and ``Limits/maxBytes`` encoded bytes (the
///   tail's own bounds, 256 events / 256 KiB). The oldest events are dropped to make room, and
///   what they were is never silent: the dropped run is replaced by one loss marker, a `gap`
///   event (`deliverySink`) that keeps the sequence position of the last event it stands for and
///   counts them. Later drops fold into the same marker, so it leads the ring until acknowledged.
///   B7 reads a gap in a step's window as unknown evidence (it asks), never as a clean step.
/// - **Acknowledgement.** ``acknowledge(through:)`` discards everything at or below the position
///   the owner ingested.
/// - **Resend.** ``nextChunk()`` hands out unsent events in bounded chunks; ``rewind()`` makes
///   every unacknowledged event unsent again (a re-opened view, an adoption, a retry).
public struct LeaseTraceRing: Sendable, Equatable {
    public struct Limits: Sendable, Equatable {
        public var maxEvents: Int
        public var maxBytes: Int
        /// The largest chunk ``nextChunk()`` returns (always at least one event).
        public var chunkEvents: Int
        public var chunkBytes: Int

        public init(
            maxEvents: Int = 256, maxBytes: Int = 256 * 1024, chunkEvents: Int = 64,
            chunkBytes: Int = 32 * 1024
        ) {
            self.maxEvents = max(2, maxEvents)
            self.maxBytes = max(1_024, maxBytes)
            self.chunkEvents = max(1, chunkEvents)
            self.chunkBytes = max(1, chunkBytes)
        }
    }

    /// What a loss marker stands for.
    private struct Loss: Sendable, Equatable {
        var count: UInt64
        var fromMs: UInt64
        var toMs: UInt64
    }

    private struct Entry: Sendable, Equatable {
        var event: HydrangeaTraceEvent
        var bytes: Int
        var loss: Loss?
    }

    public let limits: Limits
    private var entries: [Entry] = []
    private var bytes = 0
    private var next: UInt64 = 1
    /// The highest position the owner acknowledged.
    public private(set) var acknowledged: UInt64 = 0
    private var sent: UInt64 = 0
    /// Events dropped to stay in bounds, over the ring's life (each is inside a loss marker).
    public private(set) var droppedEvents: UInt64 = 0

    public init(limits: Limits = Limits()) { self.limits = limits }

    /// The position of the newest event or marker; 0 before the first.
    public var tip: UInt64 { next - 1 }
    /// Events and markers not yet acknowledged.
    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var hasUnsent: Bool { tip > max(sent, acknowledged) }
    /// Whether a loss marker is still held (the owner has not yet acknowledged past it).
    public var holdsLossMarker: Bool { entries.first?.loss != nil }
    /// The unacknowledged events and markers, oldest first.
    public var events: [HydrangeaTraceEvent] { entries.map(\.event) }

    /// Add `events` at the tip, numbering them, and drop the oldest to stay in bounds.
    public mutating func append(_ events: [HydrangeaTraceEvent]) {
        for event in events {
            let numbered = event.sequenced(seq: next, generation: 0)
            next += 1
            let size = Self.size(of: numbered)
            entries.append(Entry(event: numbered, bytes: size))
            bytes += size
        }
        enforceLimits()
    }

    /// The owner ingested everything at or below `position`.
    public mutating func acknowledge(through position: UInt64) {
        let position = min(position, tip)
        guard position > acknowledged else { return }
        acknowledged = position
        sent = max(sent, position)
        let drop = entries.prefix { $0.event.seq <= position }.count
        for entry in entries.prefix(drop) { bytes -= entry.bytes }
        entries.removeFirst(drop)
    }

    /// Everything unacknowledged is unsent again.
    public mutating func rewind() { sent = acknowledged }

    /// The same events, numbered afresh from 1 and all unsent: what an adopting lease inherits.
    /// Its receiver has ingested nothing from it, so a run that began past the position the
    /// previous owner had acknowledged would read as having a hole.
    public mutating func renumber() {
        for index in entries.indices {
            entries[index].event = entries[index].event.sequenced(
                seq: UInt64(index + 1), generation: 0)
        }
        next = UInt64(entries.count + 1)
        acknowledged = 0
        sent = 0
    }

    /// The next contiguous run of unsent events, at most one chunk; nil when none is owed.
    public mutating func nextChunk() -> [HydrangeaTraceEvent]? {
        let from = max(sent, acknowledged)
        var chunk: [HydrangeaTraceEvent] = []
        var size = 0
        for entry in entries where entry.event.seq > from {
            if !chunk.isEmpty,
                chunk.count >= limits.chunkEvents || size + entry.bytes > limits.chunkBytes
            {
                break
            }
            chunk.append(entry.event)
            size += entry.bytes
        }
        guard let last = chunk.last else { return nil }
        sent = last.seq
        return chunk
    }

    // MARK: The receiving side

    /// The events of a received run that are new to a receiver that has ingested through `done`:
    /// oldest first, a resent range dropped. A run that starts past `done + 1` with no loss marker
    /// leading it has a hole (a chunk that never arrived); the hole is made explicit with a loss
    /// marker of its own, so the receiver's trace records that events are missing and never
    /// reads the evidence as complete.
    public static func fresh(in events: [HydrangeaTraceEvent], after done: UInt64)
        -> [HydrangeaTraceEvent]
    {
        let ordered = events.filter { $0.seq > done }.sorted { $0.seq < $1.seq }
        guard let first = ordered.first, first.seq > done + 1, !isLossMarker(first) else {
            return ordered
        }
        let loss = Loss(count: first.seq - done - 1, fromMs: first.atMs, toMs: first.atMs)
        let before = first.sequenced(seq: first.seq - 1, generation: 0)
        return [marker(for: loss, standingAt: before)] + ordered
    }

    /// Whether `event` is a ring's loss marker.
    public static func isLossMarker(_ event: HydrangeaTraceEvent) -> Bool {
        guard case .gap(let gap) = event.body else { return false }
        return gap.reason.known == .deliverySink && event.attribution.source.known == .ingest
    }

    // MARK: Bounds

    private mutating func enforceLimits() {
        var evicted: [Entry] = []
        while true {
            let hasMarker = entries.first?.loss != nil
            // Once anything is dropped the ring holds a marker, which takes a slot of its own.
            let markerSlot = !hasMarker && !evicted.isEmpty ? 1 : 0
            guard entries.count + markerSlot > limits.maxEvents || bytes > limits.maxBytes else {
                break
            }
            let first = hasMarker ? 1 : 0
            guard entries.count > first else { break }
            let entry = entries.remove(at: first)
            bytes -= entry.bytes
            evicted.append(entry)
        }
        guard let first = evicted.first, let last = evicted.last else { return }
        droppedEvents += UInt64(evicted.count)
        var loss = Loss(
            count: UInt64(evicted.count), fromMs: first.event.atMs, toMs: last.event.atMs)
        if entries.first?.loss != nil {
            let marker = entries.removeFirst()
            bytes -= marker.bytes
            if let held = marker.loss {
                loss.count += held.count
                loss.fromMs = min(loss.fromMs, held.fromMs)
            }
        }
        let event = Self.marker(for: loss, standingAt: last.event)
        let size = Self.size(of: event)
        entries.insert(Entry(event: event, bytes: size, loss: loss), at: 0)
        bytes += size
        // A marker larger than the byte bound alone cannot be shed: it is the loss record.
    }

    /// The loss marker: a `gap` event at the last dropped event's ring position and placement.
    private static func marker(for loss: Loss, standingAt last: HydrangeaTraceEvent)
        -> HydrangeaTraceEvent
    {
        HydrangeaTraceEvent(
            seq: last.seq, generation: 0, atMs: loss.toMs, sessionID: last.sessionID,
            attribution: HydrangeaTraceAttribution(
                turn: last.attribution.turn, step: last.attribution.step,
                host: last.attribution.host, environment: last.attribution.environment,
                source: .known(.ingest), coverage: .unknown),
            body: .gap(HydrangeaTraceGap(
                source: .known(.ingest), reason: .known(.deliverySink), count: loss.count,
                fromMs: loss.fromMs, toMs: loss.toMs)))
    }

    private static func size(of event: HydrangeaTraceEvent) -> Int {
        (try? event.encodedLine().count) ?? 512
    }
}
