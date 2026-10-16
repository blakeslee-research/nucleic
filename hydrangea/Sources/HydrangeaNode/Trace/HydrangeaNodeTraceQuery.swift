import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace

/// Why a trace read could not be answered.
public enum HydrangeaTraceQueryError: Error, Equatable, Sendable {
    /// This host holds the session's chain (or would) but not the project key that decrypts it.
    case keyMissing(UUID)
}

/// Everything a trace viewer needs to draw a session in one call (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md
/// §4.1): the step index, per-environment coverage, what the reader can vouch for, and the switch
/// that tells it whether the session's pre-trace rows are in the trace yet.
public struct HydrangeaTraceOverview: Sendable, Hashable {
    public let sessionID: SessionID
    public let steps: [HydrangeaTraceStepIndexEntry]
    public let coverage: [HydrangeaTraceEnvironmentCoverage]
    public let completeness: HydrangeaTraceCompleteness
    /// Events held for the session (sealed plus the open tail).
    public let eventCount: Int
    /// `gap` events among them.
    public let gapCount: Int
    /// Segments this build could not read (a newer `traceFormat`); each shows as a
    /// `gap(newerFormat)` event in its place.
    public let unreadableSegments: Int
    /// Whether the session's `nash_event` rows are imported and verified. While false a viewer
    /// reads the legacy table for history (§3.8 dual-read).
    public let legacyImportComplete: Bool
    /// Whether this host is producing the session's trace right now (its tail is live), as opposed
    /// to holding a sealed replica.
    public let live: Bool
}

extension HydrangeaNodeTrace {
    // MARK: Snapshot

    struct Snapshot: Sendable {
        var events: [HydrangeaTraceEvent]
        var completeness: HydrangeaTraceCompleteness
        var unreadableSegments: Int
        var live: Bool
    }

    /// The session's events in cursor order: its sealed chain (decoded once, cached) plus the open
    /// tail, with the completeness this host can vouch for. A host that is producing the session
    /// holds everything it received (`liveThrough`); a standby holding the owner's lane tail,
    /// joined to the chain, holds what the owner vouched for (`liveThrough(ownerClock)`, or
    /// `openTail` while the owner had more than it sent); any other replica holds what was sealed
    /// (`sealedThrough`), so an interrupted step on it reads as `unknown` (§4.3).
    func snapshot(sessionID: SessionID) async throws -> Snapshot {
        guard let projectUUID = await projectHolding(sessionID) else {
            return Snapshot(
                events: [], completeness: .sealedThrough(.init(generation: 0, seq: 0)),
                unreadableSegments: 0, live: false)
        }
        if !keyring.isInstalled, let keys = await dependencies.resolveKeys() { keyring.install(keys) }
        // Pending first, then the chain: a seal between the two moves events from the first into
        // the second (dropped below as duplicates), never into a hole.
        let producer = self.producer
        let pending = await producer?.pending(sessionID: sessionID) ?? []
        let live: Bool
        if let producer, await producer.openSessions()[sessionID] != nil {
            live = !(await producer.isSuperseded(sessionID: sessionID))
        } else {
            live = false
        }
        let chain: HydrangeaTraceChainReader.Chain
        do {
            chain = try await reader.read(sessionID: sessionID, projectUUID: projectUUID)
        } catch HydrangeaTraceChainReader.ReadError.keyMissing(let project) {
            throw HydrangeaTraceQueryError.keyMissing(project)
        }
        var events = chain.events
        if let lastSealed = chain.lastSealed {
            events += pending.filter { $0.cursor > lastSealed }
        } else {
            events += pending
        }
        // B5 lane tail: a session this host follows as a standby adds the owner's open tail,
        // and, once it is joined to the chain, vouches as far as the owner did. Read after the
        // chain, so what replicated in meanwhile is dropped from the tail, not held twice.
        let followed = followedTails.read(sessionID, lastSealed: chain.lastSealed)
        if let followed {
            let held = Set(events.map(\.cursor))
            events += followed.events.filter { !held.contains($0.cursor) }
        }
        events = HydrangeaTraceQueryEngine.ordered(events)
        let completeness: HydrangeaTraceCompleteness =
            live
            ? .liveThrough(ms: dependencies.nowMs())
            : followed?.completeness
                ?? .sealedThrough(chain.lastSealed ?? .init(generation: 0, seq: 0))
        return Snapshot(
            events: events, completeness: completeness,
            unreadableSegments: chain.unreadableSegments, live: live)
    }

