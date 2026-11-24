import Foundation
import HydrangeaProtocol
import HydrangeaMesh

// Tenancy T4 (plan §7.2.5, part V-B): one follow per (host, session). A follow is the one shared `openRemoteSession`
// subscription for that key, fanned out to every reader through a bounded buffer. It ends:
// - `refused` when the host's list on the current connection stops holding its session (the Mac never says a
//   subscription ended, so the list is the signal);
// - `disconnected` on the stream's `.disconnected` (or its end), or when the snapshot shows the host gone or the client
//   generation replaced;
// - `reverted` on the stream's `.reverted`;
// - idle, `followIdle` after its last reader stopped asking (at once when `releaseHolder` drops its last reader, or when
//   the node's cap needs its slot and no holder counts on it); and when the view stops.
// An ended follow's buffer is dropped at once: nothing read before the end is served after it. Only an idle, refused,
// reverted or stopped follow is unsubscribed, and only by its own key (`closeRemoteSession(_:on:)`); a disconnected one
// has no subscription left to close. An ended follow stays in the table while its subscription is closed (or while it
// still opens); a reader arriving meanwhile waits for the close and opens a new follow, so it is never handed the end
// of a follow it did not read, and the close can never land on the new subscription.
//
// The buffer always holds one contiguous run of `seq`s, from `start` to `head`. The serving Mac withholds a guest's
// events while the guest's project keys are stale and never replays them, then keeps the subscription when the keys
// turn out unchanged; an event past `head + 1` therefore restarts the buffer at that event, and a reader positioned
// before it takes the gap fill (one `fetchTranscript`), or is told `missed`. A page never skips a `seq` silently.
//
// What counts toward the caps:
// - `maxFollows` (32 per node): every live follow (not ended), whoever reads it. When the cap is reached, the follow
//   nobody counts on (no call in progress, no parked reader, no follower, no gap fill in flight) that was asked least
//   recently is closed to make room; only when there is none is the caller told `busy`.
// - `maxFollowsPerHolder` (8 per holder): the live follows on which the holder has a `transcript` call in progress
//   (from admission to return, priming wait and gap fill included) or on which it is a follower: it made a call with a
//   `wait` (a long-poll, whether or not that call parked) since it last went idle (`followIdle` without asking) or was
//   released (`releaseHolder`). A one-shot read (no `wait`) stops counting when it returns; the follow lives on until
//   idle, so an immediate next read is cheap.

struct HydrangeaNodeViewFollowKey: Hashable, Sendable {
    let hostID: String
    let sessionID: SessionID
}

/// Why a follow stopped (V2 names it; readers see `end`).
enum HydrangeaNodeViewFollowStop: String {
    case idle, disconnected, refused, reverted, stopped

    var end: HydrangeaNodeViewEnd {
        switch self {
        case .refused: .refused
        case .reverted: .reverted
        case .idle, .disconnected, .stopped: .disconnected
        }
    }

    /// Whether the follow still has a subscription on the host to close.
    var unsubscribes: Bool { self != .disconnected }
}

/// One shared follow. Confined to the view actor.
final class HydrangeaNodeViewFollow {
    let key: HydrangeaNodeViewFollowKey
    let id = UUID()
    let openedAt: ContinuousClock.Instant
    /// Bumped on every buffer change, at the end, and once more when an ended follow left the table; readers park on it.
    let signal = HydrangeaNodeViewChangeFeed()
    /// The client generation the subscription was opened on (nil while it opens).
    var generationID: UInt64?
    /// `openRemoteSession` has not returned yet; an end meanwhile leaves the follow in the table for the opener to close.
    var opening = false
    var pump: Task<Void, Never>?
    /// The host's snapshot (or a first batch) has arrived.
    var primed = false
    /// Contiguous `seq`s from `start` to `head`, oldest first.
    var buffer: [HydrangeaNodeViewBufferedEvent] = []
    var bufferBytes = 0
    /// The highest `seq` the follow has seen.
    var head: UInt64 = 0
    /// The lowest `seq` the buffer serves contiguously (`head + 1` when empty).
    var start: UInt64 = 1
    /// Each reader (holder) and when it last asked; the follow closes when none is left.
    var readers: [HydrangeaNodeViewHolder: ContinuousClock.Instant] = [:]
    /// Readers parked right now; a parked reader is never idle.
    var parked: [HydrangeaNodeViewHolder: Int] = [:]
    /// `transcript` calls in progress per holder; they count toward the holder's cap and keep the follow open.
    var active: [HydrangeaNodeViewHolder: Int] = [:]
    /// Holders that made a long-poll call (one with a `wait`) on this follow since they last went idle or were released;
    /// they count toward `maxFollowsPerHolder` between their calls.
    var followers: Set<HydrangeaNodeViewHolder> = []
    /// The one gap fill in flight, and the `after` it fetches from.
    var fill: Task<HydrangeaNodeViewFetched, Never>?
    var fillAfter: UInt64 = 0
    /// The last finished gap fill, kept for the next page of a slow reader (history does not change under a live
    /// follow; a revert ends it). Dropped when a new fill starts, so a follow holds at most one fill's events.
    var lastFill: HydrangeaNodeViewFetched?
    var ended: HydrangeaNodeViewEnd?
    var served = 0
    /// Holes seen (events the host withheld and never replayed).
    var holes = 0

