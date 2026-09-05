import Foundation
import HydrangeaProtocol

/// One open transcript, keyed exactly like a row: duplicate raw session ids on two hosts are two
/// separate panes, never one merged transcript.
public struct HydrangeaSessionContentKey: Hashable, Sendable {
    public let hostID: HydrangeaProjectionHostID
    public let sessionID: SessionID

    public init(hostID: HydrangeaProjectionHostID, sessionID: SessionID) {
        self.hostID = hostID
        self.sessionID = sessionID
    }
}

public struct HydrangeaSessionContent: Sendable, Equatable {
    /// Ordered by `seq`, deduplicated. A duplicate delivery of a seq already held is ignored.
    public let events: [AgentEvent]
    /// Where a resumed subscription continues from.
    public let cursor: UInt64
    public let revertEpoch: UInt64
    /// Collapsed tool lines the owner already computed, keyed by tool-call id.
    public let toolSummaries: [String: String]
    /// True once authoritative initial history has been installed.
    public let historyReady: Bool
    /// Increments only on a real content change, so a consumer can cache on it.
    public let version: UInt64

    public init(
        events: [AgentEvent] = [],
        cursor: UInt64 = 0,
        revertEpoch: UInt64 = 0,
        toolSummaries: [String: String] = [:],
        historyReady: Bool = false,
        version: UInt64 = 0
    ) {
        self.events = events
        self.cursor = cursor
        self.revertEpoch = revertEpoch
        self.toolSummaries = toolSummaries
        self.historyReady = historyReady
        self.version = version
    }
}

public enum HydrangeaSessionContentChange: Sendable, Equatable {
    case updated(HydrangeaSessionContentKey, HydrangeaSessionContent)
    case cleared(HydrangeaSessionContentKey)
}

/// One published content change, stamped with the store's change sequence.
///
/// The sequence is **store-wide**, not per key: a subscriber's buffer is bounded, and what a
/// dropped element costs is knowing that *something* changed, not which key it was — a per-key
/// counter would leave a subscriber that lost an element for a key it has since closed unable to
/// tell a real gap from an irrelevant one. One counter answers "did I miss anything?" exactly.
///
/// It starts at 1 and increases by exactly one per published element, so a consumer that sees the
/// sequence advance by more than one lost elements to its buffer and must reconcile — see
/// `HydrangeaSessionContentStore.changes(bufferDepth:)`.
public struct HydrangeaSessionContentEvent: Sendable, Equatable {
    public let sequence: UInt64
    public let change: HydrangeaSessionContentChange

    public init(sequence: UInt64, change: HydrangeaSessionContentChange) {
        self.sequence = sequence
        self.change = change
    }
}

/// Counters proving cadence rather than timing it. The acceptance property — per-append work
/// proportional to the appended batch, never to transcript length — is a statement about how many
/// held events an append has to look at, which is exactly what these count. Asserting on them
/// keeps the test meaningful on a loaded machine, where wall time proves nothing.
public struct HydrangeaSessionContentMetrics: Sendable, Equatable {
    /// Held events examined while merging (the tail scan and any binary-search probes).
    public let heldEventsExamined: UInt64
    /// Events actually inserted into a transcript.
    public let eventsInserted: UInt64
    /// Out-of-order merges that could not take the append fast path.
    public let outOfOrderMerges: UInt64
    /// Content versions issued — one per real change.
    public let versionsIssued: UInt64

    public init(
        heldEventsExamined: UInt64 = 0,
        eventsInserted: UInt64 = 0,
        outOfOrderMerges: UInt64 = 0,
        versionsIssued: UInt64 = 0
    ) {
        self.heldEventsExamined = heldEventsExamined
        self.eventsInserted = eventsInserted
        self.outOfOrderMerges = outOfOrderMerges
        self.versionsIssued = versionsIssued
    }
}