    // MARK: Queries

    /// One page of the session's trace that satisfies `query` (see ``HydrangeaTraceQueryEngine``
    /// for each filter). Page by passing `nextCursor` back as `after`; the cursor is an event's
    /// `(generation, seq)`, so paging is stable across seals and new events.
    public func query(_ query: HydrangeaTraceQuery) async throws -> HydrangeaTracePage {
        let snapshot = try await snapshot(sessionID: query.sessionID)
        return HydrangeaTraceQueryEngine().page(snapshot.events, query: query)
    }

    /// The session's step index, oldest first; `turn` narrows it to one turn.
    public func steps(
        sessionID: SessionID, turn: Int? = nil
    ) async throws -> [HydrangeaTraceStepIndexEntry] {
        let entries = HydrangeaTraceSummarizer().stepIndex(try await snapshot(sessionID: sessionID).events)
        guard let turn else { return entries }
        return entries.filter { $0.turn == turn }
    }

    /// The events §4.3 charges to one step.
    public func stepSlice(
        sessionID: SessionID, turn: Int, step: Int
    ) async throws -> HydrangeaTraceStepSlice {
        HydrangeaTraceSummarizer().slice(
            try await snapshot(sessionID: sessionID).events, turn: turn, step: step)
    }

    /// What B7 reads about one step: tri-state evidence for network, writes outside the worktree,
    /// git-dir writes and credential reads, judged against this host's completeness.
    public func stepSummary(
        sessionID: SessionID, turn: Int, step: Int
    ) async throws -> HydrangeaTraceStepSummary {
        let snapshot = try await snapshot(sessionID: sessionID)
        return HydrangeaTraceSummarizer().summary(
            snapshot.events, turn: turn, step: step, completeness: snapshot.completeness)
    }

    /// Each environment's newest declared coverage and when it took effect.
    public func coverage(sessionID: SessionID) async throws -> [HydrangeaTraceEnvironmentCoverage] {
        HydrangeaTraceQueryEngine().coverage(try await snapshot(sessionID: sessionID).events)
    }

    /// The viewer's one-call picture of a session.
    public func overview(sessionID: SessionID) async throws -> HydrangeaTraceOverview {
        let snapshot = try await snapshot(sessionID: sessionID)
        let events = snapshot.events
        return HydrangeaTraceOverview(
            sessionID: sessionID,
            steps: HydrangeaTraceSummarizer().stepIndex(events),
            coverage: HydrangeaTraceQueryEngine().coverage(events),
            completeness: snapshot.completeness, eventCount: events.count,
            gapCount: events.filter { if case .gap = $0.body { true } else { false } }.count,
            unreadableSegments: snapshot.unreadableSegments,
            legacyImportComplete: await legacyImportComplete(sessionID: sessionID),
            live: snapshot.live)
    }

    // MARK: Live

    /// Events as this host records them, in batches, for a live viewer. Only a session this host
    /// is producing yields, or one it follows as a standby (the owner's lane tail, as it arrives);
    /// pair it with a `query` for the history before it (take the stream
    /// first, then query, and drop any event at or below the query's newest cursor). Buffers the
    /// newest 64 batches for a slow consumer; the stream ends when the consumer stops iterating.
    public func liveEvents(sessionID: SessionID) -> AsyncStream<[HydrangeaTraceEvent]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: [HydrangeaTraceEvent].self, bufferingPolicy: .bufferingNewest(64))
        subscribers[sessionID, default: [:]][id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(sessionID: sessionID, id: id) }
        }
        return stream
    }

    func publish(_ events: [HydrangeaTraceEvent], sessionID: SessionID) {
        guard !events.isEmpty, let live = subscribers[sessionID] else { return }
        for continuation in live.values { continuation.yield(events) }
    }

    private func removeSubscriber(sessionID: SessionID, id: UUID) {
        subscribers[sessionID]?[id] = nil
        if subscribers[sessionID]?.isEmpty == true { subscribers[sessionID] = nil }
    }
}