    init(key: HydrangeaNodeViewFollowKey, openedAt: ContinuousClock.Instant) {
        self.key = key
        self.openedAt = openedAt
    }

    var tag: String { "\(key.sessionID.rawValue.prefix(8)) on \(key.hostID.prefix(8))" }

    /// Whether `holder` counts toward its `maxFollowsPerHolder` share on this follow.
    func counts(_ holder: HydrangeaNodeViewHolder) -> Bool {
        (active[holder] ?? 0) > 0 || followers.contains(holder)
    }

    /// No holder counts on it, nobody is parked, and no gap fill is in flight: the node's cap may close it.
    var evictable: Bool {
        ended == nil && !opening && active.isEmpty && parked.isEmpty && followers.isEmpty && fill == nil
    }

    var lastAsked: ContinuousClock.Instant { readers.values.max() ?? openedAt }
}

/// What one gap fill read from the host, collected off the actor: events after `after` of the follow's session, oldest
/// first, at most `maxPageEvents` and `followBufferBytes` (the first event is always kept, so a fill advances).
struct HydrangeaNodeViewFetched: Sendable {
    enum Terminal: Sendable { case complete, unavailable, disconnected, limit, timedOut }
    var after: UInt64
    var events: [HydrangeaNodeViewBufferedEvent] = []
    var bytes = 0
    var terminal: Terminal = .timedOut

    init(after: UInt64) {
        self.after = after
    }

    /// For a reader that waited on this fill while it was in flight: it answers that reader when it reached past the
    /// reader's position, when the host said it holds nothing more (complete, unavailable), or when it failed with
    /// nothing at all (the reader gets the same `timedOut` or `missed` the starter got). A fill that stopped at its limit,
    /// or failed part way, before the reader's position does not: the reader fetches from its own position.
    func serves(_ readerAfter: UInt64) -> Bool {
        guard after <= readerAfter else { return false }
        if let last = events.last, last.event.seq > readerAfter { return true }
        switch terminal {
        case .complete, .unavailable: return true
        case .timedOut, .disconnected: return events.isEmpty
        case .limit: return false
        }
    }

    /// For a kept fill: it holds events past the reader's position.
    func holds(_ readerAfter: UInt64) -> Bool {
        guard after <= readerAfter, let last = events.last else { return false }
        return last.event.seq > readerAfter
    }
}

extension HydrangeaNodeView {
    /// How long a new follow waits for the host's first snapshot before a read is answered `timedOut`.
    static let primeWait: Duration = .seconds(5)

    // MARK: transcript