/// The second generic input (§10.8.1): transcript events, cursor, revert epoch, tool summaries and
/// readiness for the sessions a viewer actually has open.
///
/// Three properties are load-bearing.
///
/// 1. **Incremental, never refolding.** An append merges by `seq` and touches nothing else. A
///    wholesale *row* replacement happens in the other actor and cannot invalidate content here,
///    so a list frame arriving under an open pane does no transcript work at all.
/// 2. **Bounded residency.** Content exists only for keys a viewer opened — `applySnapshot` is
///    what opens one, `close` clears one, and retiring a connection clears every key of that host.
///    This is not a mirror.
/// 3. **Origin-neutral.** Content seeded from a loopback leg and content arriving from a peer are
///    the same rows through the same methods; a consumer cannot tell which is which.
public actor HydrangeaSessionContentStore {
    /// The default per-subscriber buffer depth. Per-key deltas cannot be coalesced across keys the
    /// way whole-state replacements can, so the buffer has depth — but a bounded one, because the
    /// queue behind a stalled consumer would otherwise hold whole transcripts.
    public static let defaultBufferDepth = 64

    private nonisolated let subscribers =
        HydrangeaProjectionSubscribers<HydrangeaSessionContentEvent>()
    /// How many retired generations are remembered per host. Enough to refuse late work from a
    /// link that flapped several times in a row, bounded so a link that flaps forever does not
    /// grow this store. See `isRetired`.
    static let retiredConnectionMemory = 8

    private struct Entry {
        var events: [AgentEvent] = []
        var seqs: Set<UInt64> = []
        var cursor: UInt64 = 0
        var revertEpoch: UInt64 = 0
        var toolSummaries: [String: String] = [:]
        var historyReady = false
        var version: UInt64 = 0
        var connection: HydrangeaProjectionConnectionID

        var content: HydrangeaSessionContent {
            HydrangeaSessionContent(
                events: events,
                cursor: cursor,
                revertEpoch: revertEpoch,
                toolSummaries: toolSummaries,
                historyReady: historyReady,
                version: version)
        }
    }

    private var entries: [HydrangeaSessionContentKey: Entry] = [:]
    private var currentConnection: [HydrangeaProjectionHostID: HydrangeaProjectionConnectionID] =
        [:]
    /// Retired generations per host, oldest first, capped at `retiredConnectionMemory`. A set of
    /// every token ever retired only grows: a link that reconnects on a timer retires a generation
    /// per reconnect and nothing ever sheds them, so a long-lived viewer leaks in proportion to
    /// how badly its network behaves. Late work is only ever in flight from generations near the
    /// current one, so a short per-host history refuses everything the unbounded set did in
    /// practice while costing `hosts × 8` tokens instead of `hosts × reconnects`.
    private var retiredConnections: [HydrangeaProjectionHostID: [HydrangeaProjectionConnectionID]] =
        [:]
    private var metricsValue = HydrangeaSessionContentMetrics()
    /// Store-wide, gap-free, strictly increasing. Stamped onto every published element.
    private var changeSequence: UInt64 = 0

    public init() {}

    deinit { subscribers.finish() }

    /// Per-key content deltas, one independent stream per call.
    ///
    /// Every caller gets its own subscription with its own buffer: a stored single stream is
    /// consumed competitively, so a second pane would steal elements from the first.
    ///
    /// **The buffer is bounded, so this stream is lossy by design.** Each element carries a
    /// store-wide `sequence` that starts at 1 and increases by exactly one per published change.
    /// A consumer whose received sequence advances by more than one has lost elements to its
    /// buffer and **must reconcile rather than assume continuity**: call `snapshot()` for the
    /// full current content of every open key, or `openKeys()` plus `content(for:)` to reconcile
    /// selectively. Reconciliation is also what recovers a key that was cleared while the
    /// consumer was behind — a `.cleared` element can be the one that was dropped, and such a key
    /// is simply absent from `snapshot()`.
    ///
    /// The stream ends when the store is deinitialized; dropping it unregisters the subscription.
    public nonisolated func changes(
        bufferDepth: Int = HydrangeaSessionContentStore.defaultBufferDepth
    ) -> AsyncStream<HydrangeaSessionContentEvent> {
        subscribers.subscribe(bufferingPolicy: .bufferingNewest(bufferDepth))
    }

    // MARK: - Mutation

    /// Install authoritative initial history. This is what *opens* a key.
    ///
    /// Seeded history is kept: only events past the held cursor are merged in, so a pane that
    /// already had a mirrored transcript does not lose it to a tail-window snapshot.
    public func applySnapshot(
        _ snapshot: SessionSnapshot,
        for key: HydrangeaSessionContentKey,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard adopt(connection, for: key.hostID) else { return }
        var entry = entries[key] ?? Entry(connection: connection)
        entry.connection = connection
        let before = entry.content
        merge(snapshot.recentEvents, into: &entry)
        entry.cursor = max(entry.cursor, snapshot.cursor)
        if let epoch = snapshot.summary.revertEpoch { entry.revertEpoch = max(entry.revertEpoch, epoch) }
        for line in snapshot.toolSummaries { entry.toolSummaries[line.toolCallID] = line.line }
        entry.historyReady = true
        commit(key, entry, changedFrom: before)
    }

    /// Merge a streamed batch. Work is proportional to the batch, not to what is already held.
    public func appendEvents(
        _ events: [AgentEvent],
        for key: HydrangeaSessionContentKey,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard adopt(connection, for: key.hostID) else { return }
        // Bounded residency: a batch for a key nobody opened is dropped, not materialized.
        guard var entry = entries[key], entry.connection == connection else { return }
        let before = entry.content
        merge(events, into: &entry)
        commit(key, entry, changedFrom: before)
    }

    public func applyToolSummaries(
        _ summaries: [String: String],
        for key: HydrangeaSessionContentKey,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard adopt(connection, for: key.hostID) else { return }
        guard var entry = entries[key], entry.connection == connection else { return }
        let before = entry.content
        for (toolCallID, line) in summaries { entry.toolSummaries[toolCallID] = line }
        commit(key, entry, changedFrom: before)
    }

    /// Truncate to the new tip and record the epoch the owner is now on. Events at reused seqs
    /// under a later epoch would otherwise be silently deduplicated away.
    public func applyRevert(
        toEpoch epoch: UInt64,
        cursor: UInt64,
        for key: HydrangeaSessionContentKey,
        connection: HydrangeaProjectionConnectionID
    ) {
        guard adopt(connection, for: key.hostID) else { return }
        guard var entry = entries[key], entry.connection == connection else { return }
        let before = entry.content
        // Binary search for the new tip: a revert costs what it drops, not what it keeps.
        var low = 0
        var high = entry.events.count
        while low < high {
            let mid = (low + high) / 2
            if entry.events[mid].seq <= cursor { low = mid + 1 } else { high = mid }
        }
        if low < entry.events.count {
            for dropped in entry.events[low...] { entry.seqs.remove(dropped.seq) }
            entry.events.removeSubrange(low...)
        }
        entry.cursor = cursor
        entry.revertEpoch = epoch
        commit(key, entry, changedFrom: before)
    }

    /// The pane closed.
    public func close(_ key: HydrangeaSessionContentKey) {
        guard entries.removeValue(forKey: key) != nil else { return }
        publish(.cleared(key))
    }

    /// Retire a generation: every key of that host is cleared, and late work from it is refused
    /// from here on rather than resurrecting a closed transcript.
    public func disconnect(
        hostID: HydrangeaProjectionHostID,
        connection: HydrangeaProjectionConnectionID
    ) {
        retire(connection, for: hostID)
        if currentConnection[hostID] == connection { currentConnection[hostID] = nil }
        clearHost(hostID)
    }

    // MARK: - Reads

    public func content(for key: HydrangeaSessionContentKey) -> HydrangeaSessionContent? {
        entries[key]?.content
    }

    public func snapshot() -> [HydrangeaSessionContentKey: HydrangeaSessionContent] {
        entries.mapValues(\.content)
    }

    public func openKeys() -> [HydrangeaSessionContentKey] {
        entries.keys.sorted {
            if $0.hostID != $1.hostID { return $0.hostID < $1.hostID }
            return $0.sessionID.rawValue < $1.sessionID.rawValue
        }
    }

    public func metrics() -> HydrangeaSessionContentMetrics { metricsValue }

    /// How many retired generations are currently remembered, across every host. The bound is the
    /// point of the structure, so a test can assert on it; it is not part of the public surface.
    func retiredGenerationCount() -> Int {
        retiredConnections.values.reduce(0) { $0 + $1.count }
    }

    // MARK: - Internals

    /// Stamp and fan out one change. The sequence is bumped here and nowhere else, so it stays
    /// gap-free across every publishing path and a subscriber's gap means exactly "my buffer
    /// dropped something", never "the store skipped a number".
    private func publish(_ change: HydrangeaSessionContentChange) {
        changeSequence &+= 1
        subscribers.yield(
            HydrangeaSessionContentEvent(sequence: changeSequence, change: change))
    }

    /// Generation bookkeeping. The store is fed by the same adapter that drives the row store, so
    /// a token it has never seen for a host is a *newer* generation unless it was explicitly
    /// retired — in which case it is late work from a dead socket and is refused.
    private func adopt(
        _ connection: HydrangeaProjectionConnectionID, for hostID: HydrangeaProjectionHostID
    ) -> Bool {
        if isRetired(connection, for: hostID) { return false }
        guard let current = currentConnection[hostID] else {
            currentConnection[hostID] = connection
            return true
        }
        if current == connection { return true }
        retire(current, for: hostID)
        clearHost(hostID)
        currentConnection[hostID] = connection
        return true
    }

    private func isRetired(
        _ connection: HydrangeaProjectionConnectionID, for hostID: HydrangeaProjectionHostID
    ) -> Bool {
        retiredConnections[hostID]?.contains(connection) ?? false
    }

    /// Remember a retired generation, dropping the host's oldest once the history is full.
    private func retire(
        _ connection: HydrangeaProjectionConnectionID, for hostID: HydrangeaProjectionHostID
    ) {
        var history = retiredConnections[hostID] ?? []
        guard !history.contains(connection) else { return }
        history.append(connection)
        if history.count > Self.retiredConnectionMemory {
            history.removeFirst(history.count - Self.retiredConnectionMemory)
        }
        retiredConnections[hostID] = history
    }

    private func clearHost(_ hostID: HydrangeaProjectionHostID) {
        let doomed = entries.keys.filter { $0.hostID == hostID }
        for key in doomed {
            entries.removeValue(forKey: key)
            publish(.cleared(key))
        }
    }

    /// Merge by `seq`, deduplicating. The common case — a streamed batch strictly past the tip —
    /// costs one comparison against the tail and an append per event; only genuinely out-of-order
    /// arrivals pay a binary search, and even that never walks the transcript.
    private func merge(_ incoming: [AgentEvent], into entry: inout Entry) {
        guard !incoming.isEmpty else { return }
        var examined: UInt64 = 0
        var inserted: UInt64 = 0
        var outOfOrder: UInt64 = 0
        let ordered =
            incoming.enumerated().sorted {
                $0.element.seq == $1.element.seq
                    ? $0.offset < $1.offset : $0.element.seq < $1.element.seq
            }.map(\.element)

        for event in ordered {
            if let tail = entry.events.last {
                examined += 1
                if event.seq > tail.seq {
                    entry.events.append(event)
                    entry.seqs.insert(event.seq)
                    inserted += 1
                    continue
                }
            } else {
                entry.events.append(event)
                entry.seqs.insert(event.seq)
                inserted += 1
                continue
            }
            outOfOrder += 1
            guard !entry.seqs.contains(event.seq) else { continue }
            var low = 0
            var high = entry.events.count
            while low < high {
                let mid = (low + high) / 2
                examined += 1
                if entry.events[mid].seq < event.seq { low = mid + 1 } else { high = mid }
            }
            entry.events.insert(event, at: low)
            entry.seqs.insert(event.seq)
            inserted += 1
        }

        if let tip = entry.events.last?.seq { entry.cursor = max(entry.cursor, tip) }
        metricsValue = HydrangeaSessionContentMetrics(
            heldEventsExamined: metricsValue.heldEventsExamined &+ examined,
            eventsInserted: metricsValue.eventsInserted &+ inserted,
            outOfOrderMerges: metricsValue.outOfOrderMerges &+ outOfOrder,
            versionsIssued: metricsValue.versionsIssued)
    }

    private func commit(
        _ key: HydrangeaSessionContentKey, _ entry: Entry, changedFrom before: HydrangeaSessionContent
    ) {
        var entry = entry
        let candidate = HydrangeaSessionContent(
            events: entry.events,
            cursor: entry.cursor,
            revertEpoch: entry.revertEpoch,
            toolSummaries: entry.toolSummaries,
            historyReady: entry.historyReady,
            version: before.version)
        guard candidate != before || entries[key] == nil else {
            entries[key] = entry
            return
        }
        entry.version = before.version &+ 1
        entries[key] = entry
        metricsValue = HydrangeaSessionContentMetrics(
            heldEventsExamined: metricsValue.heldEventsExamined,
            eventsInserted: metricsValue.eventsInserted,
            outOfOrderMerges: metricsValue.outOfOrderMerges,
            versionsIssued: metricsValue.versionsIssued &+ 1)
        publish(.updated(key, entry.content))
    }
}
