import Foundation

/// The trace's closed major version (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §1.3). Segments,
/// query pages and live-tail frames carry it; events do not. Only a change that breaks an existing
/// field bumps it, and a reader refuses anything above ``current`` rather than guess.
public enum HydrangeaTraceFormat {
    public static let current = 1
}

public enum HydrangeaTraceFormatError: Error, Equatable {
    /// Written by a newer build; a query answers `gap(reason: newerFormat)` in its place.
    case newerFormat(Int)
    /// Not a segment: no header line, or a line that does not decode.
    case malformed(line: Int)
}

/// One `(turn, step)` pair, the key a step index and a summary are addressed by.
public struct HydrangeaTraceStepKey: Sendable, Hashable, Codable, Comparable {
    public let turn: Int
    public let index: Int

    public init(turn: Int, index: Int) {
        self.turn = turn
        self.index = index
    }

    public static func < (lhs: HydrangeaTraceStepKey, rhs: HydrangeaTraceStepKey) -> Bool {
        (lhs.turn, lhs.index) < (rhs.turn, rhs.index)
    }
}

/// Line 1 of every segment payload (§1.3).
public struct HydrangeaTraceSegmentHeader: Sendable, Hashable, Codable {
    /// What a compaction manifest folded (§3.4). Present only on a compaction rebase.
    public struct Compaction: Sendable, Hashable, Codable {
        /// Sealed manifests whose events this segment replaces.
        public let foldedManifests: Int
        /// Events the fold removed (merged into counts, or dropped after truncation).
        public let foldedEvents: UInt64
        /// Shell activity previews dropped.
        public let droppedPreviews: UInt64
        /// The trace was still over its cap after folding: only never-dropped kinds follow.
        public let truncated: Bool

        public init(
            foldedManifests: Int, foldedEvents: UInt64, droppedPreviews: UInt64, truncated: Bool
        ) {
            self.foldedManifests = foldedManifests
            self.foldedEvents = foldedEvents
            self.droppedPreviews = droppedPreviews
            self.truncated = truncated
        }
    }

    public struct TurnRange: Sendable, Hashable, Codable {
        public let first: Int
        public let last: Int

        public init(first: Int, last: Int) {
            self.first = first
            self.last = last
        }
    }

    public let traceFormat: Int
    public let sessionID: SessionID
    /// The owner generation that sealed this segment (the manifest's `ownerGeneration`).
    public let generation: UInt64
    public let firstSeq: UInt64
    public let lastSeq: UInt64
    /// The newest `atMs` among the segment's events.
    public let throughMs: UInt64
    /// Device ID of the producing host.
    public let producer: String
    public let turns: TurnRange?
    /// Every step any event in the segment is charged to, sorted.
    public let steps: [HydrangeaTraceStepKey]
    public let compaction: Compaction?

    public init(
        traceFormat: Int = HydrangeaTraceFormat.current, sessionID: SessionID, generation: UInt64,
        firstSeq: UInt64, lastSeq: UInt64, throughMs: UInt64, producer: String,
        turns: TurnRange?, steps: [HydrangeaTraceStepKey], compaction: Compaction? = nil
    ) {
        self.traceFormat = traceFormat
        self.sessionID = sessionID
        self.generation = generation
        self.firstSeq = firstSeq
        self.lastSeq = lastSeq
        self.throughMs = throughMs
        self.producer = producer
        self.turns = turns
        self.steps = steps
        self.compaction = compaction
    }

    private enum CodingKeys: String, CodingKey {
        case traceFormat, sessionID, generation, firstSeq, lastSeq, throughMs, producer, turns
        case steps, compaction
    }

    /// Refuses a newer `traceFormat` before reading anything else: a newer header's other fields
    /// may not mean what this build thinks they do.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        traceFormat = try c.decode(Int.self, forKey: .traceFormat)
        guard traceFormat <= HydrangeaTraceFormat.current else {
            throw HydrangeaTraceFormatError.newerFormat(traceFormat)
        }
        sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        generation = try c.decode(UInt64.self, forKey: .generation)
        firstSeq = try c.decode(UInt64.self, forKey: .firstSeq)
        lastSeq = try c.decode(UInt64.self, forKey: .lastSeq)
        throughMs = try c.decode(UInt64.self, forKey: .throughMs)
        producer = try c.decode(String.self, forKey: .producer)
        turns = try c.decodeIfPresent(TurnRange.self, forKey: .turns)
        steps = try c.decode([HydrangeaTraceStepKey].self, forKey: .steps)
        compaction = try c.decodeIfPresent(Compaction.self, forKey: .compaction)
    }

    /// The header describing `events`, which must be non-empty and in order.
    public static func describing(
        _ events: [HydrangeaTraceEvent], sessionID: SessionID, generation: UInt64,
        producer: String, compaction: Compaction? = nil
    ) -> HydrangeaTraceSegmentHeader {
        let turns = events.compactMap(\.attribution.turn)
        var steps = Set<HydrangeaTraceStepKey>()
        for event in events {
            guard let turn = event.attribution.turn else { continue }
            let step = event.attribution.step
            if let index = step.index { steps.insert(.init(turn: turn, index: index)) }
            for index in step.overlaps ?? [] { steps.insert(.init(turn: turn, index: index)) }
        }
        return HydrangeaTraceSegmentHeader(
            sessionID: sessionID, generation: generation,
            firstSeq: events.first?.seq ?? 0, lastSeq: events.last?.seq ?? 0,
            throughMs: events.map(\.atMs).max() ?? 0, producer: producer,
            turns: turns.min().map { TurnRange(first: $0, last: turns.max() ?? $0) },
            steps: steps.sorted(), compaction: compaction)
    }
}