    /// `after: nil` reads the tail (at most `limit` events). Follows the session live while readers keep asking.
    package func transcript(
        _ id: SessionID, on hostID: String, after: UInt64?, limit: Int, maxBytes: Int, wait: Duration?,
        holder: HydrangeaNodeViewHolder, scope: HydrangeaNodeViewScope
    ) async throws(HydrangeaNodeViewError) -> HydrangeaNodeViewTranscriptPage {
        ensureWatcher()
        if stopped { throw .hostNotConnected(hostID) }
        // Nothing is opened before the session is in the host's list on the current connection, under this scope.
        let served = try await listedSession(id, on: hostID, scope: scope)
        let pageLimit = HydrangeaNodeViewPaging.clamp(limit, fallback: 1, cap: limits.maxPageEvents)
        let pageBytes = HydrangeaNodeViewPaging.clamp(maxBytes, fallback: 1, cap: limits.maxPageBytes)
        let key = HydrangeaNodeViewFollowKey(hostID: hostID, sessionID: id)
        let releaseFeed = enterHolderCall(holder)
        defer { leaveHolderCall(holder) }
        let releaseMark = releaseFeed.current
        let follow = try await joinFollow(key, holder: holder)
        defer { leaveFollowCall(follow, holder: holder) }
        // A call that asks to wait is a long-poll follower of this session, whether or not it ends up parking (its page
        // may hold events already); it keeps its slot between calls until idle or released. A call without a wait is
        // one-shot and stops counting when it returns.
        if let wait, wait > .zero, follow.ended == nil, releaseFeed.current == releaseMark {
            follow.followers.insert(holder)
        }

        func released() -> Bool { releaseFeed.current != releaseMark }
        func releasedPage() -> HydrangeaNodeViewTranscriptPage {
            HydrangeaNodeViewTranscriptPage(
                hostID: hostID, sessionID: id, events: [], next: after ?? follow.head, missed: false,
                ended: .disconnected)
        }

        if !follow.primed, follow.ended == nil {
            await park(
                follow, holder: holder, after: follow.signal.current, timeout: Self.primeWait, follower: false,
                releaseFeed: releaseFeed, releaseMark: releaseMark)
            if released() { return releasedPage() }
        }
        var page = try await read(
            follow, after: after, limit: pageLimit, maxBytes: pageBytes,
            servesTranscripts: served.peer.canSyncTranscripts)
        if page.events.isEmpty, page.ended == nil, let wait, wait > .zero, !stopped, !released() {
            // Taken right after an empty read returned, with no suspension between them, so no change is missed.
            let mark = follow.signal.current
            await park(
                follow, holder: holder, after: mark, timeout: min(wait, limits.maxWait), follower: true,
                releaseFeed: releaseFeed, releaseMark: releaseMark)
            if released() { return releasedPage() }
            page = try await read(
                follow, after: after ?? page.next, limit: pageLimit, maxBytes: pageBytes,
                servesTranscripts: served.peer.canSyncTranscripts)
        }
        if page.ended == nil {
            // Scope and the host's list are read again on the way out: a session that left either while this read
            // waited is not served.
            _ = try await listedSession(id, on: hostID, scope: scope)
        }
        if follow.ended == nil, !released() {
            follow.readers[holder] = clock.now
            follow.served += page.events.count
        }
        return page
    }

    /// Serves one page from the follow; fills a gap before the buffer's start with one shared fetch.
    private func read(
        _ follow: HydrangeaNodeViewFollow, after: UInt64?, limit: Int, maxBytes: Int, servesTranscripts: Bool
    ) async throws(HydrangeaNodeViewError) -> HydrangeaNodeViewTranscriptPage {
        let key = follow.key
        func page(_ events: [AgentEvent], next: UInt64, missed: Bool = false) -> HydrangeaNodeViewTranscriptPage {
            HydrangeaNodeViewTranscriptPage(
                hostID: key.hostID, sessionID: key.sessionID, events: events, next: next, missed: missed,
                ended: follow.ended)
        }
        if follow.ended != nil { return page([], next: after ?? follow.head) }
        guard follow.primed else {
            // The host's snapshot has not arrived within the priming wait: no tail can be named yet. Answering a cursor
            // of 0 would make the next read fetch the whole transcript from its start, so the caller retries instead.
            guard let after else {
                log("view: transcript for \(follow.tag): host's snapshot not received in time")
                throw .timedOut
            }
            return page([], next: after)
        }
        let hardCap = limits.maxPageBytes

        guard let after else {
            let tail = HydrangeaNodeViewPaging.takeTail(
                follow.buffer[...], limit: limit, maxBytes: maxBytes, hardCap: hardCap)
            return page(tail.events, next: tail.events.last?.seq ?? follow.head, missed: tail.skipped)
        }
        if after >= follow.head { return page([], next: after) }
        if after &+ 1 >= follow.start {
            let slice = follow.buffer.drop { $0.event.seq <= after }
            let taken = HydrangeaNodeViewPaging.takeEvents(slice, limit: limit, maxBytes: maxBytes, hardCap: hardCap)
            return page(taken.events, next: taken.last ?? after, missed: taken.skipped)
        }

        // A gap: the reader is older than the buffer's start (evicted, or a hole the host left).
        let tag = follow.tag
        guard servesTranscripts else {
            log("view: transcript gap for \(tag): host does not serve transcripts")
            throw .unsupported(key.hostID)
        }
        let fetched = await gapFill(follow, after: after)
        if follow.ended != nil { return page([], next: after) }
        if fetched.terminal == .timedOut, fetched.events.isEmpty { throw .timedOut }
        let wanted = fetched.events.drop { $0.event.seq <= after }
        guard let first = wanted.first else {
            // The host holds nothing past `after` (unavailable, or nothing returned): serve the buffer from its start.
            log("view: transcript gap for \(tag): \(follow.start &- after &- 1) missed (host holds no older events)")
            let taken = HydrangeaNodeViewPaging.takeEvents(
                follow.buffer[...], limit: limit, maxBytes: maxBytes, hardCap: hardCap)
            return page(taken.events, next: taken.last ?? after, missed: true)
        }
        let taken = HydrangeaNodeViewPaging.takeEvents(wanted, limit: limit, maxBytes: maxBytes, hardCap: hardCap)
        log("view: transcript gap for \(tag): refilled \(taken.events.count) event(s) by fetch")
        let missed = first.event.seq > after &+ 1 || taken.skipped
        return page(taken.events, next: taken.last ?? after, missed: missed)
    }

