import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace

/// Turns each owned session's journaled trace events into sealed segments on its `trace` chain
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.1, §3.4, §3.5). Only the owner produces.
///
/// **Sealing.** A segment is the §1.3 JSONL (header line, then the coalesced events), cut by the
/// chunker, sealed per shard, then a manifest (`stream: trace`, `payloadKind: traceSegment`,
/// `ownerGeneration` = the session's fence generation, `snapshotSeq` monotonic per generation,
/// `parentManifest` = the previous segment) and a head advance, announced through `onHeadAdvanced`
/// for the usual push. A seal happens on the first of:
/// - a step boundary (step start or completion, tool call or result), at most once per
///   `stepSealIntervalMs` per session; a boundary inside the interval seals when it elapses;
/// - the turn's end;
/// - `sealBytes` pending;
/// - `idleSealMs` with events pending;
/// - ``quiesce(sessionID:)`` (shutdown, a transfer's source lease, an owner change).
///
/// **The fence.** Before every seal the producer asks the session's current owner generation; if it
/// has moved past the producer's, the seal is refused and the events stay in the local journal: a
/// superseded owner's post-claim tail is kept, never merged (§3.5). The store's own §10 rule refuses
/// any head that does not raise `(generation, seq)`, so even a stale producer cannot regress one.
///
/// **Takeover.** Opening a session under a higher generation than the held head's continues that
/// chain: the first manifest names the held head as its parent, and the first event is
/// `gap(reason: ownerChange, fromMs:)` with the newest time the held chain covers.
///
/// **The cap.** Past `capBytes` sealed (or `maxManifests` manifests) the chain is rebased onto one
/// compaction manifest (`parentManifest` nil, the header's `compaction` saying what was folded).
/// If the compacted trace is still over the cap, a `gap(reason: truncated)` is appended and from
/// then on only never-dropped kinds are recorded. A chain holding a segment this build cannot
/// read is never compacted, so a newer writer's events are not dropped.
public actor HydrangeaTraceProducer {
    public struct Limits: Sendable, Equatable {
        public var sealBytes: Int
        public var idleSealMs: UInt64
        public var stepSealIntervalMs: UInt64
        /// `traceBytesPerSession`: sealed bytes before compaction.
        public var capBytes: UInt64
        public var maxManifests: Int
        public var journalSyncIntervalMs: UInt64

        public init(
            sealBytes: Int = 256 * 1024, idleSealMs: UInt64 = 5_000,
            stepSealIntervalMs: UInt64 = 1_000, capBytes: UInt64 = 64 * 1024 * 1024,
            maxManifests: Int = 256, journalSyncIntervalMs: UInt64 = 250
        ) {
            self.sealBytes = sealBytes
            self.idleSealMs = idleSealMs
            self.stepSealIntervalMs = stepSealIntervalMs
            self.capBytes = capBytes
            self.maxManifests = maxManifests
            self.journalSyncIntervalMs = journalSyncIntervalMs
        }
    }

    public enum ProducerError: Error, Equatable {
        /// The session's owner generation moved past this producer's: it may not seal.
        case superseded(current: UInt64, producer: UInt64)
        case keyMissing(UUID)
        case sessionNotOpen(SessionID)
        /// A seal is in flight for the session; retry.
        case busy(SessionID)
    }

    private struct Session {
        let project: HydrangeaManifest.ProjectRef
        let generation: UInt64
        let journal: HydrangeaTraceJournal
        var state: HydrangeaTraceJournal.State
        var nextSeq: UInt64
        var pending: [HydrangeaTraceEvent] = []
        var pendingBytes = 0
        var lastSealMs: UInt64 = 0
        var lastEventMs: UInt64 = 0
        var stepBoundaryPending = false
        var superseded = false
        var sealing = false
    }

    public let store: HydrangeaTraceStore
    private let durabilityStoreRoot: URL
    private let ownerDeviceID: String
    private let limits: Limits
    private let coalescer: HydrangeaTraceCoalescer
    private let keyProvider: HydrangeaShardStore.KeyProvider
    private let currentGeneration: @Sendable (SessionID) async -> UInt64?
    private let nowMs: @Sendable () -> UInt64
    private let onHeadAdvanced: @Sendable (HydrangeaHead) async -> Void
    private var sessions: [SessionID: Session] = [:]
    /// The newest error a background seal (``tick()``) hit, per session. Diagnostic only.
    public private(set) var lastSealError: [SessionID: String] = [:]

    public init(
        store: HydrangeaTraceStore, durabilityStoreRoot: URL, ownerDeviceID: String,
        limits: Limits = Limits(), coalescer: HydrangeaTraceCoalescer = HydrangeaTraceCoalescer(),
        keyProvider: @escaping HydrangeaShardStore.KeyProvider,
        currentGeneration: @escaping @Sendable (SessionID) async -> UInt64?,
        nowMs: @escaping @Sendable () -> UInt64 = {
            UInt64((Date().timeIntervalSince1970 * 1_000).rounded(.down))
        },
        onHeadAdvanced: @escaping @Sendable (HydrangeaHead) async -> Void = { _ in }
    ) {
        self.store = store
        self.durabilityStoreRoot = durabilityStoreRoot
        self.ownerDeviceID = ownerDeviceID
        self.limits = limits
        self.coalescer = coalescer
        self.keyProvider = keyProvider
        self.currentGeneration = currentGeneration
        self.nowMs = nowMs
        self.onHeadAdvanced = onHeadAdvanced
    }

    // MARK: Lifecycle

    /// Starts producing for a session this host owns under `generation`. Recovers the journal (and
    /// seals what it held), repairs a head advance a crash interrupted, and on a takeover records
    /// the `ownerChange` gap. Idempotent for a session already open under the same generation.
    ///
    /// `adopting` is the trace head a move carried (C3 N6): the source sealed it inside its lease, so
    /// when it is newer than any head held here the first manifest names it as its parent, without
    /// `ownerChange` (nothing after it is missing) and without the parent being held yet; it is
    /// fetched lazily. A head for another stream or session, or from this generation or a later one,
    /// is ignored.
    public func open(
        sessionID: SessionID, project: HydrangeaManifest.ProjectRef, generation: UInt64,
        adopting adopted: HydrangeaHead? = nil
    ) async throws {
        if let open = sessions[sessionID], open.generation == generation { return }
        let journal = try HydrangeaTraceJournal(
            durabilityStoreRoot: durabilityStoreRoot, sessionID: sessionID, generation: generation,
            syncIntervalMs: limits.journalSyncIntervalMs)
        var head = await store.head(projectUUID: project.uuid, sessionID: sessionID)
        if let head, head.ownerGeneration > generation {
            throw ProducerError.superseded(current: head.ownerGeneration, producer: generation)
        }

        var state: HydrangeaTraceJournal.State
        var ownerChangeFromMs: UInt64?
        /// Nothing of the session's earlier chain is held or was offered, though it has moved: the
        /// new chain opens with `gap(ownerChange)` and no start time (N6, a destination that did
        /// not get the source's head).
        var predecessorUnknown = false
        if let saved = journal.readState(), saved.generation == generation {
            state = saved
            // A crash between writing the state and advancing the head: the manifest is stored.
            if let id = saved.manifestID, head?.manifestID != id,
                let manifest = try? await store.shards.manifest(id: id, projectUUID: project.uuid),
                manifest.ownerGeneration == generation
            {
                let repaired = manifest.head(manifestID: id)
                if head.map({ (repaired.ownerGeneration, repaired.snapshotSeq) > ($0.ownerGeneration, $0.snapshotSeq) }) ?? true {
                    try await store.shards.advanceHead(repaired)
                    head = repaired
                    await onHeadAdvanced(repaired)
                }
            }
        } else if let head, head.ownerGeneration == generation {
            // Same owner, state lost: continue from the head itself. An imported segment's header
            // names generation 0 and row ids, never this generation's journal sequence, so it
            // proves nothing sealed: re-sealing duplicates rather than drops.
            let header = try? await header(of: head, project: project)
            state = .init(
                generation: generation,
                sealedThroughSeq: header?.generation == generation ? header?.lastSeq ?? 0 : 0,
                manifestID: head.manifestID, snapshotSeq: head.snapshotSeq,
                chainBytes: 0, chainManifests: 0, truncated: false)
            (state.chainBytes, state.chainManifests) = await chainSize(from: head.manifestID, project: project)
        } else {
            let handedOver = adopted.flatMap { carried -> HydrangeaHead? in
                guard carried.key == HydrangeaTraceStore.streamKey(
                    projectUUID: project.uuid, sessionID: sessionID),
                    carried.ownerGeneration < generation
                else { return nil }
                guard let head else { return carried }
                return (carried.ownerGeneration, carried.snapshotSeq)
                    >= (head.ownerGeneration, head.snapshotSeq) ? carried : nil
            }
            state = .init(
                generation: generation, sealedThroughSeq: 0,
                manifestID: (handedOver ?? head)?.manifestID,
                snapshotSeq: 0, chainBytes: 0, chainManifests: 0, truncated: false)
            if let handedOver {
                if head?.manifestID == handedOver.manifestID {
                    (state.chainBytes, state.chainManifests) = await chainSize(
                        from: handedOver.manifestID, project: project)
                } else {
                    // The parent is not held yet: count it as the chain's one known manifest.
                    state.chainManifests = 1
                }
            } else if let head {
                // Takeover: continue the held chain under the new generation.
                ownerChangeFromMs = (try? await header(of: head, project: project))?.throughMs ?? 0
                (state.chainBytes, state.chainManifests) = await chainSize(
                    from: head.manifestID, project: project)
            } else if generation > 1 {
                // The baseline owner generation is 1: a later one means the session has moved.
                predecessorUnknown = true
            }
            try journal.writeState(state)
        }

        let recovered = try journal.recover().filter {
            $0.generation == generation && $0.seq > state.sealedThroughSeq
        }
        var session = Session(
            project: project, generation: generation, journal: journal, state: state,
            nextSeq: max(state.sealedThroughSeq, recovered.last?.seq ?? 0) + 1)
        session.pending = recovered
        session.pendingBytes = try recovered.reduce(0) { $0 + (try $1.encodedLine().count) + 1 }
        session.lastEventMs = nowMs()
        sessions[sessionID] = session

        if predecessorUnknown {
            _ = try await record([gapEvent(
                sessionID: sessionID, reason: .ownerChange, fromMs: nil)], sessionID: sessionID)
        } else if let fromMs = ownerChangeFromMs {
            _ = try await record([gapEvent(
                sessionID: sessionID, reason: .ownerChange, fromMs: fromMs)], sessionID: sessionID)
        }
        if !recovered.isEmpty { _ = try await seal(sessionID) }
    }

    /// Seals what is pending and stops producing for the session.
    public func close(sessionID: SessionID) async throws {
        _ = try await quiesce(sessionID: sessionID)
        sessions[sessionID]?.journal.close(nowMs: nowMs())
        sessions[sessionID] = nil
    }

    // MARK: Recording

    /// Journals `events` under fresh `(generation, seq)` and seals if a trigger fired. The events'
    /// own `seq`/`generation` are ignored. Returns the events as recorded.
    @discardableResult
    public func record(
        _ events: [HydrangeaTraceEvent], sessionID: SessionID
    ) async throws -> [HydrangeaTraceEvent] {
        guard var session = sessions[sessionID] else { throw ProducerError.sessionNotOpen(sessionID) }
        let now = nowMs()
        let kept = session.state.truncated
            ? events.filter(HydrangeaTraceCoalescer.isNeverDropped) : events
        var recorded: [HydrangeaTraceEvent] = []
        recorded.reserveCapacity(kept.count)
        for event in kept {
            recorded.append(event.sequenced(seq: session.nextSeq, generation: session.generation))
            session.nextSeq += 1
        }
        session.pendingBytes += try session.journal.append(recorded, nowMs: now)
        session.pending += recorded
        if !recorded.isEmpty { session.lastEventMs = now }

        var sealNow = session.pendingBytes >= limits.sealBytes
        for event in recorded {
            guard case .agentStep(let step) = event.body else { continue }
            switch step.phase.known {
            case .turnEnded?:
                sealNow = true
            case .stepStarted?, .stepCompleted?, .toolCall?, .toolResult?:
                session.stepBoundaryPending = true
            default:
                break
            }
        }
        if session.stepBoundaryPending, now >= session.lastSealMs + limits.stepSealIntervalMs {
            sealNow = true
        }
        sessions[sessionID] = session
        if sealNow, !session.superseded { _ = try await seal(sessionID) }
        return recorded
    }

    /// Time-driven work: journal syncs, idle seals, and step-boundary seals the per-second
    /// coalescing deferred. Errors are kept in ``lastSealError``, never thrown.
    public func tick() async {
        let now = nowMs()
        for (sessionID, session) in sessions {
            session.journal.syncIfDue(nowMs: now)
            guard !session.pending.isEmpty, !session.superseded else { continue }
            let idle = now >= session.lastEventMs + limits.idleSealMs
            let stepDue = session.stepBoundaryPending
                && now >= session.lastSealMs + limits.stepSealIntervalMs
            guard idle || stepDue else { continue }
            do {
                _ = try await seal(sessionID)
                lastSealError[sessionID] = nil
            } catch {
                lastSealError[sessionID] = String(describing: error)
            }
        }
    }

    /// Seals whatever is pending now. Returns the new head, or nil when nothing was pending.
    @discardableResult
    public func quiesce(sessionID: SessionID) async throws -> HydrangeaHead? {
        guard sessions[sessionID] != nil else { throw ProducerError.sessionNotOpen(sessionID) }
        return try await seal(sessionID)
    }

    /// The events not yet sealed, for a live tail.
    public func pending(sessionID: SessionID) -> [HydrangeaTraceEvent] {
        sessions[sessionID]?.pending ?? []
    }

    /// The unsealed events with the seq they follow (`afterSeq`): pending is always the dense run
    /// of seqs after what this generation sealed, so a reader can join it to the chain.
    public func tail(sessionID: SessionID) -> HydrangeaTraceTail? {
        guard let session = sessions[sessionID] else { return nil }
        return HydrangeaTraceTail(
            sessionID: sessionID, generation: session.generation, events: session.pending,
            liveThroughMs: nowMs(),
            afterSeq: session.pending.first.map { $0.seq - 1 } ?? session.nextSeq - 1)
    }

    /// Whether the session's fence moved past this producer (its tail stays local).
    public func isSuperseded(sessionID: SessionID) -> Bool {
        sessions[sessionID]?.superseded ?? false
    }

    /// Seals already-sequenced events (the legacy import's: generation 0, `seq` = row id) as the
    /// chain's next segment, verbatim: no journal, no re-sequencing, no coalescing. The segment's
    /// header names generation 0 so it is never read as this generation's journal position. Fenced
    /// like every seal; throws ``ProducerError/busy(_:)`` while another seal is in flight.
    @discardableResult
    public func sealImported(
        _ events: [HydrangeaTraceEvent], sessionID: SessionID
    ) async throws -> HydrangeaHead? {
        guard let session = sessions[sessionID] else { throw ProducerError.sessionNotOpen(sessionID) }
        guard !session.sealing else { throw ProducerError.busy(sessionID) }
        guard !events.isEmpty else { return nil }
        sessions[sessionID]?.sealing = true
        defer { sessions[sessionID]?.sealing = false }

        if let current = await currentGeneration(sessionID), current > session.generation {
            sessions[sessionID]?.superseded = true
            throw ProducerError.superseded(current: current, producer: session.generation)
        }
        guard let key = keyProvider(session.project.uuid) else {
            throw ProducerError.keyMissing(session.project.uuid)
        }
        let segment = HydrangeaTraceSegment(
            header: .describing(events, sessionID: sessionID, generation: 0, producer: ownerDeviceID),
            events: events)
        let head = try await persist(
            segment, sessionID: sessionID, crypto: HydrangeaCrypto(projectKey: key),
            parent: sessions[sessionID]?.state.manifestID ?? session.state.manifestID,
            rebase: false, sealedThroughSeq: 0)
        await onHeadAdvanced(head)
        return head
    }

    /// The events of the session's sealed chain, oldest first: what a reader (the import's count
    /// check, a dual-read) sees. Stops at a manifest or shard this host does not hold.
    public func sealedEvents(
        sessionID: SessionID, project: HydrangeaManifest.ProjectRef
    ) async throws -> [HydrangeaTraceEvent] {
        guard let head = await store.head(projectUUID: project.uuid, sessionID: sessionID) else {
            return []
        }
        guard let key = keyProvider(project.uuid) else { throw ProducerError.keyMissing(project.uuid) }
        let crypto = HydrangeaCrypto(projectKey: key)
        var segments: [[HydrangeaTraceEvent]] = []
        var cursor: String? = head.manifestID
        while let id = cursor,
            let manifest = try await store.shards.manifest(id: id, projectUUID: project.uuid)
        {
            let payload = try await HydrangeaSegmentSealing.payload(
                of: manifest, crypto: crypto, store: store.shards)
            segments.append(try HydrangeaTraceSegment.decode(payload).events)
            cursor = manifest.parentManifest
        }
        return segments.reversed().flatMap { $0 }
    }

    /// The sessions open here, with their generations.
    public func openSessions() -> [SessionID: UInt64] {
        sessions.mapValues(\.generation)
    }

    // MARK: Sealing

    /// One seal per session at a time: the actor is reentrant across the store's awaits, so a
    /// trigger that fires while a seal is in flight leaves its events pending for the next one.
    /// Every read of the session after an await goes back to `sessions`, never a stale copy.
    private func seal(_ sessionID: SessionID) async throws -> HydrangeaHead? {
        guard let session = sessions[sessionID] else { throw ProducerError.sessionNotOpen(sessionID) }
        guard !session.sealing else { return nil }
        guard !session.pending.isEmpty else {
            sessions[sessionID]?.stepBoundaryPending = false
            return nil
        }
        sessions[sessionID]?.sealing = true
        defer { sessions[sessionID]?.sealing = false }

        if let current = await currentGeneration(sessionID), current > session.generation {
            sessions[sessionID]?.superseded = true
            throw ProducerError.superseded(current: current, producer: session.generation)
        }
        guard let key = keyProvider(session.project.uuid) else {
            throw ProducerError.keyMissing(session.project.uuid)
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        let sealing = session.pending
        let through = sealing.last!.seq
        let events = coalescer.coalesce(sealing)
        let segment = HydrangeaTraceSegment(
            header: .describing(
                events, sessionID: sessionID, generation: session.generation,
                producer: ownerDeviceID),
            events: events)
        let head = try await persist(
            segment, sessionID: sessionID, crypto: crypto, parent: session.state.manifestID,
            rebase: false, sealedThroughSeq: through)

        // Only what this seal covered leaves the journal; anything recorded meanwhile stays.
        guard var current = sessions[sessionID] else { return head }
        let remaining = current.pending.filter { $0.seq > through }
        try current.journal.reset(keeping: remaining)
        current.pending = remaining
        current.pendingBytes = try remaining.reduce(0) { $0 + (try $1.encodedLine().count) + 1 }
        current.lastSealMs = nowMs()
        current.stepBoundaryPending = false
        sessions[sessionID] = current
        await onHeadAdvanced(head)

        if current.state.chainBytes > limits.capBytes
            || current.state.chainManifests > limits.maxManifests,
            let rebased = try await compact(sessionID, crypto: crypto)
        {
            await onHeadAdvanced(rebased)
            if sessions[sessionID]?.state.truncated == true, !current.state.truncated {
                _ = try await record(
                    [gapEvent(sessionID: sessionID, reason: .truncated, fromMs: nil)],
                    sessionID: sessionID)
            }
            return rebased
        }
        return head
    }

    /// Stores `segment` as the chain's next manifest and advances the head. The state naming the
    /// manifest is written before the head moves, so ``open(sessionID:project:generation:)`` can
    /// finish an advance a crash interrupted.
    private func persist(
        _ segment: HydrangeaTraceSegment, sessionID: SessionID, crypto: HydrangeaCrypto,
        parent: String?, rebase: Bool, sealedThroughSeq: UInt64, truncated: Bool? = nil
    ) async throws -> HydrangeaHead {
        guard let session = sessions[sessionID] else { throw ProducerError.sessionNotOpen(sessionID) }
        let payload = try segment.encoded()
        let shards = try await HydrangeaSegmentSealing.storeShards(
            payload, projectUUID: session.project.uuid, crypto: crypto, store: store.shards)
        let manifest = HydrangeaManifest(
            project: session.project, stream: .trace, sessionID: sessionID.rawValue,
            ownerDeviceID: ownerDeviceID, ownerGeneration: session.generation,
            snapshotSeq: session.state.snapshotSeq + 1, parentManifest: parent,
            payloadKind: .traceSegment, shards: shards, createdAtMs: nowMs())
        let id = try await HydrangeaSegmentSealing.storeManifest(
            manifest, crypto: crypto, store: store.shards)
        let bytes = shards.reduce(UInt64(0)) { $0 + $1.byteCount }
        // `sealing` keeps any other seal out, so the chain position read above is still current.
        var state = sessions[sessionID]?.state ?? session.state
        state.manifestID = id
        state.snapshotSeq = manifest.snapshotSeq
        state.sealedThroughSeq = max(state.sealedThroughSeq, sealedThroughSeq)
        state.chainBytes = rebase ? bytes : state.chainBytes + bytes
        state.chainManifests = rebase ? 1 : state.chainManifests + 1
        if let truncated { state.truncated = truncated }
        try session.journal.writeState(state)
        let head = manifest.head(manifestID: id)
        try await store.shards.advanceHead(head)
        sessions[sessionID]?.state = state
        return head
    }

    /// Rebases the chain onto one compaction manifest (§3.4). Nil when the chain cannot be read
    /// whole (a missing manifest or shard, or a newer format), in which case it is left as is.
    private func compact(
        _ sessionID: SessionID, crypto: HydrangeaCrypto
    ) async throws -> HydrangeaHead? {
        guard let session = sessions[sessionID], let headID = session.state.manifestID else {
            return nil
        }
        var segments: [HydrangeaTraceSegment] = []
        var cursor: String? = headID
        while let id = cursor {
            guard let manifest = try? await store.shards.manifest(id: id, projectUUID: session.project.uuid),
                let payload = try? await HydrangeaSegmentSealing.payload(
                    of: manifest, crypto: crypto, store: store.shards),
                let segment = try? HydrangeaTraceSegment.decode(payload)
            else { return nil }
            segments.append(segment)
            cursor = manifest.parentManifest
        }
        let all = segments.reversed().flatMap(\.events)
        let compacted = coalescer.compact(coalescer.coalesce(all))
        var events = compacted.events
        var foldedEvents = compacted.foldedEvents
        var truncated = session.state.truncated
        if try Self.encodedSize(events) > limits.capBytes {
            // Still over: keep only what is never dropped. The `truncated` gap is recorded through
            // the ordinary path once this rebase lands, so it takes a journaled sequence number.
            let kept = events.filter(HydrangeaTraceCoalescer.isNeverDropped)
            foldedEvents += UInt64(events.count - kept.count)
            events = kept
            truncated = true
        }
        let segment = HydrangeaTraceSegment(
            header: .describing(
                events, sessionID: sessionID, generation: session.generation,
                producer: ownerDeviceID,
                compaction: .init(
                    foldedManifests: segments.count, foldedEvents: foldedEvents,
                    droppedPreviews: compacted.droppedPreviews, truncated: truncated)),
            events: events)
        return try await persist(
            segment, sessionID: sessionID, crypto: crypto, parent: nil, rebase: true,
            sealedThroughSeq: 0, truncated: truncated)
    }

    private static func encodedSize(_ events: [HydrangeaTraceEvent]) throws -> UInt64 {
        try events.reduce(UInt64(0)) { $0 + UInt64(try $1.encodedLine().count + 1) }
    }

    // MARK: Chain reading

    private func header(
        of head: HydrangeaHead, project: HydrangeaManifest.ProjectRef
    ) async throws -> HydrangeaTraceSegmentHeader? {
        guard let key = keyProvider(project.uuid),
            let manifest = try await store.shards.manifest(id: head.manifestID, projectUUID: project.uuid)
        else { return nil }
        let payload = try await HydrangeaSegmentSealing.payload(
            of: manifest, crypto: HydrangeaCrypto(projectKey: key), store: store.shards)
        return try HydrangeaTraceSegment.decode(payload).header
    }

    private func chainSize(
        from manifestID: String, project: HydrangeaManifest.ProjectRef
    ) async -> (UInt64, Int) {
        var bytes: UInt64 = 0
        var count = 0
        var cursor: String? = manifestID
        while let id = cursor,
            let manifest = try? await store.shards.manifest(id: id, projectUUID: project.uuid)
        {
            bytes += manifest.shards.reduce(UInt64(0)) { $0 + $1.byteCount }
            count += 1
            cursor = manifest.parentManifest
        }
        return (bytes, count)
    }

    private func gapEvent(
        sessionID: SessionID, reason: HydrangeaTraceGap.Reason, fromMs: UInt64?
    ) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: 0, generation: 0, atMs: nowMs(), sessionID: sessionID,
            attribution: HydrangeaTraceAttribution(
                turn: nil,
                step: HydrangeaTraceStepRef(index: nil, phase: .known(.unknown), basis: .known(.none)),
                host: ownerDeviceID, environment: HydrangeaTraceEnvironmentRef(.host, id: ownerDeviceID),
                source: .known(.ingest), coverage: .unknown),
            body: .gap(HydrangeaTraceGap(
                source: .known(.ingest), reason: .known(reason), fromMs: fromMs)))
    }
}