/// A segment's plaintext: JSONL, the header on line 1 and one event per line after it.
public struct HydrangeaTraceSegment: Sendable, Hashable {
    public let header: HydrangeaTraceSegmentHeader
    public let events: [HydrangeaTraceEvent]

    public init(header: HydrangeaTraceSegmentHeader, events: [HydrangeaTraceEvent]) {
        self.header = header
        self.events = events
    }

    /// The JSONL bytes: every line `ProtocolJSON`, each terminated by `\n`.
    public func encoded() throws -> Data {
        var data = try ProtocolJSON.encode(header)
        data.append(0x0A)
        for event in events {
            data.append(try event.encodedLine())
            data.append(0x0A)
        }
        return data
    }

    /// Parses a segment. Throws ``HydrangeaTraceFormatError/newerFormat(_:)`` for a newer header.
    public static func decode(_ data: Data) throws -> HydrangeaTraceSegment {
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        guard let first = lines.first else { throw HydrangeaTraceFormatError.malformed(line: 1) }
        let header: HydrangeaTraceSegmentHeader
        do {
            header = try ProtocolJSON.decode(HydrangeaTraceSegmentHeader.self, from: Data(first))
        } catch let error as HydrangeaTraceFormatError {
            throw error
        } catch {
            throw HydrangeaTraceFormatError.malformed(line: 1)
        }
        var events: [HydrangeaTraceEvent] = []
        events.reserveCapacity(lines.count - 1)
        for (offset, line) in lines.dropFirst().enumerated() {
            do {
                events.append(try ProtocolJSON.decode(HydrangeaTraceEvent.self, from: Data(line)))
            } catch {
                throw HydrangeaTraceFormatError.malformed(line: offset + 2)
            }
        }
        return HydrangeaTraceSegment(header: header, events: events)
    }
}

/// The events since the last seal, for B5 to stream to a standby (§4.3). `liveThroughMs` says how
/// far the producer vouches it had delivered everything it received.
///
/// On the lane (B5 lane tail) a frame carries a delta: `afterSeq` says which of the producer's
/// `seq` in `generation` the events follow with nothing between, and `partial` that the producer
/// held more than fitted, so the next frame continues and nothing more is vouched for yet. Both
/// are additive: omitted when nil or false, so a tail without them encodes as before.
public struct HydrangeaTraceTail: Sendable, Hashable, Codable {
    public let traceFormat: Int
    public let sessionID: SessionID
    public let generation: UInt64
    public let events: [HydrangeaTraceEvent]
    public let liveThroughMs: UInt64
    /// The events continue the producer's sequence directly after this `seq` of `generation` (0:
    /// from the generation's start). Nil: unknown, so a reader cannot join it to what it holds.
    public let afterSeq: UInt64?
    /// The producer held events past these that did not fit: the next frame continues them.
    public let partial: Bool

    public init(
        traceFormat: Int = HydrangeaTraceFormat.current, sessionID: SessionID, generation: UInt64,
        events: [HydrangeaTraceEvent], liveThroughMs: UInt64, afterSeq: UInt64? = nil,
        partial: Bool = false
    ) {
        self.traceFormat = traceFormat
        self.sessionID = sessionID
        self.generation = generation
        self.events = events
        self.liveThroughMs = liveThroughMs
        self.afterSeq = afterSeq
        self.partial = partial
    }

    private enum CodingKeys: String, CodingKey {
        case traceFormat, sessionID, generation, events, liveThroughMs, afterSeq, partial
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        traceFormat = try c.decode(Int.self, forKey: .traceFormat)
        guard traceFormat <= HydrangeaTraceFormat.current else {
            throw HydrangeaTraceFormatError.newerFormat(traceFormat)
        }
        sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        generation = try c.decode(UInt64.self, forKey: .generation)
        events = try c.decode([HydrangeaTraceEvent].self, forKey: .events)
        liveThroughMs = try c.decode(UInt64.self, forKey: .liveThroughMs)
        afterSeq = try c.decodeIfPresent(UInt64.self, forKey: .afterSeq)
        partial = try c.decodeIfPresent(Bool.self, forKey: .partial) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(traceFormat, forKey: .traceFormat)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(generation, forKey: .generation)
        try c.encode(events, forKey: .events)
        try c.encode(liveThroughMs, forKey: .liveThroughMs)
        try c.encodeIfPresent(afterSeq, forKey: .afterSeq)
        if partial { try c.encode(true, forKey: .partial) }
    }
}