    /// The gap fill for a reader at `after`: the kept fill when it holds events past `after`; else the fill in flight
    /// when it starts at or before `after` (shared, so readers needing the same gap cause one fetch); else, once no
    /// fill is in flight, a new one from `after`. At most one fill per follow is in flight at any time.
    private func gapFill(_ follow: HydrangeaNodeViewFollow, after: UInt64) async -> HydrangeaNodeViewFetched {
        while follow.ended == nil, !stopped {
            if let kept = follow.lastFill, kept.holds(after) { return kept }
            if let inFlight = follow.fill {
                let shares = follow.fillAfter <= after
                if shares { gapFillJoins += 1 }
                // The fill's task records its result on the follow (`fillFinished`) before it returns, so the loop
                // sees it on the next turn.
                let result = await inFlight.value
                if shares, result.serves(after) { return result }
                continue
            }
            follow.lastFill = nil
            follow.fillAfter = after
            let key = follow.key
            let followID = follow.id
            let generationID = follow.generationID
            let node = self.node
            let timeout = limits.diffTimeout
            let maxEvents = max(1, limits.maxPageEvents)
            let maxBytes = max(1, limits.followBufferBytes)
            let task = Task.detached { [weak self] () -> HydrangeaNodeViewFetched in
                let fetched = await Self.fetchGap(
                    node: node, key: key, after: after, generationID: generationID, timeout: timeout,
                    maxEvents: maxEvents, maxBytes: maxBytes)
                await self?.fillFinished(key, followID: followID, fetched)
                return fetched
            }
            follow.fill = task
            return await task.value
        }
        var none = HydrangeaNodeViewFetched(after: after)
        none.terminal = .disconnected
        return none
    }

    /// Records a finished fill: no fill is in flight any more, and a usable result is kept for the next page.
    func fillFinished(_ key: HydrangeaNodeViewFollowKey, followID: UUID, _ fetched: HydrangeaNodeViewFetched) {
        guard let follow = follows[key], follow.id == followID else { return }
        follow.fill = nil
        guard follow.ended == nil else { return }
        switch fetched.terminal {
        case .complete, .limit, .unavailable: follow.lastFill = fetched
        case .disconnected, .timedOut: break
        }
    }

