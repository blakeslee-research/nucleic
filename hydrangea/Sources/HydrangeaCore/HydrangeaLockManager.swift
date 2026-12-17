import Foundation
import HydrangeaProtocol

// os.Logger on Darwin; the stderr shim in LinuxSupport.swift elsewhere.
#if canImport(os)
import os
#endif

/// Lock-lifecycle tracing. Every grant/release/queue is logged so a stuck lock can be diagnosed
/// from `log stream --predicate 'subsystem == "com.nucleic"'` (or Console.app, category "locks").
/// Messages are prefixed `LOCKTRACE` for easy grep; session ids and paths are `.public` (a local
/// project's own data, not secrets). Cheap — these events are infrequent.
let lockLog = Logger(subsystem: "com.nucleic", category: "locks")

/// The top-level project branch a session's lineage flows to (its `rootRef`) — the key for a
/// **lock domain** (LOCKING §2). Every session sharing a domain contends on files; sessions in
/// different domains never do.
public struct LockDomain: Hashable, Sendable {
    public let ref: String
    public init(_ ref: String) { self.ref = ref }
}

/// What a blocked `acquire` resumes with (LOCKING §4.2).
public enum AcquireOutcome: Sendable, Equatable {
    /// The session holds every requested file — the agent may edit.
    case granted
    /// Granted, but update-on-grant pulled a parent change into a file this edit targets, so the
    /// agent's in-context view is stale: the host blocks this one edit and feeds the agent `diff`
    /// (scoped to `files`) so it re-grounds and re-issues. The lock is held, so the retry proceeds
    /// (LOCKING §4.5). `diff` may be empty when the change was too large to inline — re-read instead.
    case grantedNeedsReground(files: [String], diff: String)
    /// The asking session went away / was reaped while queued — its call unblocks without a lock.
    case cancelled
    /// Granted, but updating the worktree to the parent (update-on-grant) hit a conflict; the
    /// session keeps its locks and is paused for resolution (LOCKING §4.5).
    case updateConflict([String])
}

/// Result of update-on-grant — bring the granted session's worktree up to `<parentRef>`
/// (LOCKING §4.5). Supplied by the host via an injected collaborator.
public enum LockUpdateResult: Sendable, Equatable {
    /// Up to date, or nothing relevant moved — the agent may proceed unchanged.
    case clean
    /// The parent moved a file this edit targets: `files` (and the scoped `diff`) tell the agent
    /// what changed underneath it so it re-grounds before editing.
    case changed(files: [String], diff: String)
    case conflicted([String])
}

/// A lock-lifecycle moment the host can surface in a session's chat log (the same trio the
/// `LOCKTRACE` os_log records, but in-chat). Paths are repo-relative and sorted.
public enum LockEvent: Sendable, Equatable {
    /// Queued — blocked waiting for these paths, which another session holds.
    case waiting([String])
    /// Newly granted these paths — the session now holds them and may edit.
    case acquired([String])
    /// Released these paths.
    case released([String])
}

/// A point-in-time view of one domain's holders and waiters, for the UI (LOCKING §8). Raw
/// (session ids + paths); the host enriches it with titles into a `LockQueueSnapshot`.
public struct DomainLockState: Sendable, Equatable {
    public struct Holder: Sendable, Equatable {
        public let session: SessionID
        public let paths: [String]
    }
    public struct Waiter: Sendable, Equatable {
        public let session: SessionID
        public let delta: [String]
    }
    public let holders: [Holder]
    public let waiters: [Waiter]
    /// Paths whose release is published but fenced on Hydrangea content this device doesn't hold
    /// yet — rendered `releasing — syncing files` (HYDRANGEA_SHARDING §17.4); acquires queue.
    public let releasing: [String]

    init(holders: [Holder], waiters: [Waiter], releasing: [String] = []) {
        self.holders = holders
        self.waiters = waiters
        self.releasing = releasing
    }
}

/// A persisted lock record — domain + path + holder — used to rebuild held locks at launch
/// (LOCKING §6). Queue order is *not* persisted: it's transient (a restart's agents are gone and
/// re-acquire on their next edit), and held ownership is reconstructable from git anyway.
public struct PersistedLock: Sendable, Equatable {
    public let domain: String
    public let path: String
    public let holder: SessionID
    public init(domain: String, path: String, holder: SessionID) {
        self.domain = domain
        self.path = path
        self.holder = holder
    }
}

/// Authoritative file-lock system (LOCKING §4), relocated into Hydrangea per HYDRANGEA_SHARDING
/// §17.7 — it runs on each lock domain's **authority** (the host running the project's control
/// container, §17.3). Locks are explicit records keyed by `(domain, path)`, scoped to a
/// session's root tree (`rootRef`), so every session in one tree contends on a file and at
/// most one holds it at a time. Acquisition is **all-or-nothing** with a fair, demoting waiter
/// queue. Release is driven by the host (a mediated merge, the interceptor, the landed poll,
/// lifecycle, the manual button). An `actor`, so every mutation is serialized: no two
/// `acquire`s can both observe a file as free and both take it.
///
/// Hydrangea additions (§17.2–17.4), all inert until the host wires them (the LOCKING §10
/// matrix runs unchanged with no collaborators set):
///
/// - **Ledger publication**: every grant/queue/release is appended to the project's lock
///   ledger via the `ledgerAppend` collaborator, in table-mutation order (a serial task
///   chain), so any member can fold the authoritative record.
/// - **Release fence**: a landing-driven release carries `requiredHeads` — the Hydrangea heads
///   holding the landed files. Until this device's `fenceCheck` confirms it holds them, the
///   released paths sit in `releasing` (blocking acquires exactly like held locks, surfaced
///   as `releasing — syncing files`); the landing host satisfies the fence by construction
///   and releases immediately (§17.4 — today's behavior is the degenerate case).
public actor HydrangeaLockManager {
    // MARK: Injected collaborators (optional; tests/host supply fakes/real ones)

    /// Whether a queued session is gone/terminal and should be reaped (resumed `.cancelled`) so
    /// its `acquire` call doesn't hang forever. Unset ⇒ never reap (the host drives removal).
    private var reapCheck: (@Sendable (SessionID) async -> Bool)?
    /// Update-on-grant collaborator (LOCKING §4.5): bring a granted session's worktree up to its
    /// parent. Passed the session and the files it is acquiring (so the merge result can be scoped
    /// to them). Unset ⇒ grants resume immediately (pure mechanics, for unit tests).
    private var updateOnGrant: (@Sendable (SessionID, [String]) async -> LockUpdateResult)?
    /// Host hook to record lock-lifecycle events in a session's chat log. Unset ⇒ no logging
    /// (the default for unit tests). Fired fire-and-forget so it never blocks the lock table.
    private var onLockEvent: (@Sendable (SessionID, LockEvent) async -> Void)?
    /// Ledger publication (HYDRANGEA_SHARDING §17.2): the host appends each record to the owning
    /// project's lock ledger. Unset ⇒ no ledger (pure-mechanics unit tests; non-Hydrangea
    /// domains). Records are delivered strictly in table-mutation order.
    private var ledgerAppend: (@Sendable (HydrangeaLockLedgerRecord) async -> Void)?
    /// The release fence (§17.4): does this device hold `requiredHeads` — manifests + shards,
    /// packs applied, refs fast-forwarded? Unset ⇒ every fence is satisfied (single-host
    /// degenerate case; unit tests).
    private var fenceCheck: (@Sendable ([HydrangeaHead]) async -> Bool)?
    /// Serializes `ledgerAppend` calls so the ledger records mutations in the order the
    /// table applied them, without ever suspending the actor's critical sections.
    private var ledgerTail: Task<Void, Never>?

    public init() {}

    public func setReapCheck(_ f: @escaping @Sendable (SessionID) async -> Bool) { reapCheck = f }
    public func setUpdateOnGrant(_ f: @escaping @Sendable (SessionID, [String]) async -> LockUpdateResult) { updateOnGrant = f }
    public func setLockEventHandler(_ f: @escaping @Sendable (SessionID, LockEvent) async -> Void) { onLockEvent = f }
    public func setLedgerAppend(_ f: @escaping @Sendable (HydrangeaLockLedgerRecord) async -> Void) { ledgerAppend = f }
    public func setFenceCheck(_ f: @escaping @Sendable ([HydrangeaHead]) async -> Bool) { fenceCheck = f }

    /// Publish one ledger record, preserving mutation order via a serial task chain (never
    /// suspends the actor — the table stays consistent while the append runs).
    private func appendLedger(
        _ kind: HydrangeaLockEvent.Kind, domain: LockDomain, session: SessionID?,
        paths: [String], requiredHeads: [HydrangeaHead] = []
    ) {
        guard let ledgerAppend else { return }
        let record = HydrangeaLockLedgerRecord(
            kind: kind, domain: domain, session: session, paths: paths.sorted(),
            requiredHeads: requiredHeads)
        let prev = ledgerTail
        ledgerTail = Task {
            await prev?.value
            await ledgerAppend(record)
        }
    }

    /// Surface a lock-lifecycle event to the host without suspending the actor: spawned as an
    /// actor-isolated task so it runs after the current mutation, never interleaving an `await`
    /// into a critical section (the table stays consistent and a release can't be missed).
    private func emitLockEvent(_ session: SessionID, _ event: LockEvent) {
        guard let onLockEvent else { return }
        Task { await onLockEvent(session, event) }
    }

    // MARK: State (LOCKING §4.1)

    struct LockKey: Hashable { let domain: LockDomain; let path: String }

    private struct Waiter {
        /// Unique per enqueue, so `reapDeadWaiters` can re-identify exactly this wait across its
        /// suspension points — a session id alone is ambiguous once the same session re-queues.
        let id: UInt64
        let session: SessionID
        let domain: LockDomain
        /// The full new set it needs, granted atomically (all-or-nothing). While queued the
        /// session holds only what it *already* held — never a new file (LOCKING §4.2).
        let delta: Set<String>
        let continuation: CheckedContinuation<AcquireOutcome, Never>
    }

    /// One published-but-fenced release (§17.4). Carries the releasing session, not just the
    /// heads, mirroring the ledger fold's own `Fence`: the fence exists to keep un-landed content
    /// from OTHER consumers of the path, and the session that authored the landing is not one of
    /// them — see `isFree`.
    private struct FencedRelease {
        let session: SessionID
        let heads: [HydrangeaHead]
    }

    /// `(domain, path) → holder`. The authoritative lock table.
    private var holderOf: [LockKey: SessionID] = [:]
    /// Published-but-fenced releases (§17.4): the path's release is in the ledger, but this
    /// device hasn't confirmed it holds the landed content yet. Blocks acquires by any OTHER
    /// session exactly like a held lock. Cleared three ways, matching the ledger fold: the fence
    /// is satisfied (`recheckFences()`), the path is re-acquired (`grant`), or the same session
    /// publishes an UNfenced release over it (lifecycle/manual — `release`/`releaseAll`).
    private var releasing: [LockKey: FencedRelease] = [:]
    /// Last logged set of unsatisfiable fenced paths, so the reconcile-cadence recheck records
    /// every transition without repeating one line per pass while a fence stays stuck.
    private var lastFenceStuckSignature: String?
    /// Reverse index for O(1) release.
    private var heldBySession: [SessionID: Set<LockKey>] = [:]
    /// FIFO waiter queue per domain, maintained with one-place demotion (LOCKING §4.3).
    private var queues: [LockDomain: [Waiter]] = [:]
    /// Monotonic ticket for `Waiter.id`.
    private var nextWaiterID: UInt64 = 0
    /// Producer side of the activity stream the host's release-reconcile loop parks on. Yields
    /// on every grant/enqueue so the loop wakes the instant there's something to watch, and stays
    /// parked (no polling) while nothing is held (LOCKING §4.4). nil until the host subscribes.
    private var reconcileSignal: AsyncStream<Void>.Continuation?

    // MARK: Acquisition (LOCKING §4.2)

    /// Acquire `files` for `session` in `domain` (= its `rootRef`). Returns `.granted` once the
    /// session holds them all, or `.cancelled` if it was reaped while queued. The wait itself is
    /// unbounded by design — contention legitimately lasts as long as the holder's work takes to
    /// land (an hour is normal) — so liveness comes from release/reap/manual-release, not a clock.
    ///
    /// All-or-nothing: a session with no locks yet takes its whole requested set or nothing — it
    /// never holds a subset while blocked. A session that already holds locks keeps them and
    /// queues for the full new set, so it never holds a *new* file while blocked on another
    /// ("hold edited, queue for delta").
    public func acquire(_ session: SessionID, domain: LockDomain, files: [String]) async -> AcquireOutcome {
        let paths = Self.normalize(files)
        let mine = heldPaths(by: session, in: domain)
        let needed = paths.subtracting(mine)
        if needed.isEmpty {
            lockLog.debug("LOCKTRACE acquire noop session=\(session.rawValue, privacy: .public) already-holds \(paths.sorted().joined(separator: ","), privacy: .public)")
            return .granted          // already holds everything requested
        }
        if isFree(needed, in: domain, for: session) {
            grant(needed, to: session, in: domain)
            appendLedger(.acquired, domain: domain, session: session, paths: needed.sorted())
            // Grant is recorded (holderOf) synchronously BEFORE this await, so a concurrent acquire
            // for an overlapping file sees it held and queues — the merge can't cause a double-grant.
            // Immediate grants run update-on-grant too (LOCKING §4.5): the parent may have advanced
            // even with no waiting, so a freshly-granted session is never left on a stale parent.
            let outcome = await completeGrant(session, files: needed)
            lockLog.debug("LOCKTRACE acquire granted session=\(session.rawValue, privacy: .public) domain=\(domain.ref, privacy: .public) files=\(needed.sorted().joined(separator: ","), privacy: .public)")
            emitLockEvent(session, .acquired(needed.sorted()))
            return outcome
        }
        lockLog.info("LOCKTRACE acquire queued session=\(session.rawValue, privacy: .public) domain=\(domain.ref, privacy: .public) delta=\(needed.sorted().joined(separator: ","), privacy: .public)")
        let waiterID = nextWaiterID
        nextWaiterID += 1
        appendLedger(.queued, domain: domain, session: session, paths: needed.sorted())
        return await withCheckedContinuation { cont in
            queues[domain, default: []].append(
                Waiter(id: waiterID, session: session, domain: domain, delta: needed, continuation: cont))
            signalActivity()  // a waiter now exists — keep the reconcile loop alive to grant it
            emitLockEvent(session, .waiting(needed.sorted()))  // logged after enqueue, never before
        }
    }

    /// Whether `acquire(session, domain, files)` would block right now (a needed file is held by
    /// another). Lets the host set its "waiting" indicator before the suspending `acquire`.
    public func wouldBlock(_ session: SessionID, domain: LockDomain, files: [String]) -> Bool {
        let needed = Self.normalize(files).subtracting(heldPaths(by: session, in: domain))
        return !needed.isEmpty && !isFree(needed, in: domain, for: session)
    }

    /// Non-waiting, per-path acquisition for a holder that is no chat (OPT-1.5: the device user's
    /// implicit locks). Every path is decided on its own, in ONE actor turn with no suspension
    /// between the decisions, so no other request can interleave and no path is granted twice: a path
    /// `session` already holds, or that is free for it (`isFree`: no other holder, no fence of another
    /// session, directory-aware), is taken; any other path is left alone and answers `false`.
    ///
    /// It never enqueues, never reorders or reserves against the waiter queue (it takes a free path
    /// exactly as `acquire` would), runs no update-on-grant (the holder has no worktree), and publishes
    /// ONE `acquired` record for everything it granted and NOTHING for a call that granted nothing:
    /// a denied path costs no ledger append. The answer is keyed by the caller's own strings.
    package func tryAcquire(
        _ session: SessionID, domain: LockDomain, files: [String]
    ) -> [String: Bool] {
        var answers: [String: Bool] = [:]
        var granted: [String] = []
        var mine = heldPaths(by: session, in: domain)
        for file in files {
            let path = ConflictDetector.normalize(file)
            guard !path.isEmpty else {
                answers[file] = false
                continue
            }
            if mine.contains(path) {
                answers[file] = true
            } else if isFree([path], in: domain, for: session) {
                grant([path], to: session, in: domain)
                mine.insert(path)
                granted.append(path)
                answers[file] = true
            } else {
                answers[file] = false
            }
        }
        if !granted.isEmpty {
            appendLedger(.acquired, domain: domain, session: session, paths: granted.sorted())
            emitLockEvent(session, .acquired(granted.sorted()))
        }
        return answers
    }

    /// Ends `session`'s PARKED waits in `domain` (each `acquire` resumes `.cancelled`) and touches
    /// nothing it HOLDS (OPT-1.5, review F2): a session that holds paths and has a later delta
    /// queued keeps the holds. The wait leaves the fold with an empty `released`, as `releaseAll`
    /// publishes it.
    package func cancelWait(_ session: SessionID, domain: LockDomain) {
        guard let queue = queues[domain], queue.contains(where: { $0.session == session }) else {
            return
        }
        var survivors: [Waiter] = []
        for waiter in queue {
            if waiter.session == session {
                waiter.continuation.resume(returning: .cancelled)
            } else {
                survivors.append(waiter)
            }
        }
        queues[domain] = survivors.isEmpty ? nil : survivors
        appendLedger(.released, domain: domain, session: session, paths: [])
    }

    // MARK: Release (LOCKING §4.4)

    /// Release specific paths held by `session`, then re-poll so waiters advance.
    ///
    /// `requiredHeads` is the §17.4 release fence: non-empty for a *landing-driven* release
    /// (the Hydrangea heads carrying the landed files, produced at the landing site before this
    /// call). The release is **published** to the ledger immediately; the paths become free
    /// *here* only once this device's fence check passes — until then they sit in `releasing`
    /// and keep blocking acquires. Empty = unfenced (lifecycle/manual — no landed content).
    public func release(
        _ session: SessionID, paths: [String], requiredHeads: [HydrangeaHead] = []
    ) async {
        let norm = Set(Self.normalize(paths))
        guard let keys = heldBySession[session] else { return }
        let dropped = keys.filter { norm.contains($0.path) }
        guard !dropped.isEmpty else { return }
        var remaining = keys
        for k in dropped {
            holderOf[k] = nil
            remaining.remove(k)
            if requiredHeads.isEmpty {
                // Unfenced = the lifecycle/manual path. It drops any fence this session still has
                // parked on the path, exactly as the ledger fold does on an unfenced `.released`
                // ("observed everywhere at once"): otherwise a fence that never satisfies survives
                // the escape hatch and keeps blocking a path with no holder left to release.
                if releasing[k]?.session == session { releasing[k] = nil }
            } else {
                // Pessimistic: block the path until the fence resolves (below). Cheap when the
                // fence is trivially satisfied — the common, landing-host case.
                releasing[k] = FencedRelease(session: session, heads: requiredHeads)
            }
        }
        heldBySession[session] = remaining.isEmpty ? nil : remaining
        // A fenced release parks paths behind a fence — a transition worth keeping at notice. An
        // unfenced one is the routine lifecycle path and is debug.
        let releaseLine = "LOCKTRACE release session=\(session.rawValue) paths=\(dropped.map(\.path).sorted().joined(separator: ",")) remaining=\(remaining.count) fenced=\(requiredHeads.isEmpty ? 0 : 1)"
        if requiredHeads.isEmpty {
            lockLog.debug("\(releaseLine, privacy: .public)")
        } else {
            lockLog.notice("\(releaseLine, privacy: .public)")
        }
        for d in Set(dropped.map(\.domain)) {
            appendLedger(
                .released, domain: d, session: session,
                paths: dropped.filter { $0.domain == d }.map(\.path),
                requiredHeads: requiredHeads)
        }
        emitLockEvent(session, .released(dropped.map(\.path).sorted()))
        if !requiredHeads.isEmpty {
            // A parked fence keeps the table non-idle, so the reconcile driver must be watching it
            // (it is the only thing that re-drives an unsatisfied fence on a cadence).
            signalActivity()
            await resolveFences(for: Array(dropped))
        }
        for d in Set(dropped.map(\.domain)) { await pollDetachingCompletion(d) }
    }

    /// Release everything `session` holds and drop it from any queue (resuming `.cancelled` if it
    /// was waiting). The mediated-merge / lifecycle / manual-button path. `requiredHeads` as in
    /// `release(_:paths:requiredHeads:)` — set for landing-driven callers, empty otherwise.
    public func releaseAll(_ session: SessionID, requiredHeads: [HydrangeaHead] = []) async {
        var domains = Set<LockDomain>()
        var droppedKeys: [LockKey] = []
        if let keys = heldBySession[session] {
            lockLog.notice("LOCKTRACE releaseAll session=\(session.rawValue, privacy: .public) paths=\(keys.map(\.path).sorted().joined(separator: ","), privacy: .public) fenced=\(requiredHeads.isEmpty ? 0 : 1)")
            for k in keys {
                holderOf[k] = nil
                domains.insert(k.domain)
                if !requiredHeads.isEmpty {
                    releasing[k] = FencedRelease(session: session, heads: requiredHeads)
                }
                droppedKeys.append(k)
            }
            heldBySession[session] = nil
            for d in domains {
                appendLedger(
                    .released, domain: d, session: session,
                    paths: droppedKeys.filter { $0.domain == d }.map(\.path),
                    requiredHeads: requiredHeads)
            }
            emitLockEvent(session, .released(keys.map(\.path).sorted()))
        } else {
            lockLog.debug("LOCKTRACE releaseAll session=\(session.rawValue, privacy: .public) held-nothing")
        }
        for (d, q) in queues {
            guard q.contains(where: { $0.session == session }) else { continue }
            var survivors: [Waiter] = []
            for w in q where w.session != session { survivors.append(w) }
            for w in q where w.session == session { w.continuation.resume(returning: .cancelled) }
            queues[d] = survivors.isEmpty ? nil : survivors
            // The ledger must not keep a dead wait on the books: publish an empty release so
            // the fold drops the session's queued entry.
            if !domains.contains(d) {
                appendLedger(.released, domain: d, session: session, paths: [])
            }
            domains.insert(d)
        }
        // The unfenced whole-session release IS the escape hatch (LOCKING §4.4 liveness comes from
        // release/reap/manual-release): it must be able to clear the fences this session parked,
        // including when it holds nothing at all — the state after a landing-driven `releaseAll`
        // whose fence never satisfied. Deliberately after the ledger/queue work above, so the
        // domains added here only widen the final poll: a local fence drop is not a ledger event
        // (the release itself was published at stage 1) and must not fabricate one.
        if requiredHeads.isEmpty {
            let unfenced = releasing.filter { $0.value.session == session }.map(\.key)
            if !unfenced.isEmpty {
                lockLog.notice("LOCKTRACE releaseAll unfence session=\(session.rawValue, privacy: .public) paths=\(unfenced.map(\.path).sorted().joined(separator: ","), privacy: .public)")
                for k in unfenced {
                    releasing[k] = nil
                    domains.insert(k.domain)
                }
            }
        } else {
            signalActivity()  // a parked fence keeps the table non-idle — keep the driver watching
            await resolveFences(for: droppedKeys)
        }
        for d in domains { await pollDetachingCompletion(d) }
    }

    // MARK: Release fence (HYDRANGEA_SHARDING §17.4)

    /// Re-check a set of fenced keys and free the ones whose heads this device now holds.
    /// One fence check per distinct head set (releases batch their paths).
    private func resolveFences(for keys: [LockKey]) async {
        guard let fenceCheck else {
            for k in keys { releasing[k] = nil }  // no fence wired ⇒ satisfied (degenerate case)
            return
        }
        var verdicts: [[HydrangeaHead]: Bool] = [:]
        var freed: [String] = []
        var stuck: [String] = []
        for k in keys {
            guard let fence = releasing[k] else { continue }
            let satisfied: Bool
            if let known = verdicts[fence.heads] {
                satisfied = known
            } else {
                satisfied = await fenceCheck(fence.heads)
                verdicts[fence.heads] = satisfied
            }
            // Re-read: the map may have changed across the await (re-acquire cleared it).
            if satisfied {
                if releasing[k] != nil {
                    releasing[k] = nil
                    freed.append(k.path)
                }
            } else {
                stuck.append(k.path)
            }
        }
        if !freed.isEmpty {
            lockLog.notice("LOCKTRACE fence satisfied paths=\(freed.sorted().joined(separator: ","), privacy: .public)")
        }
        // Logged on TRANSITION only: `recheckFences()` runs on the reconcile cadence, so an
        // unsatisfiable fence would otherwise emit one line every few seconds forever. A fence
        // that stays stuck is invisible without this — the incident it was written for showed a
        // chat waiting on a path with no holder, no card, and nothing in the archive to say why.
        let signature = stuck.sorted().joined(separator: ",")
        if signature != lastFenceStuckSignature {
            lastFenceStuckSignature = stuck.isEmpty ? nil : signature
            if !stuck.isEmpty {
                lockLog.notice("LOCKTRACE fence UNSATISFIED paths=\(signature, privacy: .public) — acquires blocked until the landed content is here")
            }
        }
    }

    /// Re-check every fenced release — the host calls this when Hydrangea heads advance locally
    /// (a chain synced, a manifest produced), so `releasing — syncing files` clears the
    /// moment the content lands. Polls any domain a path freed in.
    public func recheckFences() async {
        guard !releasing.isEmpty else { return }
        let keys = Array(releasing.keys)
        await resolveFences(for: keys)
        let freedDomains = Set(keys.filter { releasing[$0] == nil }.map(\.domain))
        for d in freedDomains { await poll(d) }
    }

    /// Paths currently fenced (`releasing — syncing files`) in `domain`, for the viewer.
    public func releasingPaths(in domain: LockDomain) -> [String] {
        releasing.keys.filter { $0.domain == domain }.map(\.path).sorted()
    }

    /// Every fenced path across all domains (deduped, sorted) — the lock viewer's
    /// `releasing — syncing files` row source (§17.4).
    public func allReleasingPaths() -> [String] {
        Set(releasing.keys.map(\.path)).sorted()
    }

    public struct RawRelease: Sendable, Equatable {
        public let domain: LockDomain
        public let path: String
    }

    /// Domain-qualified fenced paths for projections that span multiple projects/root trees.
    public func allReleasingLocations() -> [RawRelease] {
        releasing.keys
            .map { RawRelease(domain: $0.domain, path: $0.path) }
            .sorted { ($0.domain.ref, $0.path) < ($1.domain.ref, $1.path) }
    }

    /// Seed held locks at launch (LOCKING §6) from the host's reconstruction (each live session's
    /// not-yet-landed files in its domain). Ownership only; grants each path to the first claimant
    /// and skips a path already held, so a stale double-claim can't overwrite.
    public func restore(_ locks: [PersistedLock]) {
        var seeded: [LockDomain: [SessionID: [String]]] = [:]
        for l in locks {
            let key = LockKey(domain: LockDomain(l.domain), path: l.path)
            if holderOf[key] == nil {
                grant([l.path], to: l.holder, in: LockDomain(l.domain))
                seeded[LockDomain(l.domain), default: [:]][l.holder, default: []].append(l.path)
            }
        }
        // Publish the reconstruction (§17.7: launch reconstruction is kept on the authority
        // and cross-checked against the ledger — divergence is corrected with follow-up
        // events; these are those events).
        for (domain, byHolder) in seeded {
            for (holder, paths) in byHolder {
                appendLedger(.acquired, domain: domain, session: holder, paths: paths.sorted())
            }
        }
    }

    // MARK: Queue maintenance (LOCKING §4.3)

    /// One scheduling pass over a domain: reap dead waiters, grant every waiter whose full delta
    /// is free (readiness — not position — gates a grant, so a ready waiter is never starved
    /// behind a blocked one), reserving granted paths within the pass so two waiters can't take
    /// the same file. A still-blocked head is demoted one place. Runs on every release and may be
    /// called on a timer backstop.
    public func poll(_ domain: LockDomain) async {
        await complete(await schedule(domain))
    }

    /// The scheduling half of `poll` — reap, then decide and record every grant in the table and
    /// ledger. Nothing in it waits on a granted session's worktree.
    private func schedule(_ domain: LockDomain) async -> [GrantedWaiter] {
        await reapDeadWaiters(in: domain)
        return grantReadyWaiters(in: domain)
    }

    /// `poll` for a *releaser*: the table and ledger are settled before this returns, but the
    /// granted waiters' update-on-grant and wake-up finish in a task of their own. A release has
    /// no stake in the next agent's worktree merge — `git merge <parent>` per granted waiter, up
    /// to two refs each — yet awaiting it inline made the Release button wait on that git work.
    /// The grant is already in the table either way, so the only thing that moved is who waits.
    private func pollDetachingCompletion(_ domain: LockDomain) async {
        let granted = await schedule(domain)
        guard !granted.isEmpty else { return }
        Task { await self.complete(granted) }
    }

    /// The completion half of `poll`: run update-on-grant for each granted waiter, then wake it.
    /// Different sessions' worktrees are independent, so their merges overlap; one session's own
    /// grants stay in order, since two merges into one worktree would fight over git's index lock.
    private func complete(_ granted: [GrantedWaiter]) async {
        guard !granted.isEmpty else { return }
        var bySession: [SessionID: [GrantedWaiter]] = [:]
        var order: [SessionID] = []
        for item in granted {
            if bySession[item.waiter.session] == nil { order.append(item.waiter.session) }
            bySession[item.waiter.session, default: []].append(item)
        }
        await withTaskGroup(of: Void.self) { group in
            for session in order {
                let items = bySession[session] ?? []
                group.addTask { await self.finishGrants(items) }
            }
        }
    }

    private func finishGrants(_ items: [GrantedWaiter]) async {
        for item in items {
            let w = item.waiter
            // A sibling request from the same session may have acquired part (or all) of this
            // waiter's original delta while it was parked. Update only the paths this scheduling
            // pass actually added; an empty set means the request was satisfied re-entrantly.
            let outcome = item.paths.isEmpty
                ? AcquireOutcome.granted
                : await completeGrant(w.session, files: item.paths)
            // It now holds its full request — `.granted`, `.grantedNeedsReground`, or kept-on-
            // update-conflict (LOCKING §4.5).
            if !item.paths.isEmpty { emitLockEvent(w.session, .acquired(item.paths.sorted())) }
            w.continuation.resume(returning: outcome)
        }
    }

    /// Run update-on-grant for a just-granted session (LOCKING §4.5): bring its worktree up to the
    /// parent so it sees the latest. Clean → `.granted`. Parent moved a file this edit targets →
    /// `.grantedNeedsReground` (lock kept; the host re-grounds the agent). Conflict → keep the lock
    /// and tell the caller (`.updateConflict`). No hook set → `.granted` (the pure-mechanics default,
    /// so the LockManager unit-tests exercise the queue without any git). `files` is the acquire
    /// delta — the files being granted — so the merge result can be scoped to them.
    private func completeGrant(_ session: SessionID, files: Set<String>) async -> AcquireOutcome {
        guard let updateOnGrant else { return .granted }
        switch await updateOnGrant(session, files.sorted()) {
        case .clean: return .granted
        case .changed(let f, let d): return .grantedNeedsReground(files: f, diff: d)
        case .conflicted(let paths): return .updateConflict(paths)
        }
    }

    private func reapDeadWaiters(in domain: LockDomain) async {
        guard let reapCheck, let snapshot = queues[domain] else { return }
        // Decide from a snapshot (the reap checks suspend the actor), then re-read the live queue
        // and resume by id: a waiter that expired or was cancelled during an `await` here is gone
        // from the live queue, so it can neither be double-resumed nor resurrected by a stale
        // survivors write.
        // The checks are independent reads of other actors (a busy chat's controller can be slow to
        // answer), so they overlap instead of costing one hop per queued waiter, in series.
        let reaped = await withTaskGroup(of: UInt64?.self, returning: Set<UInt64>.self) { group in
            for w in snapshot {
                let id = w.id, session = w.session
                group.addTask { await reapCheck(session) ? id : nil }
            }
            var ids: Set<UInt64> = []
            for await id in group { if let id { ids.insert(id) } }
            return ids
        }
        guard !reaped.isEmpty, let live = queues[domain] else { return }
        var survivors: [Waiter] = []
        for w in live {
            if reaped.contains(w.id) {
                w.continuation.resume(returning: .cancelled)
                // An empty release drops the dead session's queued entry from the fold.
                appendLedger(.released, domain: domain, session: w.session, paths: [])
            } else {
                survivors.append(w)
            }
        }
        queues[domain] = survivors.isEmpty ? nil : survivors
    }

    /// Synchronously decide and record grants for `domain`, returning the granted waiters to
    /// resume. (Resuming is done by the caller, after the table mutation, so the queue isn't
    /// mutated mid-iteration.)
    private struct GrantedWaiter {
        let waiter: Waiter
        /// The part of the original delta that this pass newly acquired. This can be empty when
        /// another concurrent request by the same session already acquired everything.
        let paths: Set<String>
    }

    private func grantReadyWaiters(in domain: LockDomain) -> [GrantedWaiter] {
        guard let q = queues[domain], !q.isEmpty else { return [] }
        // Paths granted earlier in this pass, keyed by their new owner. Two concurrent edit gates
        // from the same session may be queued for the same path; once the first is granted, the
        // second is a re-entrant acquisition and must drain in this pass too. A flat path set made
        // that second waiter conflict with itself, briefly leaving the session both holding and
        // waiting for the exact same lock until the next backstop poll.
        var reservedBySession: [SessionID: Set<String>] = [:]
        var granted: [GrantedWaiter] = []
        var remaining: [Waiter] = []
        for w in q {
            // `delta` records what this acquire needed when it parked. It is not immutable truth:
            // another edit gate owned by the same session can acquire a subset while this one is
            // still blocked. Recompute the outstanding portion before scheduling so the queue can
            // never describe a session as waiting for a path it already holds.
            let outstanding = outstandingDelta(for: w)
            let reservedByOthers = reservedBySession.reduce(into: Set<String>()) { result, entry in
                if entry.key != w.session { result.formUnion(entry.value) }
            }
            if isFree(outstanding, in: domain, for: w.session, alsoBlockedBy: reservedByOthers) {
                grant(outstanding, to: w.session, in: domain)
                // Even an empty acquisition is published: in the distributed fold it means this
                // session's queued request was satisfied and removes the corresponding wait row.
                appendLedger(
                    .acquired, domain: domain, session: w.session, paths: outstanding.sorted())
                reservedBySession[w.session, default: []].formUnion(outstanding)
                granted.append(GrantedWaiter(waiter: w, paths: outstanding))
            } else {
                remaining.append(w)
            }
        }
        // "Demote by a place": a still-blocked next-up yields so the following waiter gets a turn.
        if remaining.count > 1, let head = remaining.first,
           !isFree(outstandingDelta(for: head), in: domain, for: head.session) {
            remaining.removeFirst()
            remaining.insert(head, at: 1)
        }
        queues[domain] = remaining.isEmpty ? nil : remaining
        return granted
    }

    // MARK: Introspection (LOCKING §8)

    /// Raw holders + waiters for `domain`, for the host to enrich into a `LockQueueSnapshot`.
    public func state(in domain: LockDomain) -> DomainLockState {
        var byHolder: [SessionID: [String]] = [:]
        for (key, holder) in holderOf where key.domain == domain {
            byHolder[holder, default: []].append(key.path)
        }
        let holders = byHolder
            .map { DomainLockState.Holder(session: $0.key, paths: $0.value.sorted()) }
            .sorted { $0.session.rawValue < $1.session.rawValue }
        let waiters = (queues[domain] ?? []).compactMap { waiter -> DomainLockState.Waiter? in
            let outstanding = outstandingDelta(for: waiter)
            return outstanding.isEmpty
                ? nil
                : DomainLockState.Waiter(session: waiter.session, delta: outstanding.sorted())
        }
        return DomainLockState(
            holders: holders, waiters: waiters, releasing: releasingPaths(in: domain))
    }

    /// Whether `session` is currently queued anywhere (drives the "waiting" UI indicator).
    public func isWaiting(_ session: SessionID) -> Bool {
        queues.values.contains { q in
            q.contains { $0.session == session && !outstandingDelta(for: $0).isEmpty }
        }
    }

    /// Repo-relative paths `session` currently holds (any domain), sorted.
    public func heldPaths(_ session: SessionID) -> [String] {
        (heldBySession[session] ?? []).map(\.path).sorted()
    }

    public struct RawHold: Sendable, Equatable {
        public let session: SessionID
        public let domain: LockDomain
        public let path: String
    }
    public struct RawWait: Sendable, Equatable {
        public let session: SessionID
        public let domain: LockDomain
        public let delta: [String]
    }
    /// All holds and waits across every domain, for the host's lock-queue viewer (LOCKING §8).
    public func rawState() -> (holds: [RawHold], waits: [RawWait]) {
        let holds = holderOf.map { RawHold(session: $0.value, domain: $0.key.domain, path: $0.key.path) }
        let waits = queues.flatMap { domain, q in
            q.compactMap { waiter -> RawWait? in
                let outstanding = outstandingDelta(for: waiter)
                return outstanding.isEmpty
                    ? nil
                    : RawWait(session: waiter.session, domain: domain, delta: outstanding.sorted())
            }
        }
        return (holds, waits)
    }
    /// Every session currently holding at least one lock (for the host's release-reconcile poll).
    public func sessionsHoldingLocks() -> [SessionID] { Array(heldBySession.keys) }

    // MARK: Reconcile-loop liveness (LOCKING §4.4)

    /// True when nothing is held and nobody waits — the host's release-reconcile loop parks on
    /// this. Authoritative (reads the live table, never a stale snapshot), so a lock granted
    /// concurrently with the loop's idle check is always seen: the loop can never stop while a
    /// lock is held, which is what stranded locks (a held lock with no loop watching it for its
    /// landing) under the previous snapshot-based stop.
    ///
    /// A parked fence (§17.4) counts as not-idle for exactly the same reason: it blocks acquires
    /// like a held lock, and the driver's pass is the only thing that re-drives it on a cadence.
    /// Reporting idle for a table holding nothing *but* fences is what let an unsatisfiable fence
    /// sit unre-checked until some unrelated head advance happened to pump it.
    public func isIdle() -> Bool { holderOf.isEmpty && queues.isEmpty && releasing.isEmpty }

    /// The stream the host's reconcile loop parks on while idle. Yields once per grant/enqueue.
    /// `.bufferingNewest(1)` coalesces bursts into a single pending wake-up *and* guarantees a
    /// signal raised between the loop's `isIdle()` check and its park is still delivered — closing
    /// the lost-wake-up window. Single-consumer (the loop); re-subscribing replaces the producer.
    public func reconcileSignals() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            reconcileSignal = continuation
        }
    }

    /// Wake the host's reconcile loop. A no-op before the host subscribes (the loop's drain-on-
    /// start instead covers any lock already held when it first runs).
    private func signalActivity() { reconcileSignal?.yield(()) }

    // MARK: Deadlock detection (LOCKING §8)

    /// Sessions caught in a wait-for cycle — a genuine deadlock that the queue can never clear on
    /// its own. Because a queued session keeps the locks it already holds while waiting for its
    /// delta ("hold edited, queue for delta", LOCKING §4.2), two sessions that each hold a file the
    /// other is queued for will wait on each other forever: A holds X and wants Y, B holds Y and
    /// wants X. Neither releases until granted, neither is granted until the other releases. Only an
    /// outside release (the manual button, a merge, a reap) breaks it — so the UI flags it.
    ///
    /// Builds the wait-for graph (waiter → every *other* session whose held lock overlaps the
    /// waiter's delta, same domain) and returns every session lying on a directed cycle. A waiter
    /// holding no locks can point into a cycle but never be on one, so it's correctly excluded.
    public func deadlockedSessions() -> Set<SessionID> {
        var edges: [SessionID: Set<SessionID>] = [:]
        for (domain, q) in queues {
            for w in q {
                let outstanding = outstandingDelta(for: w)
                for (key, holder) in holderOf
                where key.domain == domain && holder != w.session
                    && outstanding.contains(where: { ConflictDetector.pathsOverlap(key.path, $0) }) {
                    edges[w.session, default: []].insert(holder)
                }
            }
        }
        return Self.sessionsOnCycle(edges)
    }

    /// Every node that lies on at least one directed cycle of `edges`. A node is on a cycle iff it
    /// can reach itself by following edges. Graphs here are tiny (a handful of contending
    /// sessions), so a per-node reachability walk is plenty.
    private static func sessionsOnCycle(_ edges: [SessionID: Set<SessionID>]) -> Set<SessionID> {
        var onCycle = Set<SessionID>()
        for start in edges.keys {
            var stack = Array(edges[start] ?? [])
            var visited = Set<SessionID>()
            while let node = stack.popLast() {
                if node == start { onCycle.insert(start); break }
                guard visited.insert(node).inserted else { continue }
                stack.append(contentsOf: edges[node] ?? [])
            }
        }
        return onCycle
    }

    // MARK: Helpers

    /// Exact paths this session owns in one lock domain. A session normally lives in one domain,
    /// but cascade/restore can briefly leave records in more than one; ownership in another root
    /// must never satisfy an acquisition here.
    private func heldPaths(by session: SessionID, in domain: LockDomain) -> Set<String> {
        Set((heldBySession[session] ?? []).lazy.filter { $0.domain == domain }.map(\.path))
    }

    /// The still-unowned portion of a parked acquisition. Waiters retain their original request
    /// for release/reacquire correctness, while scheduling and status consume this live projection.
    private func outstandingDelta(for waiter: Waiter) -> Set<String> {
        waiter.delta.subtracting(heldPaths(by: waiter.session, in: waiter.domain))
    }

    /// True when every path in `paths` is free in `domain` for `session`: no *other* session
    /// holds an overlapping lock, no *other* session's release is still fenced (`releasing` — the
    /// content hasn't landed here yet, §17.4), and nothing reserved earlier in this pass
    /// overlaps. Overlap is directory-aware (`ConflictDetector.pathsOverlap`), so `src/`
    /// blocks `src/x.swift`.
    ///
    /// Both exemptions are the same rule — you cannot be blocked by yourself. The `holderOf` one
    /// is re-entrancy (LOCKING §4.2); the `releasing` one is its §17.4 twin, and its absence was a
    /// hang: a session whose autoship landing fenced its files could not re-acquire ANY of them,
    /// so its next edit queued forever behind its own release with no holder to point at and no
    /// card in the Control panel. The fence guards the handoff to a *different* consumer; the
    /// session that authored the landing is on the device the content came from.
    private func isFree(
        _ paths: Set<String>, in domain: LockDomain, for session: SessionID,
        alsoBlockedBy reserved: Set<String> = []
    ) -> Bool {
        for p in paths {
            for (key, holder) in holderOf where key.domain == domain && holder != session {
                if ConflictDetector.pathsOverlap(key.path, p) { return false }
            }
            for (key, fence) in releasing
            where key.domain == domain && fence.session != session {
                if ConflictDetector.pathsOverlap(key.path, p) { return false }
            }
            for r in reserved where ConflictDetector.pathsOverlap(r, p) { return false }
        }
        return true
    }

    private func grant(_ paths: Set<String>, to session: SessionID, in domain: LockDomain) {
        for p in paths {
            let key = LockKey(domain: domain, path: p)
            holderOf[key] = session
            heldBySession[session, default: []].insert(key)
            // A new holder supersedes any pending fence on the path — the same rule the ledger
            // fold applies on `.acquired`. Only the fencing session can reach this while its own
            // fence is parked (`isFree`), and its next release re-fences with fresh heads; leaving
            // the stale entry would block every *other* session on a landing already superseded.
            releasing[key] = nil
        }
        signalActivity()  // a lock is now held — wake the reconcile loop to watch for its landing
    }

    private static func normalize(_ files: [String]) -> Set<String> {
        Set(files.map(ConflictDetector.normalize).filter { !$0.isEmpty })
    }

    /// Await every ledger append published so far (ordering is already guaranteed; this is
    /// for callers — tests, shutdown quiesce — that need the ledger *durably* caught up).
    public func ledgerQuiesce() async {
        await ledgerTail?.value
    }
}

/// One lock-table mutation for the ledger-append collaborator to publish (HYDRANGEA_SHARDING
/// §17.2). The host resolves the owning project from `domain` and appends a
/// `HydrangeaLockEvent` via `HydrangeaLockLedger.append`; records arrive in table-mutation order.
public struct HydrangeaLockLedgerRecord: Sendable, Equatable {
    public let kind: HydrangeaLockEvent.Kind
    public let domain: LockDomain
    public let session: SessionID?
    public let paths: [String]
    /// `released` only — the §17.4 fence (empty = unfenced lifecycle/manual release).
    public let requiredHeads: [HydrangeaHead]

    public init(
        kind: HydrangeaLockEvent.Kind, domain: LockDomain, session: SessionID?,
        paths: [String], requiredHeads: [HydrangeaHead] = []
    ) {
        self.kind = kind
        self.domain = domain
        self.session = session
        self.paths = paths
        self.requiredHeads = requiredHeads
    }
}

/// The pre-§17 name (LOCKING §4/§7). The actor relocated into Hydrangea (HYDRANGEA_SHARDING §17.7)
/// with its contract intact; existing call sites and the LOCKING §10 test matrix compile
/// unchanged against the new home.
public typealias LockManager = HydrangeaLockManager