    /// One `fetchTranscript` after `after`, collected off the actor within `timeout` (the request and the stream both):
    /// at most `maxEvents` events and `maxBytes` of counted JSON. The stream is dropped once either limit is reached.
    private static func fetchGap(
        node: HydrangeaNode, key: HydrangeaNodeViewFollowKey, after: UInt64, generationID: UInt64?, timeout: Duration,
        maxEvents: Int, maxBytes: Int
    ) async -> HydrangeaNodeViewFetched {
        await withTaskGroup(of: HydrangeaNodeViewFetched?.self) { group in
            group.addTask {
                let stream = await node.viewFetchTranscript(
                    key.sessionID, afterSeq: after, from: key.hostID, generationID: generationID)
                let encoder = JSONEncoder()
                var fetched = HydrangeaNodeViewFetched(after: after)
                for await update in stream {
                    switch update {
                    case .chunk(let chunk):
                        let ordered = chunk.events
                            .filter { $0.sessionID == key.sessionID }
                            .sorted { $0.seq < $1.seq }
                        for event in ordered where event.seq > (fetched.events.last?.event.seq ?? after) {
                            let bytes = HydrangeaNodeViewPaging.size(of: event, encoder: encoder)
                            if !fetched.events.isEmpty,
                               fetched.events.count >= maxEvents || fetched.bytes + bytes > maxBytes {
                                fetched.terminal = .limit
                                return fetched
                            }
                            fetched.events.append(HydrangeaNodeViewBufferedEvent(event: event, bytes: bytes))
                            fetched.bytes += bytes
                        }
                        if fetched.events.count >= maxEvents || fetched.bytes >= maxBytes {
                            fetched.terminal = .limit
                            return fetched
                        }
                    case .complete:
                        fetched.terminal = .complete
                        return fetched
                    case .unavailable:
                        fetched.terminal = .unavailable
                        return fetched
                    case .disconnected:
                        fetched.terminal = .disconnected
                        return fetched
                    }
                }
                fetched.terminal = .disconnected
                return fetched
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? HydrangeaNodeViewFetched(after: after)
        }
    }

    // MARK: holders

    /// Drops every reader `holder` has on every follow at once, so its share of the per-holder and per-node caps is free;
    /// a follow left with no reader is closed now (idle) rather than at the next sweep, and a parked read of that holder
    /// ends as `disconnected`. The daemon calls it when a local program's last connection closes. A later call by the
    /// same holder starts afresh.
    package func releaseHolder(_ holder: HydrangeaNodeViewHolder) async {
        holderCalls[holder]?.released.bump()
        var emptied: [HydrangeaNodeViewFollowKey] = []
        for (key, follow) in follows where follow.ended == nil {
            let hadReader = follow.readers.removeValue(forKey: holder) != nil
            let wasFollower = follow.followers.remove(holder) != nil
            guard hadReader || wasFollower || follow.active[holder] != nil else { continue }
            let othersParked = follow.parked.keys.contains { $0 != holder }
            let othersActive = follow.active.keys.contains { $0 != holder }
            if follow.readers.isEmpty, !othersParked, !othersActive, !follow.opening {
                emptied.append(key)
            }
        }
        if !emptied.isEmpty || holderCalls[holder] != nil {
            log("view: released holder \(holder.id): \(emptied.count) follow(s) left without a reader")
        }
        for key in emptied {
            await endFollow(key, .idle)
        }
    }

    private func enterHolderCall(_ holder: HydrangeaNodeViewHolder) -> HydrangeaNodeViewChangeFeed {
        var calls = holderCalls[holder] ?? HydrangeaNodeViewHolderCalls()
        calls.calls += 1
        holderCalls[holder] = calls
        return calls.released
    }

    private func leaveHolderCall(_ holder: HydrangeaNodeViewHolder) {
        guard var calls = holderCalls[holder] else { return }
        calls.calls -= 1
        holderCalls[holder] = calls.calls > 0 ? calls : nil
    }

    private func leaveFollowCall(_ follow: HydrangeaNodeViewFollow, holder: HydrangeaNodeViewHolder) {
        let remaining = (follow.active[holder] ?? 1) - 1
        follow.active[holder] = remaining > 0 ? remaining : nil
    }

    // MARK: follows

    /// The live follow for `key` with a call of `holder` registered on it (`active`, undone by the caller), opened when
    /// there is none. A follow that is ending is waited out and replaced. `busy` past either cap.
    private func joinFollow(
        _ key: HydrangeaNodeViewFollowKey, holder: HydrangeaNodeViewHolder
    ) async throws(HydrangeaNodeViewError) -> HydrangeaNodeViewFollow {
        while true {
            if stopped { throw .hostNotConnected(key.hostID) }
            if let existing = follows[key] {
                if existing.ended != nil {
                    // Closing (idle, refused, reverted) or ended while it opened: whatever ended it was about that
                    // follow; this caller passed the list pre-check just now. Wait for the close, then open anew.
                    try await waitForClose(existing)
                    continue
                }
                if !existing.counts(holder) { try admitHolder(holder) }
                existing.active[holder, default: 0] += 1
                existing.readers[holder] = clock.now
                return existing
            }
            let open = follows.values.filter { $0.ended == nil }.count
            if open >= limits.maxFollows {
                guard let victim = follows.values.filter(\.evictable).min(by: { $0.lastAsked < $1.lastAsked }) else {
                    logBusy("node", "view: busy: \(open) follows open (cap \(limits.maxFollows))")
                    throw .busy
                }
                log("view: closing \(victim.tag) to make room: no holder counts on it")
                await endFollow(victim.key, .idle)
                continue
            }
            try admitHolder(holder)
            break
        }
        let follow = HydrangeaNodeViewFollow(key: key, openedAt: clock.now)
        follow.readers[holder] = clock.now
        follow.active[holder] = 1
        follow.opening = true
        follows[key] = follow

        let openResult = await node.viewOpenRemoteSession(key.sessionID, on: key.hostID, sinceSeq: nil)
        follow.opening = false
        guard let opened = openResult else {
            follow.active[holder] = nil
            follow.ended = follow.ended ?? .disconnected
            leaveTable(follow)
            throw .hostNotConnected(key.hostID)
        }
        guard follow.ended == nil, follows[key] === follow, !stopped else {
            // Ended (or the view stopped) while it opened: the subscription just made is closed again by its key, and
            // only then does the follow leave the table, so no new follow of the key can open under this close.
            follow.ended = follow.ended ?? .disconnected
            await node.viewCloseRemoteSession(key.sessionID, on: key.hostID, generationID: opened.generationID)
            leaveTable(follow)
            return follow
        }
        follow.generationID = opened.generationID
        let followID = follow.id
        let updates = opened.updates
        follow.pump = Task.detached { [weak self] in
            for await update in updates {
                guard let view = self else { return }
                await view.followReceived(key, followID: followID, update)
            }
            await self?.followStreamFinished(key, followID: followID)
        }
        log("view: following \(follow.tag) (readers \(follow.readers.count), holders \(holderCount()))")
        return follow
    }

    /// Waits until the ended `follow` has left the table (its close done), at most `limits.diffTimeout`; past that the
    /// caller is told `timedOut` and retries, rather than opening a subscription the pending close could end.
    private func waitForClose(_ follow: HydrangeaNodeViewFollow) async throws(HydrangeaNodeViewError) {
        waitingForClose += 1
        defer { waitingForClose -= 1 }
        let deadline = clock.now.advanced(by: limits.diffTimeout)
        while follows[follow.key] === follow {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else {
                log("view: \(follow.tag) still closing after \(Self.format(limits.diffTimeout))")
                throw .timedOut
            }
            // Taken with no suspension since the check above; `leaveTable` bumps after the follow left the table.
            let mark = follow.signal.current
            _ = await follow.signal.wait(after: mark, timeout: remaining)
        }
    }

    /// Takes an ended follow out of the table and wakes whoever waits for its close.
    private func leaveTable(_ follow: HydrangeaNodeViewFollow) {
        if follows[follow.key] === follow { follows[follow.key] = nil }
        follow.signal.bump()
    }

    private func admitHolder(_ holder: HydrangeaNodeViewHolder) throws(HydrangeaNodeViewError) {
        let held = follows.values.filter { $0.ended == nil && $0.counts(holder) }.count
        guard held < limits.maxFollowsPerHolder else {
            logBusy(
                "holder/\(holder.id)",
                "view: busy: holder \(holder.id) holds \(held) follows (cap \(limits.maxFollowsPerHolder))")
            throw .busy
        }
    }

    /// Distinct holders reading any live follow.
    private func holderCount() -> Int {
        Set(follows.values.filter { $0.ended == nil }.flatMap { $0.readers.keys }).count
    }

    /// Parks a reader on the follow until it changes, the view stops, the holder is released, or `timeout` passes. A
    /// `follower` park (a long-poll, not the priming wait) makes the holder count toward its cap until it goes idle.
    private func park(
        _ follow: HydrangeaNodeViewFollow, holder: HydrangeaNodeViewHolder, after: UInt64, timeout: Duration,
        follower: Bool, releaseFeed: HydrangeaNodeViewChangeFeed, releaseMark: UInt64
    ) async {
        follow.parked[holder, default: 0] += 1
        if follower, follow.ended == nil { follow.followers.insert(holder) }
        let signal = follow.signal
        let wake = self.wake
        let wakeAfter = wake.current
        // `stop()` sets `stopped` before it bumps `wake`: re-checked after the capture, a stop is either seen here or
        // bumps past `wakeAfter`, whatever suspension came between the caller's own check and this capture.
        if !stopped {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { _ = await signal.wait(after: after, timeout: timeout) }
                group.addTask { _ = await wake.wait(after: wakeAfter, timeout: timeout) }
                group.addTask { _ = await releaseFeed.wait(after: releaseMark, timeout: timeout) }
                _ = await group.next()
                group.cancelAll()
            }
        }
        let remaining = (follow.parked[holder] ?? 1) - 1
        follow.parked[holder] = remaining > 0 ? remaining : nil
        if follow.ended == nil, releaseFeed.current == releaseMark { follow.readers[holder] = clock.now }
    }

    func followReceived(
        _ key: HydrangeaNodeViewFollowKey, followID: UUID, _ update: PeerClient.RemoteSessionUpdate
    ) async {
        guard let follow = follows[key], follow.id == followID, follow.ended == nil else { return }
        switch update {
        case .snapshot(let snapshot):
            follow.buffer = []
            follow.bufferBytes = 0
            follow.head = 0
            append(snapshot.recentEvents, to: follow)
            if snapshot.cursor > follow.head {
                // The snapshot names events past the ones it carries: the buffer cannot serve up to the cursor
                // contiguously, so it starts empty past it and an older reader takes the gap fill.
                follow.buffer = []
                follow.bufferBytes = 0
                follow.head = snapshot.cursor
            }
            follow.primed = true
            evict(follow)
            follow.signal.bump()
        case .events(let events):
            follow.primed = true
            append(events, to: follow)
            evict(follow)
            follow.signal.bump()
        case .reverted:
            await endFollow(key, .reverted)
        case .disconnected:
            await endFollow(key, .disconnected)
        case .approvalRequested, .approvalResolved, .toolSummaries:
            break
        }
    }

    /// The stream finished without saying why (the client stopped, or the key was opened again elsewhere).
    func followStreamFinished(_ key: HydrangeaNodeViewFollowKey, followID: UUID) async {
        guard let follow = follows[key], follow.id == followID, follow.ended == nil else { return }
        await endFollow(key, .disconnected)
    }

    /// Appends the follow's events past `head`, keeping the buffer one contiguous run. The batch is first cut to the
    /// newest events that fit `followBufferEvents` and `followBufferBytes` on their own (so neither a large snapshot nor
    /// a large batch is ever held whole in the buffer); when that cut drops events, the buffer restarts at the first
    /// one kept. An event past `head + 1` is a hole: the buffer restarts at it, so no reader is served across it.
    private func append(_ events: [AgentEvent], to follow: HydrangeaNodeViewFollow) {
        let fresh = follow.head == 0 && follow.buffer.isEmpty
        var incoming: [AgentEvent] = []
        for event in events.sorted(by: { $0.seq < $1.seq }) where event.sessionID == follow.key.sessionID {
            if let last = incoming.last {
                guard event.seq > last.seq else { continue }
            } else {
                // Only events past what the follow has seen; on a fresh buffer (head 0) every event counts.
                guard event.seq > follow.head || fresh else { continue }
                if let last = follow.buffer.last, event.seq <= last.event.seq { continue }
            }
            incoming.append(event)
        }
        guard let newest = incoming.last else { return }

        var kept: [HydrangeaNodeViewBufferedEvent] = []
        var keptBytes = 0
        for event in incoming.reversed() {
            let bytes = HydrangeaNodeViewPaging.size(of: event, encoder: encoder)
            if kept.count >= limits.followBufferEvents || keptBytes + bytes > limits.followBufferBytes { break }
            kept.append(HydrangeaNodeViewBufferedEvent(event: event, bytes: bytes))
            keptBytes += bytes
        }
        kept.reverse()

        var previous: UInt64? = fresh ? nil : follow.head
        if kept.count < incoming.count {
            // Older events of the batch did not fit: what the buffer held is older still, so it is evicted with them.
            follow.buffer.removeAll(keepingCapacity: true)
            follow.bufferBytes = 0
            previous = nil
        }
        for entry in kept {
            if let previous, entry.event.seq > previous &+ 1 {
                follow.holes += 1
                log("view: transcript hole for \(follow.tag): \(entry.event.seq &- previous &- 1) event(s) never "
                    + "sent; buffer restarted at \(entry.event.seq)")
                follow.buffer.removeAll(keepingCapacity: true)
                follow.bufferBytes = 0
            }
            follow.buffer.append(entry)
            follow.bufferBytes += entry.bytes
            previous = entry.event.seq
        }
        follow.head = max(follow.head, newest.seq)
    }

    /// Keeps the buffer within `followBufferEvents` and `followBufferBytes`, dropping the oldest first, and names its
    /// start. A reader older than the start is filled by one fetch (or told `missed`, or `unsupported`).
    private func evict(_ follow: HydrangeaNodeViewFollow) {
        var drop = 0
        var bytes = follow.bufferBytes
        while drop < follow.buffer.count,
              follow.buffer.count - drop > limits.followBufferEvents || bytes > limits.followBufferBytes {
            bytes -= follow.buffer[drop].bytes
            drop += 1
        }
        if drop > 0 {
            follow.buffer.removeFirst(drop)
            follow.bufferBytes = bytes
        }
        follow.start = follow.buffer.first?.event.seq ?? follow.head &+ 1
    }

    /// Ends one follow: readers see `stop.end` at once and the buffer is dropped. The follow stays in the table while
    /// its subscription is closed (and, when it still opens, until its opener closed it), so a reader arriving
    /// meanwhile waits for the close rather than opening the same key again under it.
    func endFollow(_ key: HydrangeaNodeViewFollowKey, _ stop: HydrangeaNodeViewFollowStop) async {
        guard let follow = follows[key], follow.ended == nil else { return }
        follow.ended = stop.end
        follow.buffer = []
        follow.bufferBytes = 0
        follow.lastFill = nil
        follow.fill?.cancel()
        follow.pump?.cancel()
        follow.pump = nil
        follow.signal.bump()
        let duration = follow.openedAt.duration(to: clock.now)
        log("view: stopped following \(follow.tag): \(stop.rawValue) after \(Self.format(duration)), "
            + "\(follow.served) events served")
        if follow.opening { return }
        if stop.unsubscribes, let generationID = follow.generationID {
            await node.viewCloseRemoteSession(key.sessionID, on: key.hostID, generationID: generationID)
        }
        leaveTable(follow)
    }

    static func format(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
        return seconds < 10 ? "\((seconds * 10).rounded() / 10) s" : "\(Int(seconds.rounded())) s"
    }

    // MARK: the watcher

    /// Starts the task that ends follows from the snapshot (list, connection, generation), closes idle follows and
    /// writes V3. It wakes on every change of the node's feed and at least every quarter of `followIdle` (5 s at most).
    func ensureWatcher() {
        guard watcher == nil, !stopped else { return }
        let feed = node.viewChanges
        let quarter = limits.followIdle / 4
        let interval = max(.milliseconds(10), min(quarter, .seconds(5)))
        watcher = Task.detached { [weak self] in
            while !Task.isCancelled {
                let before = feed.current
                guard let keepGoing = await self?.watcherTick(), keepGoing else { return }
                _ = await feed.wait(after: before, timeout: interval)
            }
        }
    }

    func watcherTick() async -> Bool {
        guard !stopped else { return false }
        let snapshot = await node.viewPeerSnapshot()
        observeConnections(snapshot)
        var peers: [String: MeshPeer] = [:]
        for peer in snapshot?.peers ?? [] where peers[peer.deviceID] == nil { peers[peer.deviceID] = peer }

        // V3, and the per-connection V4 marks, from what each host showed on its last connection. Before the
        // follows below, so the follows a disconnect ends are counted in its V3 line.
        let known = Set(connectionMarks.keys).union(peers.keys)
        for deviceID in known {
            var marks = connectionMarks[deviceID] ?? HydrangeaNodeViewConnectionMarks()
            if let peer = peers[deviceID], peer.connected {
                marks.connected = true
                if peer.sessionListReceived { marks.sessions = peer.sessions.count }
                connectionMarks[deviceID] = marks
                continue
            }
            if marks.connected {
                let dropped = follows.filter { $0.key.hostID == deviceID && $0.value.ended == nil }.map(\.key)
                for key in dropped { await endFollow(key, .disconnected) }
                if marks.sessions > 0 || !dropped.isEmpty {
                    log("view: \(deviceID.prefix(8)) disconnected: \(marks.sessions) session(s) and "
                        + "\(dropped.count) follow(s) dropped")
                }
            }
            connectionMarks[deviceID] = peers[deviceID] == nil ? nil : HydrangeaNodeViewConnectionMarks()
        }

        // Follows whose host is gone, whose client generation was replaced, or whose session left the host's list.
        for (key, follow) in follows where follow.ended == nil {
            guard let peer = peers[key.hostID], peer.connected,
                  follow.generationID == nil || follow.generationID == snapshot?.generationID
            else {
                await endFollow(key, .disconnected)
                continue
            }
            if peer.sessionListReceived, !peer.sessions.contains(where: { $0.sessionID == key.sessionID }) {
                await endFollow(key, .refused)
            }
        }

        // Idle: a reader that has not asked for `followIdle` (and is neither parked nor in a call) stops counting, and
        // stops being a follower; a follow with no reader, no parked reader and no call in progress closes.
        let now = clock.now
        for (key, follow) in follows where follow.ended == nil && !follow.opening {
            follow.readers = follow.readers.filter { holder, last in
                (follow.parked[holder] ?? 0) > 0 || (follow.active[holder] ?? 0) > 0
                    || last.duration(to: now) < limits.followIdle
            }
            follow.followers = follow.followers.filter { follow.readers[$0] != nil }
            if follow.readers.isEmpty, follow.parked.isEmpty, follow.active.isEmpty {
                await endFollow(key, .idle)
            }
        }
        return !stopped
    }
}
