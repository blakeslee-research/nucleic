import Foundation
import HydrangeaProtocol
@_spi(HostSafety) import HydrangeaHostSafety

public enum HydrangeaSnapshotRefMigration {
    /// The local-ABI cutover's `refDualWrite` switch (off by default; read once per launch). While
    /// false, snapshots touch carbon refs only.
    public static let dualMaintenanceActivated = HydrangeaCutoverActivation.refDualWrite
}

public enum HydrangeaScratchIndexMigration {
    /// Independent from ref maintenance so each local spelling can be trialed and rolled back: the
    /// `scratchIndexName` switch (off by default; read once per launch).
    public static let newNameActivated = HydrangeaCutoverActivation.scratchIndexName
}

enum HydrangeaAnchorRefLeaf: String, CaseIterable, Sendable {
    case wt
    case idx
}

public enum HydrangeaProjectHistoryBudgetDimension: String, Sendable, Equatable {
    case objectCount
    case expandedObjectBytes
    case singleObjectBytes
    case ciphertextBytes
    case segmentCount
    case elapsedSeconds
}

public struct HydrangeaProjectHistoryCaptureBudget: Sendable, Equatable {
    public let maxTraversedObjects: UInt64
    public let maxExpandedObjectBytes: UInt64
    public let maxSingleObjectBytes: UInt64
    public let maxCiphertextBytes: UInt64
    public let maxSegments: UInt32
    public let maxElapsedSeconds: UInt64

    public init(
        maxTraversedObjects: UInt64,
        maxExpandedObjectBytes: UInt64,
        maxSingleObjectBytes: UInt64,
        maxCiphertextBytes: UInt64,
        maxSegments: UInt32,
        maxElapsedSeconds: UInt64
    ) {
        self.maxTraversedObjects = maxTraversedObjects
        self.maxExpandedObjectBytes = maxExpandedObjectBytes
        self.maxSingleObjectBytes = maxSingleObjectBytes
        self.maxCiphertextBytes = maxCiphertextBytes
        self.maxSegments = maxSegments
        self.maxElapsedSeconds = maxElapsedSeconds
    }

    public static let standard = HydrangeaProjectHistoryCaptureBudget(
        maxTraversedObjects: 2_000_000,
        maxExpandedObjectBytes: 8_589_934_592,
        maxSingleObjectBytes: 268_435_456,
        maxCiphertextBytes: 2_147_483_648,
        maxSegments: 512,
        maxElapsedSeconds: 900)
}

/// Why a segmented project-history capture refused to produce a group. Every case leaves the
/// lane's previous head exactly as it was.
public enum HydrangeaProjectHistoryError: Error, Sendable, Equatable {
    /// The segmented producer was handed a session. Session history keeps its own semantics.
    case sessionScoped
    /// The ref is not a well-formed full `refs/heads/...` name.
    case invalidBranchRef(String)
    /// `rev-parse` answered something that is not an object ID; it never reaches another command.
    case invalidObjectID(String)
    /// `cat-file --batch-check` could not fully describe an object (`missing`, or unparsable).
    /// A segment built from a list git could not describe would not be self-contained.
    case unresolvedObject(String)
    /// More segments than a `UInt32` can index.
    case tooManySegments(Int)
    /// A checked `UInt64` sum of ciphertext sizes overflowed.
    case byteCountOverflow
    /// The lane's snapshot sequence would wrap.
    case sequenceOverflow
    /// Internal invariant: a group ended up with no segment at all.
    case emptyGroup
    case captureBudgetExceeded(
        dimension: HydrangeaProjectHistoryBudgetDimension,
        limit: UInt64,
        observedAtLeast: UInt64)
}

public enum HydrangeaAnchorRefError: Error, Sendable, Equatable {
    /// The session ID can't be embedded in a ref name safely (§7.4 hardening). Never thrown for
    /// an ID Nucleic itself minted — those are UUIDs.
    case unsafeSessionID
}

/// The owner-side Hydrangea producer (docs/HYDRANGEA_SHARDING.md §6): captures a live session
/// worktree's uncommitted state (two trees, D10), the branch history origin doesn't have, and
/// the agent CLI's native transcript — as thin incremental packs / byte segments, sharded into
/// the local `HydrangeaShardStore`. Mirrors NEVER produce; one instance per host drives all
/// enrolled projects.
///
/// Chain state (previous anchor commits, sequence numbers) is derived from the store's heads
/// and manifests rather than a parallel table, so producer restarts can't desync from what was
/// actually persisted.
///
/// Every git op here is read-only against *user-visible* state: the session's real index is
/// only read (`write-tree` runs on a validated copy of it, never on the index itself), the
/// worktree tree is built through a throwaway `GIT_INDEX_FILE`,
/// and the anchor commits live under hidden `refs/nucleic/hydrangea/*` refs that porcelain never
/// shows. The §16 producer test pins this (porcelain + HEAD + index checksum unchanged).
public actor HydrangeaSnapshotter {
    /// What the producer needs to know about one enrolled session — resolved by the caller
    /// (`AppStore`), which owns session/project state; the snapshotter never reaches into it.
    public struct SessionContext: Sendable {
        public let sessionID: String
        public let worktreePath: String
        public let branch: String
        /// The session's fork anchor, preserved verbatim into manifests.
        public let baseSHA: String?
        public let project: HydrangeaManifest.ProjectRef
        public let ownerDeviceID: String
        /// The resuscitation-fence stamp (spec §10); bumped by ownership transfer, never here.
        public let ownerGeneration: UInt64

        public init(
            sessionID: String, worktreePath: String, branch: String, baseSHA: String?,
            project: HydrangeaManifest.ProjectRef, ownerDeviceID: String, ownerGeneration: UInt64
        ) {
            self.sessionID = sessionID
            self.worktreePath = worktreePath
            self.branch = branch
            self.baseSHA = baseSHA
            self.project = project
            self.ownerDeviceID = ownerDeviceID
            self.ownerGeneration = ownerGeneration
        }
    }

    public enum Outcome: Sendable, Equatable {
        /// Nothing dirty — record a no-op, apply cadence backoff.
        case clean
        /// Dirty-check fired but both trees match the previous snapshot — backoff.
        case identical
        /// The branch tip moved mid-snapshot (a ship raced us) — abort; the tip-move trigger
        /// (§6.6) re-enters.
        case abortedTipMoved
        /// The session was retired (archived/deleted) mid-snapshot — abort before anchoring or
        /// persisting, so a straggling pass can't resurrect the refs the retire just dropped or
        /// leave a chain link pointing at objects it just made reclaimable.
        case abortedSessionRetired
        case snapshotted(manifestID: String)
    }

    private let git: GitRunner
    private let store: HydrangeaShardStore
    private let keyProvider: HydrangeaShardStore.KeyProvider
    private let dualRefMaintenanceActivated: Bool
    private let newScratchIndexNameActivated: Bool
    /// Where session-history compaction judgements persist (``HydrangeaCompactionLedger``); nil
    /// keeps them in memory for this snapshotter's life only.
    private let compactionLedgerURL: URL?

    /// Per-session retire counter (§7.3 rule 6). `dropAnchorRefs` bumps it; a capture that read
    /// an older value aborts rather than re-anchoring. Deliberately a counter and not a
    /// "retired" flag, and deliberately never cleared: nothing has to reset it, so there is no
    /// stale-flag path where an un-archived session silently stops snapshotting forever.
    private var retireEpoch: [String: UInt64] = [:]

    /// §10 Stage 2a producer cadence: how many worktree manifests one segment may hold before the
    /// next capture is cut parentless. Counted in *manifests*, never in wall time — a session that
    /// snapshots twice a day and one that snapshots twice a minute both get a self-contained
    /// restore point every 32 manifests, and the segment walk that measures it is bounded by this
    /// number rather than by how long a chain has been running. Worktree stream only.
    static let checkpointSegmentDepth = 32

    /// Fixed plumbing identity (§6.1): snapshot commits are never shown, never pushed, and
    /// must not ride the user's identity or the Managed-Git signing path.
    private static let identityEnv: [String: String] = [
        "GIT_AUTHOR_NAME": "Nucleic Hydrangea",
        "GIT_AUTHOR_EMAIL": "hydrangea@nucleic.local",
        "GIT_COMMITTER_NAME": "Nucleic Hydrangea",
        "GIT_COMMITTER_EMAIL": "hydrangea@nucleic.local",
    ]

    public init(
        git: GitRunner = GitRunner(), store: HydrangeaShardStore,
        keyProvider: @escaping HydrangeaShardStore.KeyProvider,
        dualRefMaintenanceActivated: Bool = HydrangeaSnapshotRefMigration.dualMaintenanceActivated,
        newScratchIndexNameActivated: Bool = HydrangeaScratchIndexMigration.newNameActivated,
        compactionLedgerURL: URL? = nil
    ) {
        self.git = git
        self.store = store
        self.keyProvider = keyProvider
        self.dualRefMaintenanceActivated = dualRefMaintenanceActivated
        self.newScratchIndexNameActivated = newScratchIndexNameActivated
        self.compactionLedgerURL = compactionLedgerURL
    }

    // MARK: - worktreeSnapshot (§6.1)

    /// The session's current retire counter — the baseline a multi-step producer pass reads at
    /// *its own* entry and hands back to ``snapshotWorktree(_:expectedEpoch:)``. A pass that does
    /// other awaited work first (session-branch history, for one) would otherwise take its
    /// baseline here, after that work, and so treat a retire that landed during it as "already
    /// accounted for" and capture normally. Read-only; every mutation is `dropAnchorRefs`'.
    func currentRetireEpoch(sessionID: String) -> UInt64 { retireEpoch[sessionID, default: 0] }

    /// One producer tick for one session worktree. The caller gates scheduling (cadence,
    /// transfer/integrate quiesce); this performs the capture pipeline unconditionally.
    ///
    /// `expectedEpoch` is the retire baseline every abort check below compares against. Pass the
    /// value ``currentRetireEpoch(sessionID:)`` returned at the *caller's* entry when the caller
    /// awaits anything before getting here; the default reads it fresh, which is right for a
    /// caller whose first act is this call.
    public func snapshotWorktree(
        _ context: SessionContext, expectedEpoch: UInt64? = nil
    ) async throws -> Outcome {
        // Preserve the retire baseline at this operation's entry, before acquiring the store lease.
        let epoch = expectedEpoch ?? retireEpoch[context.sessionID, default: 0]
        return try await store.withProjectActivity(project: context.project.uuid) { [self] in
            try await snapshotWorktreeWithActivity(context, expectedEpoch: epoch)
        }
    }

    private func snapshotWorktreeWithActivity(
        _ context: SessionContext, expectedEpoch: UInt64
    ) async throws -> Outcome {
        // Read before the first suspension point, so it is atomic against a `dropAnchorRefs`
        // that lands while this pass is in flight (both run on this actor, which interleaves
        // only at awaits). Re-checked immediately before the anchor write below.
        let epoch = expectedEpoch
        let wt = context.worktreePath
        let projectUUID = context.project.uuid
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        let crypto = HydrangeaCrypto(projectKey: key)

        // 1. Dirty check — cheap, always first.
        // h3-sdk-fix-10 (R9-5): one line per changed path; 256 MiB (≈ 4 million paths)
        let porcelain = try await git.checked(
            ["status", "--porcelain", "--no-renames"], in: wt, outputLimit: 256 << 20)

        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: context.sessionID)
        // The head as *state*, read before the fast paths below. One cached-map read: the anchor
        // probe and every git call it gates stay behind the `.clean` return, so an idle session
        // costs what it always did.
        let previousHead = await store.heads(projectUUID: projectUUID)[streamKey]

        // §10 Stage 2a checkpoint trigger 1 of 3 — `forceInitial`. A head this producer could
        // advance whose retention is absent or of an unrecognised vocabulary is a chain nobody has
        // ever checkpointed: what it keeps reachable for restore is *unknown*, which is precisely
        // what holds full-mode GC readiness at arm's length. Cut a checkpoint now — and
        // deliberately even when the worktree is clean or its trees are unchanged, because a quiet
        // session never reaches a path that produces anything, so waiting for one would leave the
        // chain unknown indefinitely. One-shot by construction: the head written below carries a
        // recognised assertion, so the next tick sees a known chain and takes the fast paths again.
        let legacyChainHead =
            previousHead.map {
                $0.ownerGeneration <= context.ownerGeneration
                    && $0.retention?.v != HydrangeaHeadRetention.version
            } ?? false
        if porcelain.isEmpty && !legacyChainHead { return .clean }

        // Every worktree head this producer writes from here on carries a retention assertion, and
        // the ledger is where that assertion comes from — so adopt or verify it before any decision
        // that depends on it, and let a failure throw rather than guess. A pass that cannot read
        // the ledger writes no head at all (`HydrangeaService.produce` swallows the throw as a
        // no-op tick and backs off), which is the ordering this design rests on: a severed chain
        // must never become visible before the root it severed is durable. Adoption audits the
        // project's existing heads once; later ticks hit the cache.
        _ = try await store.ensureRetentionLedger(project: projectUUID)

        // Previous snapshot in this chain (nil at chain start / after a generation bump).
        let previous = try await latestManifest(
            key: streamKey, writerDeviceID: context.ownerDeviceID,
            generation: context.ownerGeneration)

        // Can we still build on it? Archive drops this session's anchor refs (§7.3 rule 6), so
        // the repo's own `git gc` may since have reclaimed the commits the previous manifest
        // names. If the chat is later un-archived, `-p prev` and `^prev` would then fail every
        // tick — and `HydrangeaService.produce` swallows the throw as `.clean`, so the session
        // would silently never snapshot again. Probe instead and restart the chain when they're
        // gone: no parent commits, no negatives, `parentManifest: nil`, which is exactly the
        // native-transcript rebase restart below and a boundary the restore walk already stops
        // at. `snapshotSeq` still continues, and the restart pack keeps `^branchTip`, so it
        // stays thin against the history stream (the D1 coupling) and restores on its own.
        // Costs one non-incremental worktree pack, once. The common un-archive-soon case pays
        // nothing: git's default `gc.pruneExpire` is two weeks, so the objects are usually
        // still there and the chain simply continues.
        let chainCandidate = try await previousAnchorsExist(previous, in: wt) ? previous : nil

        // Checkpoint triggers 2 and 3. `severed`: the probe above — or a generation bump, or a
        // previous manifest this store can no longer open — already forces a parentless restart,
        // and those go through the retained-root transaction now rather than a bare head advance;
        // routing them there is what makes the segment they cut loose survivable. `periodic`: the
        // segment under the previous manifest has reached the cadence, so cut a fresh
        // self-contained one before it grows any deeper.
        let severed = chainCandidate == nil && previousHead != nil
        var periodic = false
        if chainCandidate != nil {
            periodic =
                try await segmentDepth(from: previous, projectUUID: projectUUID)
                >= Self.checkpointSegmentDepth
        }
        let isCheckpoint = legacyChainHead || severed || periodic

        // A checkpoint *is* a parentless manifest, so dropping the chain here is the whole of the
        // construction: it omits the previous wt/idx commit parents and their `^` negatives below,
        // and nothing else. The `-p branchTip` parent and the `^branchTip` negative stay, so the
        // pack is the complete current worktree and index delta against the branch tip and no
        // larger — self-contained *within this stream*, conditional on the history stream that
        // independently ships the tip (the D1 coupling). Never a repository-sized standalone pack.
        // It also carries the identical-trees fast path with it: `chain` is nil, so the `.identical`
        // return below cannot fire on a tick that owes a checkpoint.
        let chain = isCheckpoint ? nil : chainCandidate

        // The assertion the new head travels with, resolved before the long capture below so the
        // tail between the last retire re-check and the head advance stays exactly as tight as it
        // was. This is the *base*: what this stream already advertises. A chained advance carries
        // it forward unchanged — dropping it would read as "nothing is pinned here" and license
        // deleting the very roots an earlier checkpoint promised to keep. A checkpoint adds the
        // head it displaces to it, but only at head-construction time below: the successor a
        // severed root is pinned against is the new manifest, whose id does not exist yet.
        let retention = await advertisedRetention(key: streamKey, previousHead: previousHead)

        // 2-3. Both trees, through the shared routine the root-checkout capture also uses. The
        //    session policy is the persistent per-session scratch index and the deliberate
        //    unmerged-index single-tree fallback; the root policy differs on both counts.
        //
        //    The branch tip is resolved *before* the trees are built because it is the scratch
        //    index's seed. That is the only ordering change from when this block was inline, and
        //    it strictly widens the window the tip-move guard below covers: a ship that races us
        //    is now caught in more interleavings, never fewer.
        let branchTip = try await git.checked(
            ["rev-parse", "refs/heads/\(context.branch)"], in: wt)
        let trees = try await buildTwoTreeSnapshot(
            worktree: wt, seedTip: branchTip, policy: .persistentSession)
        let indexTree = trees.indexTree
        let indexUnavailable = trees.indexUnavailable
        let worktreeTree = trees.worktreeTree

        // Abort if a ship raced us and moved the tip mid-capture.
        let tipNow = try await git.checked(["rev-parse", "refs/heads/\(context.branch)"], in: wt)
        guard tipNow == branchTip else { return .abortedTipMoved }

        // 4. Skip identical trees. Keyed on `chain`, not `previous`: after a chain restart the
        //    trees legitimately still match, but the anchor is gone and must be re-established.
        if let chain, chain.manifest.worktreeTreeSHA == worktreeTree,
            chain.manifest.indexTreeSHA == indexTree
        {
            return .identical
        }

        // 5. Hidden anchor commits + refs (objects stay reachable across repo `git gc`;
        //    stable negatives for thin packs; invisible to porcelain).
        let seq = (previous?.manifest.snapshotSeq ?? 0) + 1
        let env = Self.identityEnv
        var wtArgs = ["-c", "commit.gpgsign=false", "commit-tree", worktreeTree]
        if let prev = chain?.manifest.wtCommitSHA { wtArgs += ["-p", prev] }
        wtArgs += ["-p", branchTip, "-m", "hydrangea wt snapshot seq=\(seq)"]
        let wtCommit = try await git.checked(wtArgs, in: wt, env: env)

        var idxCommit: String?
        if let indexTree {
            var idxArgs = ["-c", "commit.gpgsign=false", "commit-tree", indexTree]
            if let prev = chain?.manifest.idxCommitSHA { idxArgs += ["-p", prev] }
            idxArgs += ["-m", "hydrangea idx snapshot seq=\(seq)"]
            idxCommit = try await git.checked(idxArgs, in: wt, env: env)
        }
        // Abort if a retire (archive/delete) landed while we were capturing. Its `dropAnchorRefs`
        // has already run, so anchoring now would resurrect refs for a session being put away and
        // re-pin the objects the drop just made reclaimable. Returning here is before both the
        // anchor write and the persist below, so the chain never gains a link to a commit the
        // retire doomed. Same shape, same place, as the tip-move guard above.
        guard retireEpoch[context.sessionID, default: 0] == epoch else {
            return .abortedSessionRetired
        }
        try await updateAnchorRefs(
            sessionID: context.sessionID, wtCommit: wtCommit, idxCommit: idxCommit,
            repoPath: wt)

        // The guard above is necessary but not sufficient: `updateAnchorRefs` itself suspends, so
        // a retire can land *inside* it and the write would then resurrect the refs the drop just
        // removed. Pre-checking can never close that — the window is the update's own suspension —
        // so compensate instead, which works because `dropAnchorRefs` bumps the epoch BEFORE it
        // deletes. Enumerate the interleavings against that ordering:
        //   • retire's delete ran BEFORE our update: its bump necessarily ran earlier still, so it
        //     is visible here and we delete the refs we just resurrected.
        //   • retire's delete has NOT run yet: it is still ahead of us and removes what we wrote.
        //   • retire's bump landed but this pass is somewhere between — the check sees the new
        //     epoch either way, and a redundant delete is a no-op.
        // No interleaving leaves the refs resurrected, and none persists a manifest.
        guard retireEpoch[context.sessionID, default: 0] == epoch else {
            try? await deleteAnchorRefs(sessionID: context.sessionID, repoPath: wt)
            return .abortedSessionRetired
        }

        // 6. Thin incremental pack: exactly the new objects. The `^branchTip` negative is safe
        //    because the history stream (§6.6) independently shards the tip's objects — the D1
        //    coupling that makes both streams mandatory.
        var revs = [wtCommit]
        if let idxCommit { revs.append(idxCommit) }
        if let prev = chain?.manifest.wtCommitSHA { revs.append("^\(prev)") }
        if let prev = chain?.manifest.idxCommitSHA { revs.append("^\(prev)") }
        revs.append("^\(branchTip)")
        let pack = try await packObjects(revs: revs, in: wt)

        // 7. Shard + manifest + head.
        let shards = try await HydrangeaPayload.shard(
            pack, projectUUID: projectUUID, crypto: crypto, store: store)
        let manifest = HydrangeaManifest(
            project: context.project, stream: .worktreeSnapshot, sessionID: context.sessionID,
            branch: context.branch, baseSHA: context.baseSHA,
            ownerDeviceID: context.ownerDeviceID, ownerGeneration: context.ownerGeneration,
            snapshotSeq: seq, parentManifest: chain?.id, branchTipSHA: branchTip,
            wtCommitSHA: wtCommit, worktreeTreeSHA: worktreeTree, idxCommitSHA: idxCommit,
            indexTreeSHA: indexTree, indexUnavailable: indexUnavailable, payloadKind: .gitPack,
            shards: shards, createdAtMs: Self.nowMs())
        // Last re-check, immediately before the chain gains a link: the pack/shard work above
        // suspends for a long time, and a retire landing in it has already deleted the anchors.
        // Persisting now would leave a manifest whose `wtCommitSHA`/`idxCommitSHA` name commits
        // nothing pins — a doomed chain link the next capture would try to build on. Aborting
        // here leaves at worst orphaned shard bytes. The GC planner identifies and reports those
        // bytes; deletion waits for the owner to activate orphan-only mode. The
        // `previousAnchorsExist` probe restarts the chain if those objects really did go away.
        guard retireEpoch[context.sessionID, default: 0] == epoch else {
            try? await deleteAnchorRefs(sessionID: context.sessionID, repoPath: wt)
            return .abortedSessionRetired
        }
        // `persist` is two suspensions, not one — store the manifest, then announce the head — so
        // the guard above cannot cover both. Split them and re-check in between, because the two
        // halves fail differently: a stored manifest nobody points at is inert — it is not a head,
        // no chain names it, and restore, which walks heads, never reaches it; if a successor
        // somehow did reach it, the `previousAnchorsExist` probe finds the anchor objects gone and
        // restarts the chain. An *announced* head is the opposite: it is what replicates, and what
        // a restore of an archived chat would land on.
        //
        // Inert is not the same as deleted. Production now runs the graph planner, which reports
        // this unreachable manifest and its shards after the 48-hour floor. Shipping mode remains
        // report-only; reclamation begins only when the owner activates orphan-only mode. Until
        // then the residue costs storage and nothing else.
        let manifestID = try await putManifest(manifest, crypto: crypto)
        guard retireEpoch[context.sessionID, default: 0] == epoch else {
            try? await deleteAnchorRefs(sessionID: context.sessionID, repoPath: wt)
            return .abortedSessionRetired
        }
        // ACCEPTED RESIDUE: a bump landing after that check but inside `advanceHead` itself still
        // announces one head for an archived session. Closing it needs per-session mutual
        // exclusion between produce and retire — machinery §7.4 deliberately declined — and the
        // residue is bounded and harmless: one valid head can replicate, and when that head is a
        // checkpoint its displaced predecessor is additionally pinned as an `.active` root; both
        // cost storage and nothing else. The refs are still gone, because
        // `dropAnchorRefs` bumps *before* it deletes, so a bump we can see here means its delete
        // runs after the anchor write this pass already did; and any ref residue is collected by
        // the next-launch archived-worktree sweep.
        //
        // A checkpoint's head and the root it severs become durable together or not at all:
        // `advanceHeadWithRetention` writes `retention-roots.json` before `heads.json` and throws
        // rather than proceeding when it cannot, and the throw is propagated for that reason — a
        // severed chain visible as a head while the root it cut loose never reached the ledger is
        // the one state this design exists to prevent, and reporting a failed pass costs a tick.
        // A chained advance keeps the ordinary path, which never stalls replication, but carries
        // its retention now so the assertion does not evaporate between checkpoints — and that
        // set now includes every root an earlier checkpoint severed, so each subsequent head keeps
        // re-advertising them until this producer deliberately drops one.
        let newHead = Self.head(
            manifest, manifestID: manifestID,
            retention: isCheckpoint
                ? Self.checkpointRetention(
                    base: retention, severing: previousHead, successor: manifestID)
                : retention)
        if isCheckpoint {
            try await store.advanceHeadWithRetention(newHead)
        } else {
            try await store.advanceHead(newHead)
        }
        return .snapshotted(manifestID: manifestID)
    }

    // MARK: - Two-tree capture (shared by the session and root-checkout streams)

    /// The pair of trees one capture records: what is staged (built from a validated copy of the
    /// repository's REAL index, which is only read) and what is on disk (built through a scratch
    /// index, so the real one is never written). Both streams record exactly this pair; they differ
    /// only in *which* scratch index the working-file tree goes through and in what an unmerged
    /// (or an unavailable: empty or missing beside a non-empty HEAD) real index means.
    struct TwoTreeSnapshot: Sendable, Equatable {
        /// The staged tree, or nil when the real index is unmerged or unavailable and the policy
        /// tolerates it.
        let indexTree: String?
        /// True only in that tolerated case — restore then stages every change: the index equals
        /// the working-files tree.
        let indexUnavailable: Bool
        /// The working-files tree, built through the policy's scratch index.
        let worktreeTree: String
    }

    /// Which scratch index ``buildTwoTreeSnapshot(worktree:seedTip:policy:)`` builds the
    /// working-file tree through, and how strict it is about an unmerged real index.
    enum TwoTreeIndexPolicy: Sendable, Equatable {
        /// The persistent per-session scratch index, reused tick after tick for its stat cache,
        /// and the deliberate single-tree fallback: an unmerged real index still captures working
        /// files, and restore stages every change: the index equals the working-files tree. (The
        /// index round records an empty or missing index beside a non-empty HEAD the same way.)
        /// This is the session stream's long-standing
        /// behavior and is preserved verbatim.
        case persistentSession
        /// A throwaway index created for this one observation and deleted with its `.lock` on
        /// every exit path. It has no stat cache, so `add -A` re-reads and re-hashes the whole
        /// tree — which is the point: two observations built this way share neither the file nor
        /// the cache, so agreement between them is real evidence and not a cached echo. An
        /// unmerged real index is a refusal here, because a root capture that silently dropped
        /// the staged half would be an inexact record of the user's checkout.
        case freshValidation
        /// The persistent per-*project* root-probe index: one file, reused tick after tick, kept
        /// strictly apart from the session indexes above so a session capture and a root probe can
        /// never converge one index against two different worktrees. It exists to answer a single
        /// question cheaply — *has anything moved since the last tick?* — and its stat cache is
        /// what makes that answer cost a stat per file instead of a re-hash of the checkout.
        /// Refuses an unmerged index exactly as `.freshValidation` does: a probe that answered
        /// "nothing moved" about a tree the real capture would refuse is worse than no probe.
        case persistentRootProbe
    }

    /// How many `.freshValidation` tree builds this instance has performed — the whole-checkout
    /// re-hash the root probe exists to avoid. Read by tests, which is the only honest way to
    /// assert that a quiet project did not re-hash itself: wall-clock timing on a small fixture
    /// measures nothing.
    public private(set) var freshValidationTreeBuilds = 0

    /// The last root probe this launch took, per project. In-memory and per-launch on purpose: a
    /// probe is evidence about a moment, and a new process has no business trusting one it did not
    /// take itself. So the first tick after a restart pays for a full observation, and every quiet
    /// tick after it does not.
    private var rootProbes: [UUID: RootObservation] = [:]

    /// Forget probe observations for projects no longer in the caller's admitted inventory.
    func forgetRootProbes(notIn retained: Set<UUID>) {
        rootProbes = rootProbes.filter { retained.contains($0.key) }
    }

    /// Build both trees for `worktree`. `seedTip` seeds a scratch index that does not exist yet;
    /// an existing persistent index is converged by `add -A` regardless of what it held, so the
    /// seed only matters on the first tick (and on every fresh-validation observation, which is
    /// always a first tick by construction).
    ///
    /// The index round: the staged tree comes from ``stagedTreeFromCopy(worktree:seedTip:)``, `write-tree` on a copy of
    /// the real index whose bytes were checked first; the real index is only read, never written or locked. A real
    /// index that cannot be read whole and intact throws (nothing is recorded). A MISSING real index beside a non-empty
    /// HEAD tree, and an empty staged tree beside a non-empty HEAD tree and a non-empty working-files tree
    /// (``HydrangeaStagedTree/standsForUnavailableIndex(staged:worktree:headTree:)``), are "index unavailable" for the
    /// session (`indexTree` nil, `indexUnavailable` true, exactly as an unmerged index) and a refusal for the root
    /// policies (an ordinary `GitError`), never an empty staged state. A missing index on an empty HEAD tree is the empty
    /// tree, git's own meaning of it.
    private func buildTwoTreeSnapshot(
        worktree wt: String, seedTip: String, policy: TwoTreeIndexPolicy
    ) async throws -> TwoTreeSnapshot {
        try Self.requireOwnGitEntry(wt)   // review SF5: no capture of the repository above `wt`
        #if DEBUG
        let keepsEmptyStagedTree = Self.testKeepsEmptyStagedTree
        #else
        let keepsEmptyStagedTree = false
        #endif
        // Index tree from a checked COPY of the real index (the real one is only read).
        var indexUnavailable = false
        var indexTree: String?
        switch try await stagedTreeFromCopy(worktree: wt, seedTip: seedTip) {
        case .tree(let tree):
            indexTree = tree
        case .unmerged:
            guard policy == .persistentSession else {
                throw HydrangeaProjectCaptureError.ineligible(.unmergedIndex)
            }
            indexUnavailable = true  // capture working files anyway; restore stages every change
        case .missingIndex:
            // No index file on three reads: never handed to `write-tree` (git would print the empty tree and CREATE
            // an empty index at that path). Beside a non-empty HEAD tree it is "unavailable", never "empty".
            let headTree = try await git.checked(
                ["rev-parse", "--verify", "--end-of-options", "\(seedTip)^{tree}"], in: wt)
            if !HydrangeaStagedTree.isEmptyTree(headTree), !keepsEmptyStagedTree {
                guard policy == .persistentSession else {
                    throw GitError.commandFailed(
                        command: "git write-tree", status: 0,
                        stderr: "hydrangea: the index is missing beside a non-empty HEAD\n")
                }
                indexUnavailable = true
            } else {
                guard let empty = HydrangeaStagedTree.emptyTree(forObjectIDHexLength: seedTip.utf8.count) else {
                    throw GitError.commandFailed(
                        command: "git write-tree", status: 128, stderr: "hydrangea: unknown object format\n")
                }
                indexTree = empty
            }
        }

        // Worktree tree via a scratch index — never touch the real index. The session's scratch
        // index is PERSISTENT (one file per session, in the worktree's own git dir, so
        // `git worktree remove` reclaims it): a throwaway index re-seeded from `seedTip` each
        // tick had no stat cache, so `add -A` re-read and re-hashed every tracked and untracked
        // byte of the worktree — minutes of CPU/disk per tick on a multi-GB checkout, which blew
        // GitRunner's wall-clock bound under load and turned the cadence into a kill/retry storm
        // (2026-08-03 canary). Reusing the index makes each tick incremental: only files whose
        // stat changed since the last tick are re-hashed. Correctness is unchanged — `add -A`
        // converges the index to the worktree's current contents (including deletions) no matter
        // what state the index starts in, so the seed is only needed once, when the file doesn't
        // exist yet. A `.freshValidation` observation deliberately pays that full re-hash.
        //
        // H3 (review MF1): every scratch index lives in the package's own folder
        // (`HostGitSDKProfile.scratchIndexPath`), never under the repository, whose git directory the agent
        // writes. One file per git directory and purpose: the session's and the root probe's persist (their
        // stat cache), a fresh validation gets a unique name. Review SF5: the `.git` entry must be at the
        // working directory itself; git's walk upward never picks a capture's repository.
        let scratchIndex: String
        switch policy {
        case .persistentSession: scratchIndex = try await scratchIndexPath(worktree: wt)
        case .persistentRootProbe: scratchIndex = try await scratchIndexPath(worktree: wt, purpose: "root-probe")
        case .freshValidation:
            freshValidationTreeBuilds += 1
            scratchIndex = try await scratchIndexPath(worktree: wt, purpose: "validation")
        }
        defer {
            if policy == .freshValidation {
                try? FileManager.default.removeItem(atPath: scratchIndex)
                try? FileManager.default.removeItem(atPath: scratchIndex + ".lock")
            }
        }
        // This actor is the scratch index's only writer and ticks are serial, so a lock file
        // present now is a leftover from a killed tick (git removes it on SIGTERM, but not
        // SIGKILL) — swept here so one killed tick can't wedge every later one.
        try? FileManager.default.removeItem(atPath: scratchIndex + ".lock")
        let scratchEnv = ["GIT_INDEX_FILE": scratchIndex]
        if !FileManager.default.fileExists(atPath: scratchIndex) {
            try await git.checked(["read-tree", seedTip], in: wt, env: scratchEnv)
        }
        try await GeneratedOutputGuard.stageAll(in: wt, git: git, env: scratchEnv)
        let worktreeTree = try await git.checked(["write-tree"], in: wt, env: scratchEnv)

        // The index round (D-IDX-3, D-IDX-4): an index that exists, passed the checks and holds no entry, beside a
        // non-empty HEAD tree and a non-empty working-files tree, is the shape an emptied index leaves: "unavailable"
        // for the session, a refusal for the root policies. An empty index beside an empty work tree, or on an empty
        // HEAD tree, is recorded as it is.
        if let staged = indexTree, HydrangeaStagedTree.isEmptyTree(staged), !keepsEmptyStagedTree {
            let headTree = try await git.checked(
                ["rev-parse", "--verify", "--end-of-options", "\(seedTip)^{tree}"], in: wt)
            if HydrangeaStagedTree.standsForUnavailableIndex(
                staged: staged, worktree: worktreeTree, headTree: headTree)
            {
                guard policy == .persistentSession else {
                    throw GitError.commandFailed(
                        command: "git write-tree", status: 0,
                        stderr: "hydrangea: the index is empty beside a non-empty HEAD and work tree\n")
                }
                indexTree = nil
                indexUnavailable = true
            }
        }
        return TwoTreeSnapshot(
            indexTree: indexTree, indexUnavailable: indexUnavailable, worktreeTree: worktreeTree)
    }

    /// What ``stagedTreeFromCopy(worktree:seedTip:)`` found in the real index.
    private enum StagedSource {
        /// `write-tree` of the checked copy.
        case tree(String)
        /// The index holds unmerged entries (the policy decides, as before the index round).
        case unmerged
        /// No index file on all three reads (nothing was copied, `write-tree` did not run).
        case missingIndex
    }

    /// The staged tree from a checked copy of `wt`'s real index (the index round, D-IDX-1 and D-IDX-2). The real index
    /// `<git directory>/index` is only read, through one descriptor, by ``HydrangeaStagedTree/readIndex(atPath:hashLength:)``
    /// (no lock, no write); exactly the bytes that passed its checks are written to a NEW file in the package's own
    /// folder (`HostGitSDKProfile.scratchIndexPath`, purpose `staged`, a fresh name per capture: two captures of chats
    /// sharing one worktree can interleave) and `write-tree` runs with `GIT_INDEX_FILE` naming that file, which exists
    /// and holds those bytes when git opens it. The copy and its `.lock` are removed on every exit. No extra process: the
    /// git directory comes from the runner's own in-process resolver, the object format from the length of the seed
    /// tip, a full object id git printed for this repository (40 hex digits SHA-1, 64 SHA-256).
    ///
    /// Throws when the real index cannot be read whole and intact (a torn, changing, damaged, oversized or non-regular
    /// file), and when `write-tree` fails or prints anything on its standard error, exit 0 included (git does not check an
    /// index's trailing hash and reports most damage that way). The call's environment is
    /// ``stagedWriteTreeEnvironment(copy:)``: the copy and every git trace variable off, so an inherited `GIT_TRACE=1` cannot
    /// make an honest capture throw.
    private func stagedTreeFromCopy(worktree wt: String, seedTip: String) async throws -> StagedSource {
        guard case .success(let found?) = HostGitHardening.location(cwd: wt, args: ["write-tree"]) else {
            throw HostGitSDKRefusal.profileUnavailable
        }
        let realIndex = found.gitDirectory + "/index"
        let hashLength = seedTip.utf8.count == 40 ? 20 : seedTip.utf8.count == 64 ? 32 : 0
        guard hashLength != 0 else {
            throw GitError.commandFailed(
                command: "git write-tree", status: 128, stderr: "hydrangea: unknown object format\n")
        }
        guard case .bytes(let bytes) = try await HydrangeaStagedTree.readIndex(
            atPath: realIndex, hashLength: hashLength)
        else { return .missingIndex }
        guard let copy = HostGitSDKProfile.scratchIndexPath(gitDirectory: found.gitDirectory, purpose: "staged") else {
            throw HostGitSDKRefusal.profileUnavailable
        }
        defer {
            try? FileManager.default.removeItem(atPath: copy)
            try? FileManager.default.removeItem(atPath: copy + ".lock")
        }
        try HydrangeaStagedTree.writeCopy(bytes, to: copy)
        #if DEBUG
        if let hook = Self.testAfterStagedCopy { await hook(realIndex, copy) }
        #endif
        let result = try await git.run(["write-tree"], in: wt, env: Self.stagedWriteTreeEnvironment(copy: copy))
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.ok, stderr.isEmpty {
            return .tree(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if !result.ok, result.stderr.contains("unmerged") { return .unmerged }
        throw GitError.commandFailed(command: "git write-tree", status: result.status, stderr: result.stderr)
    }

    /// The git trace switches (`GIT_TRACE*`, `GIT_TRACE2*`): each prints trace lines on standard error with exit 0.
    private static let gitTraceSwitches = [
        "GIT_TRACE", "GIT_TRACE2", "GIT_TRACE2_EVENT", "GIT_TRACE2_PERF", "GIT_TRACE_PERFORMANCE", "GIT_TRACE_SETUP",
        "GIT_TRACE_PACK_ACCESS", "GIT_TRACE_PACKET", "GIT_TRACE_REFS", "GIT_TRACE_SHALLOW", "GIT_TRACE_FSMONITOR",
        "GIT_TRACE_CURL",
    ]

    /// The environment of the one `write-tree` call on the copy at `copy`: `GIT_INDEX_FILE` naming the copy, and every
    /// trace switch of ``gitTraceSwitches`` set to `"0"` (off). The call's rule is "exit 0 and an empty standard error"
    /// (git prints trace lines on standard error with exit 0 for a process that inherited a trace variable, and every
    /// capture would then throw), so no trace variable may reach it. The runner merges the caller's values over the
    /// inherited ones for a located, profiled call and locks none of these keys there (`HostGitHardening.prepare`:
    /// inherited, then the locked keys, then the caller's, then the locked keys again; `trace2Disabled` is locked only
    /// for an inert or an unlocated call), so these values win. Internal so the tests can read it.
    static func stagedWriteTreeEnvironment(copy: String) -> [String: String] {
        var environment = ["GIT_INDEX_FILE": copy]
        for name in gitTraceSwitches { environment[name] = "0" }
        return environment
    }

    #if DEBUG
    /// Tests only (the index round): runs after the staged copy is written and before `write-tree` reads it, with the
    /// real index's path and the copy's. Task-local.
    @TaskLocal static var testAfterStagedCopy: (@Sendable (_ realIndex: String, _ copy: String) async -> Void)? = nil

    /// Tests only (the index round): records an empty or missing index as the empty staged tree, as an app older than
    /// the index round did, so a test can make such a snapshot and restore it. Task-local.
    @TaskLocal static var testKeepsEmptyStagedTree: Bool = false
    #endif

    // MARK: - Root checkout (nil-session worktreeSnapshot)

    /// One root-checkout capture as the lane now records it.
    public struct RootCheckout: Sendable, Equatable {
        public let manifestID: String
        public let head: HydrangeaHead
        /// Short branch name, exactly as `git symbolic-ref --quiet --short HEAD` reported it.
        public let branch: String
        public let tipSHA: String
    }

    public enum RootCheckoutOutcome: Sendable, Equatable {
        /// The lane's current manifest already records this exact branch, tip and both trees, so
        /// nothing was written. Still pin-worthy: see the reasoning at the fast path below.
        case unchanged(RootCheckout)
        case captured(RootCheckout)
        /// The two independent observations disagreed — the checkout moved under the capture.
        /// Nothing is stored and no head advances; the caller retries the whole barrier.
        case unstable
    }

    public struct PreparedRootCheckout: Sendable, Equatable {
        public let checkout: RootCheckout
    }

    public enum PreparedRootCheckoutOutcome: Sendable, Equatable {
        case unstable
        case unchanged(RootCheckout)
        case prepared(PreparedRootCheckout)
    }

    /// Capture the project's registered root checkout as the nil-session `worktreeSnapshot` lane,
    /// under the exact capture barrier of the materialization design: every observation the
    /// capture rests on is made twice, through independent scratch indexes, and a disagreement
    /// throws the capture away rather than publishing a torn tree.
    ///
    /// `rootPath` is the project's registered root and nothing else — never a session worktree
    /// inferred from the same project. Typed refusals (`detachedHEAD`, `operationInProgress`,
    /// `unmergedIndex`, `notGitWorktree`, `bareRepository`) surface as
    /// ``HydrangeaProjectCaptureError``; the service owns the admission, enrolment, owner and key
    /// half of the same barrier.
    ///
    /// Callers must NOT already hold the project activity lease — this takes it, exactly as
    /// ``snapshotProjectHistoryGroup(project:sessionID:repoPath:ref:ownerDeviceID:ownerGeneration:keyGeneration:reseed:)``
    /// does.
    ///
    /// `exact` refuses the stat-cached change probe's verdict and makes the two fresh observations
    /// unconditionally. The periodic pass leaves it false — that is the whole point of the probe —
    /// and the dispatch barrier sets it, because a pin promises a *specific* working tree to
    /// another device and must not rest an `unchanged` on a stat cache.
    public func captureStableRootCheckout(
        project: HydrangeaManifest.ProjectRef, rootPath: String, ownerDeviceID: String,
        ownerGeneration: UInt64, keyGeneration: UInt64? = nil, exact: Bool = false
    ) async throws -> RootCheckoutOutcome {
        try await store.withProjectActivity(project: project.uuid) { [self] in
            switch try await captureStableRootCheckoutWithActivity(
                project: project, rootPath: rootPath, ownerDeviceID: ownerDeviceID,
                ownerGeneration: ownerGeneration, keyGeneration: keyGeneration, exact: exact,
                forceCheckpoint: false)
            {
            case .unstable:
                return .unstable
            case .unchanged(let checkout):
                return .unchanged(checkout)
            case .prepared(let prepared):
                let storedKey = HydrangeaStoredHeadKey(head: prepared.checkout.head)
                let hadPrevious = try await store.strictWriterHeads(projectUUID: project.uuid)[
                    storedKey] != nil
                if hadPrevious,
                    prepared.checkout.head.retention?.v == HydrangeaHeadRetention.version,
                    try await store.manifest(
                        id: prepared.checkout.manifestID,
                        projectUUID: project.uuid)?.parentManifest == nil
                {
                    try await store.advanceHeadWithRetention(prepared.checkout.head)
                } else {
                    try await store.advanceHead(prepared.checkout.head)
                }
                return .captured(prepared.checkout)
            }
        }
    }

    package func prepareStableRootCheckout(
        project: HydrangeaManifest.ProjectRef, rootPath: String, ownerDeviceID: String,
        ownerGeneration: UInt64, keyGeneration: UInt64? = nil, exact: Bool,
        forceCheckpoint: Bool
    ) async throws -> PreparedRootCheckoutOutcome {
        try await store.withProjectActivity(project: project.uuid) { [self] in
            try await captureStableRootCheckoutWithActivity(
                project: project, rootPath: rootPath, ownerDeviceID: ownerDeviceID,
                ownerGeneration: ownerGeneration, keyGeneration: keyGeneration, exact: exact,
                forceCheckpoint: forceCheckpoint)
        }
    }

    private func captureStableRootCheckoutWithActivity(
        project: HydrangeaManifest.ProjectRef, rootPath: String, ownerDeviceID: String,
        ownerGeneration: UInt64, keyGeneration: UInt64?, exact: Bool, forceCheckpoint: Bool
    ) async throws -> PreparedRootCheckoutOutcome {
        let projectUUID = project.uuid
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        let normalizedKeyGeneration = keyGeneration ?? 1

        // Barrier step 1, the half git answers. `"true"`/`"false"` here are git's own output
        // values, not Hydrangea vocabulary.
        // h3-sdk-int-4 (assigned correction two), h3-sdk-fix-7: the reads without the profile are bounded by the
        // runner's cap for reads without the profile (`HostGitHardening.unprofiledReadTimeout`); a timeout throws
        // `HostGitSDKRefusal.readTimedOut` (not "not a worktree").
        let insideResult = try await git.run(
            ["rev-parse", "--is-inside-work-tree"], in: rootPath, timeout: HostGitHardening.unprofiledReadTimeout)
        guard insideResult.ok,
            insideResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        else { throw HydrangeaProjectCaptureError.ineligible(.notGitWorktree) }
        let bare = try await git.checked(
            ["rev-parse", "--is-bare-repository"], in: rootPath, timeout: HostGitHardening.unprofiledReadTimeout)
        guard bare == "false" else {
            throw HydrangeaProjectCaptureError.ineligible(.bareRepository)
        }
        // Step 3's path half: THIS root's own git directory. A linked worktree's `.git` is a
        // pointer file, and its in-progress operation markers and scratch indexes live in the
        // directory that file names — not in the shared repository root.
        guard let gitDirectory = HydrangeaGitWorktreeStateProbe.gitDirectory(
            ofWorktree: rootPath)
        else { throw HydrangeaProjectCaptureError.ineligible(.notGitWorktree) }

        // Steps 2-6, through the persistent stat-cached index: the change probe. This runs *before*
        // the observations the publish rests on because those are `.freshValidation` — no stat
        // cache, so `add -A` re-reads and re-hashes every tracked and untracked byte. Running them
        // unconditionally meant a project nobody had touched in a week re-hashed its entire
        // multi-gigabyte checkout twice every cadence interval, forever, to conclude what a few
        // thousand `stat` calls conclude here: nothing moved.
        //
        // Note what the probe does *not* do: it cannot authorize a capture. Everything below the
        // fast path is unreached unless the probe found a change, and once reached, the two
        // independent fresh observations run exactly as they always have.
        let probe = try await observeRootState(
            rootPath: rootPath, gitDirectory: gitDirectory, seedTip: nil,
            policy: .persistentRootProbe)
        let previousProbe = rootProbes[projectUUID]
        rootProbes[projectUUID] = probe

        // Lane state, read the same way the session stream reads its own.
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: nil)
        let storedKey = HydrangeaStoredHeadKey(
            streamKey: streamKey, writerDeviceID: ownerDeviceID)
        _ = try await store.ensureRetentionLedger(project: projectUUID)
        let previousHead = try await store.strictWriterHeads(projectUUID: projectUUID)[storedKey]
        let laneHead = try await latestManifest(
            key: streamKey, writerDeviceID: ownerDeviceID, generation: ownerGeneration)
        // A head sealed under a different key generation is a different lane: nothing of it may be
        // extended or negated from here. Same rule the segmented history producer applies.
        let lane = (laneHead?.manifest.keyGeneration ?? 1) == normalizedKeyGeneration
            ? laneHead : nil

        // Unchanged: the lane's current manifest already records exactly this branch, tip and both
        // trees, *and* nothing has moved since the probe this launch last took. Deliberately
        // stricter than the session stream's tree-only comparison, so an unchanged root is still a
        // faithful answer to "what is checked out here".
        //
        // This is not a weaker guarantee than the two-observation barrier below, it is the same
        // one: the stored manifest's trees were themselves published only after two independent
        // observations agreed, and the probe is a third, present-tense observation that agrees
        // with them. What the barrier rules out is a tree that moved *during* a capture; two
        // agreeing observations separated by the whole life of the manifest rule out strictly more
        // than two separated by one pack.
        //
        // `quiet` is what keeps the probe's stat cache out of that argument. A probe that differs
        // from the one before it — or the first probe of a launch, which has nothing to differ
        // from — falls through to the fresh observations, so the cache is only ever trusted to
        // confirm a state it already reported once and that the lane independently records.
        let quiet = !exact && !forceCheckpoint && previousProbe == probe
        let anchorsIntact = try await previousAnchorsExist(lane, in: rootPath)
        if quiet, anchorsIntact, let lane, let previousHead, previousHead.manifestID == lane.id,
            lane.manifest.branch == probe.branch, lane.manifest.branchTipSHA == probe.tipSHA,
            lane.manifest.worktreeTreeSHA == probe.worktreeTree,
            lane.manifest.indexTreeSHA == probe.indexTree
        {
            return .unchanged(
                RootCheckout(
                    manifestID: lane.id, head: previousHead, branch: probe.branch,
                    tipSHA: probe.tipSHA))
        }

        // Steps 2-6: the first complete observation, through an index with no stat cache.
        let first = try await observeRootState(
            rootPath: rootPath, gitDirectory: gitDirectory, seedTip: nil)
        // A publish rests on the fresh observations alone, so the probe must not outlive the one
        // this capture is about to make: remembering `first` (which the second will confirm) is
        // what lets the *next* tick compare like with like.
        rootProbes[projectUUID] = first
        // The fresh observation may disagree with the probe — a tree that moved between them, or a
        // stat cache that was stale. Either way the lane may now already record this exact state,
        // in which case there is nothing to pack.
        if !forceCheckpoint, anchorsIntact, let lane, let previousHead,
            previousHead.manifestID == lane.id,
            lane.manifest.branch == first.branch, lane.manifest.branchTipSHA == first.tipSHA,
            lane.manifest.worktreeTreeSHA == first.worktreeTree,
            lane.manifest.indexTreeSHA == first.indexTree
        {
            return .unchanged(
                RootCheckout(
                    manifestID: lane.id, head: previousHead, branch: first.branch,
                    tipSHA: first.tipSHA))
        }

        // Chain/checkpoint decisions, identical in shape to the session stream's: a chain whose
        // anchor commits the repository's own `git gc` has reclaimed cannot be built on, a head
        // with no recognised retention assertion has never been checkpointed, and a segment that
        // has reached the cadence is cut before it grows deeper. One root capture is one snapshot
        // group, so `segmentDepth` counting manifests *is* counting groups.
        let chainCandidate = anchorsIntact ? lane : nil
        let legacyChainHead =
            previousHead.map {
                $0.ownerGeneration <= ownerGeneration
                    && $0.retention?.v != HydrangeaHeadRetention.version
            } ?? false
        let severed = chainCandidate == nil && previousHead != nil
        var periodic = false
        if chainCandidate != nil {
            periodic =
                try await segmentDepth(from: lane, projectUUID: projectUUID)
                >= Self.checkpointSegmentDepth
        }
        let isCheckpoint = forceCheckpoint || legacyChainHead || severed || periodic
        let chain = isCheckpoint ? nil : chainCandidate
        let retention = await rootAdvertisedRetention(
            storedKey: storedKey, previousHead: previousHead)

        // Step 7: anchor commits, then the thin pack against the branch tip. Root history is
        // produced before the root checkout, so `^tip` is a negative the restoring side provably
        // holds — the same D1 coupling the session stream rides.
        let seq = (laneHead?.manifest.snapshotSeq ?? 0) + 1
        let env = Self.identityEnv
        var wtArgs = ["-c", "commit.gpgsign=false", "commit-tree", first.worktreeTree]
        if let prev = chain?.manifest.wtCommitSHA { wtArgs += ["-p", prev] }
        wtArgs += ["-p", first.tipSHA, "-m", "hydrangea root wt snapshot seq=\(seq)"]
        let wtCommit = try await git.checked(wtArgs, in: rootPath, env: env)

        var idxArgs = ["-c", "commit.gpgsign=false", "commit-tree", first.indexTree]
        if let prev = chain?.manifest.idxCommitSHA { idxArgs += ["-p", prev] }
        idxArgs += ["-m", "hydrangea root idx snapshot seq=\(seq)"]
        let idxCommit = try await git.checked(idxArgs, in: rootPath, env: env)

        try await updateRootCheckoutAnchors(
            projectUUID: projectUUID, wtCommit: wtCommit, idxCommit: idxCommit,
            repoPath: rootPath)

        var revs = [wtCommit, idxCommit]
        if let prev = chain?.manifest.wtCommitSHA { revs.append("^\(prev)") }
        if let prev = chain?.manifest.idxCommitSHA { revs.append("^\(prev)") }
        revs.append("^\(first.tipSHA)")
        let pack = try await packObjects(revs: revs, in: rootPath)

        // Step 8: the second, independent observation. Scratch index B is seeded from the tip the
        // first observation captured, so a moved tip shows up as a tip mismatch rather than as an
        // unexplained tree difference. Nothing above this point has been stored or announced.
        let second = try await observeRootState(
            rootPath: rootPath, gitDirectory: gitDirectory, seedTip: first.tipSHA)
        guard second == first else { return .unstable }

        // Step 10: persist under the exact local writer epoch.
        let shards = try await HydrangeaPayload.shard(
            pack, projectUUID: projectUUID, crypto: crypto, store: store)
        let manifest = HydrangeaManifest(
            project: project, stream: .worktreeSnapshot, sessionID: nil, branch: first.branch,
            ownerDeviceID: ownerDeviceID, ownerGeneration: ownerGeneration, snapshotSeq: seq,
            parentManifest: chain?.id, branchTipSHA: first.tipSHA, wtCommitSHA: wtCommit,
            worktreeTreeSHA: first.worktreeTree, idxCommitSHA: idxCommit,
            indexTreeSHA: first.indexTree, payloadKind: .gitPack, shards: shards,
            createdAtMs: Self.nowMs(), keyGeneration: keyGeneration)
        let manifestID = try await putManifest(manifest, crypto: crypto)
        // Built from the manifest's own head, never from the retention-only helper the session
        // stream uses: this lane is writer-discriminated, so dropping `ownerDeviceID` or
        // `keyGeneration` here would publish into a keyless lane beside the writer's own.
        let base = manifest.head(manifestID: manifestID)
        let newHead = HydrangeaHead(
            key: base.key, manifestID: base.manifestID, ownerGeneration: base.ownerGeneration,
            snapshotSeq: base.snapshotSeq, keyMissing: base.keyMissing,
            retention: isCheckpoint
                ? Self.checkpointRetention(
                    base: retention, severing: previousHead, successor: manifestID)
                : retention,
            ownerDeviceID: base.ownerDeviceID, keyGeneration: base.keyGeneration)
        return .prepared(
            PreparedRootCheckout(
                checkout: RootCheckout(
                manifestID: manifestID, head: newHead, branch: first.branch,
                tipSHA: first.tipSHA)))
    }

    /// Everything two independent passes must agree on before a root capture may be persisted.
    /// Operation markers and unmerged entries are deliberately absent: they are *refusals*, not
    /// comparisons — a capture never proceeds far enough to compare them.
    private struct RootObservation: Equatable {
        let branch: String
        let tipSHA: String
        /// Digest of the raw `status --porcelain=v2 --no-renames --untracked-files=all` bytes.
        let porcelainDigest: String
        /// The staged tree. Never nil: an unmerged real index is refused before this is built.
        let indexTree: String
        /// Digest of the real index file's bytes, taken after `write-tree` (on the validated copy)
        /// completed.
        let indexFileDigest: String
        /// The working-files tree, built through a fresh throwaway index.
        let worktreeTree: String
    }

    /// One complete root observation — barrier steps 2 through 6, in that order. `seedTip` seeds
    /// the fresh scratch index; nil means "seed from the tip this observation just resolved",
    /// which is right for the first observation and wrong for the second (which must be seeded
    /// from the first's tip so a moved tip is reported as a tip mismatch).
    ///
    /// `policy` is `.freshValidation` for the two observations a publish rests on and
    /// `.persistentRootProbe` for the cheap change probe that decides whether to make them. The
    /// steps are identical either way — same refusals, same fields, in the same order — because
    /// the probe has to be able to stand in for an observation in the one place it is trusted:
    /// deciding that nothing has changed.
    private func observeRootState(
        rootPath: String, gitDirectory: String, seedTip: String?,
        policy: TwoTreeIndexPolicy = .freshValidation
    ) async throws -> RootObservation {
        // Step 2. A failed symbolic ref is a detached HEAD; a branch is never fabricated.
        let branchResult = try await git.run(
            ["symbolic-ref", "--quiet", "--short", "HEAD"], in: rootPath)
        let branch = branchResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard branchResult.ok, !branch.isEmpty else {
            throw HydrangeaProjectCaptureError.ineligible(.detachedHEAD)
        }
        let tipSHA = try await git.checked(["rev-parse", "HEAD"], in: rootPath)

        // Step 3. Mid-flight multi-step operations make the working tree a record of git's
        // scratch state rather than of the user's work.
        if let operation = HydrangeaGitWorktreeStateProbe.operationInProgress(
            atGitDirectory: gitDirectory)
        {
            throw HydrangeaProjectCaptureError.ineligible(
                .operationInProgress(operation.rawValue))
        }

        // Step 4. Root exactness never collapses stage 1/2/3 entries into one.
        let unmerged = try await git.checked(["ls-files", "-u"], in: rootPath)
        guard unmerged.isEmpty else {
            throw HydrangeaProjectCaptureError.ineligible(.unmergedIndex)
        }

        // Steps 5 and 6. Porcelain bytes first (`GIT_OPTIONAL_LOCKS=0`: it no longer refreshes the
        // real index), then both trees, then the real index file's digest — which is what "after
        // `write-tree` has completed" requires. Nothing in between touches the real index: the
        // staged tree's `write-tree` runs on a validated copy, the scratch work entirely under
        // `GIT_INDEX_FILE`.
        let porcelainDigest = try await rootPorcelainDigest(rootPath: rootPath)
        let trees = try await buildTwoTreeSnapshot(
            worktree: rootPath, seedTip: seedTip ?? tipSHA, policy: policy)
        guard let indexTree = trees.indexTree, !trees.indexUnavailable else {
            throw HydrangeaProjectCaptureError.ineligible(.unmergedIndex)
        }
        let indexPath = try await git.checked(
            ["rev-parse", "--path-format=absolute", "--git-path", "index"], in: rootPath,
            timeout: HostGitHardening.unprofiledReadTimeout)
        let indexBytes = (try? Data(contentsOf: URL(fileURLWithPath: indexPath))) ?? Data()

        return RootObservation(
            branch: branch, tipSHA: tipSHA, porcelainDigest: porcelainDigest,
            indexTree: indexTree, indexFileDigest: HydrangeaCrypto.blobID(indexBytes),
            worktreeTree: trees.worktreeTree)
    }

    /// The porcelain v2 bytes, hashed rather than held: an untracked-files=all listing of a large
    /// checkout is arbitrarily long, and only equality between two observations is ever asked.
    private func rootPorcelainDigest(rootPath: String) async throws -> String {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-root-status-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        // h3-sdk-fix-9 (S8-1): the listing is read back whole below, so it is limited to what memory may hold for it:
        // 256 MiB, about 2.5 million paths at a hundred bytes a line (an untracked `? <path>` line is shorter, a changed
        // `1 XY …` line about 110 bytes plus the path). Past it the runner refuses and the observation fails (thrown).
        let result = try await git.runRedirected(
            ["status", "--porcelain=v2", "--no-renames", "--untracked-files=all"],
            in: rootPath, stdoutFile: file, outputLimit: 256 << 20)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git status --porcelain=v2 --no-renames --untracked-files=all",
                status: result.status, stderr: result.stderr)
        }
        return HydrangeaCrypto.blobID((try? Data(contentsOf: file)) ?? Data())
    }

    /// The root lane's anchor refs, scoped by canonical uppercase project UUID. The UUID scoping
    /// is load-bearing: two separately registered linked worktrees of one repository share an
    /// object database, so an unscoped name would have each overwrite the other's anchor.
    ///
    /// Deliberately not routed through ``isSafeAnchorRefComponent(_:)``: that helper exists to
    /// contain caller-supplied *session IDs*, and neither component here is caller-supplied —
    /// `"root-checkout"` is a literal and `UUID.uuidString` is canonical uppercase hex by
    /// construction.
    private static let rootCheckoutAnchorComponent = "root-checkout"

    private func legacyRootCheckoutAnchorRef(
        projectUUID: UUID, leaf: HydrangeaAnchorRefLeaf
    ) -> String {
        "refs/nucleic/carbon/\(Self.rootCheckoutAnchorComponent)/\(projectUUID.uuidString)/"
            + leaf.rawValue
    }

    private func currentRootCheckoutAnchorRef(
        projectUUID: UUID, leaf: HydrangeaAnchorRefLeaf
    ) -> String {
        "refs/nucleic/hydrangea/\(Self.rootCheckoutAnchorComponent)/\(projectUUID.uuidString)/"
            + leaf.rawValue
    }

    /// Point the root lane's anchors at this capture's commits. Carbon remains authoritative
    /// during dual maintenance, exactly as for session anchors.
    private func updateRootCheckoutAnchors(
        projectUUID: UUID, wtCommit: String, idxCommit: String, repoPath: String
    ) async throws {
        guard dualRefMaintenanceActivated else {
            try await git.checked(
                [
                    "update-ref",
                    legacyRootCheckoutAnchorRef(projectUUID: projectUUID, leaf: .wt), wtCommit,
                ], in: repoPath)
            try await git.checked(
                [
                    "update-ref",
                    legacyRootCheckoutAnchorRef(projectUUID: projectUUID, leaf: .idx), idxCommit,
                ], in: repoPath)
            return
        }
        try await runAnchorRefTransaction(
            [
                .update(
                    ref: legacyRootCheckoutAnchorRef(projectUUID: projectUUID, leaf: .wt),
                    oid: wtCommit),
                .update(
                    ref: currentRootCheckoutAnchorRef(projectUUID: projectUUID, leaf: .wt),
                    oid: wtCommit),
                .update(
                    ref: legacyRootCheckoutAnchorRef(projectUUID: projectUUID, leaf: .idx),
                    oid: idxCommit),
                .update(
                    ref: currentRootCheckoutAnchorRef(projectUUID: projectUUID, leaf: .idx),
                    oid: idxCommit),
            ], repoPath: repoPath)
    }

    /// ``advertisedRetention(key:previousHead:)`` for a writer-discriminated lane. The stream-key
    /// projection that one uses resolves only when a stream has exactly one page, which is
    /// precisely what a project-scoped stream with several writers does not have.
    private func rootAdvertisedRetention(
        storedKey: HydrangeaStoredHeadKey, previousHead: HydrangeaHead?
    ) async -> HydrangeaHeadRetention {
        if let page = await store.retentionLedger(project: storedKey.streamKey.projectUUID)?[
            storedKey], !page.legacyWriterGap, let rehydrated = page.rehydratedRetention()
        {
            return Self.sortedRetention(rehydrated.retainedRestoreRoots)
        }
        if let declared = previousHead?.retention, declared.v == HydrangeaHeadRetention.version {
            return Self.sortedRetention(declared.retainedRestoreRoots)
        }
        return HydrangeaHeadRetention(retainedRestoreRoots: [])
    }

    // MARK: - history (§6.6)

    /// Produce a history manifest when a branch tip moved. `ref` is a session branch (with
    /// `sessionID` set) or a project base branch / nvrsion trunk (`sessionID == nil` — the
    /// per-project chain, which the §17.4 release fence rides). `originSafeSHA` is the §6.6
    /// negative the caller resolved (nil in paranoid mode / for `localOnly` projects, where
    /// everything reachable ships). Returns nil when the tip is already covered by the chain.
    public func snapshotHistory(
        project: HydrangeaManifest.ProjectRef, sessionID: String?, repoPath: String, ref: String,
        baseSHA: String? = nil, originSafeSHA: String?, ownerDeviceID: String,
        ownerGeneration: UInt64
    ) async throws -> String? {
        try await store.withProjectActivity(project: project.uuid) { [self] in
            try await snapshotHistoryWithActivity(
                project: project, sessionID: sessionID, repoPath: repoPath, ref: ref,
                baseSHA: baseSHA, originSafeSHA: originSafeSHA, ownerDeviceID: ownerDeviceID,
                ownerGeneration: ownerGeneration)
        }
    }

    private func snapshotHistoryWithActivity(
        project: HydrangeaManifest.ProjectRef, sessionID: String?, repoPath: String, ref: String,
        baseSHA: String?, originSafeSHA: String?, ownerDeviceID: String,
        ownerGeneration: UInt64
    ) async throws -> String? {
        let projectUUID = project.uuid
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: sessionID)
        let previous = try await latestManifest(
            key: chainKey, writerDeviceID: ownerDeviceID, generation: ownerGeneration)

        let newTip = try await git.checked(["rev-parse", ref], in: repoPath)
        // Dedup against the newest manifest covering THIS ref: the per-project chain
        // (`sessionID == nil`) interleaves branches — base branches plus the nvrsion trunk
        // (§3.2) — so the immediate previous may be another branch's manifest whose tip
        // legitimately differs while `ref` hasn't moved at all.
        let previousForRef = try await latestManifest(
            forRef: ref, from: previous, projectUUID: projectUUID)
        if previousForRef?.manifest.branchTipSHA == newTip { return nil }

        var revs = [newTip]
        if let prevTip = previous?.manifest.branchTipSHA { revs.append("^\(prevTip)") }
        if let sameRefTip = previousForRef?.manifest.branchTipSHA,
            sameRefTip != previous?.manifest.branchTipSHA
        {
            revs.append("^\(sameRefTip)")  // held by any chain holder; shrinks the pack
        }
        if let originSafeSHA { revs.append("^\(originSafeSHA)") }
        if sessionID != nil {
            for tip in try await projectLaneNegatives(
                projectUUID: projectUUID, ownerDeviceID: ownerDeviceID, repoPath: repoPath)
            where tip != newTip && !revs.contains("^\(tip)") {
                revs.append("^\(tip)")
            }
        }
        let pack = try await packObjects(revs: revs, in: repoPath)

        let shards = try await HydrangeaPayload.shard(
            pack, projectUUID: projectUUID, crypto: crypto, store: store)
        let manifest = HydrangeaManifest(
            project: project, stream: .history, sessionID: sessionID, branch: ref,
            baseSHA: baseSHA, ownerDeviceID: ownerDeviceID, ownerGeneration: ownerGeneration,
            snapshotSeq: (previous?.manifest.snapshotSeq ?? 0) + 1,
            parentManifest: previous?.id, branchTipSHA: newTip, payloadKind: .gitPack,
            shards: shards, createdAtMs: Self.nowMs())
        return try await persist(manifest, crypto: crypto)
    }

    /// Branch tips of this owner's project-history lane, as negatives for a session-history pack.
    ///
    /// Without them a session chain's first pack is bounded only by `originSafeSHA`, and that is
    /// nil for a `localOnly` project or a clone that has never fetched its default branch — so
    /// every new chat re-shipped the entire repository history (measured: ~117 whole-repo packs,
    /// ~120 GB, in one store). Even with an origin, locally merged but unpushed base-branch work
    /// rode along in every chat forked from it. The project lane already holds all of that.
    ///
    /// Sound only while this lane is the one a restore applies ahead of every session chain:
    /// `materializeWorktree` requires the *projected* `(project, history, nil)` head's closure, so
    /// the lane contributes negatives only when that projection is exactly this owner's head. A
    /// tip the repo no longer has is dropped — `pack-objects` refuses an unknown negative.
    ///
    /// The lane is read at *its own* writer generation, not the session chain's: project content
    /// runs on a durable writer epoch that can move past the fixed generation session streams are
    /// written at, and matching on the session's would silently drop every negative after a bump.
    ///
    /// RESIDUAL: a session pack stays thin against the lane tips it was cut against. Should the
    /// lane later be reseeded parentless after a force-rewrite of a promised branch, a tip the
    /// rewrite orphaned is no longer in the lane closure a restore applies. Compaction
    /// (``compactSessionHistory(project:sessionID:repoPath:originSafeSHA:ownerDeviceID:ownerGeneration:minimumSavings:)``)
    /// re-cuts a chain against the lane as it is now, which repairs exactly that case.
    private func projectLaneNegatives(
        projectUUID: UUID, ownerDeviceID: String, repoPath: String
    ) async throws -> [String] {
        let laneKey = HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil)
        let storedKey = HydrangeaStoredHeadKey(streamKey: laneKey, writerDeviceID: ownerDeviceID)
        guard
            let laneHead = try await store.strictWriterHeads(projectUUID: projectUUID)[storedKey],
            let lane = try await latestManifest(
                key: laneKey, writerDeviceID: ownerDeviceID, generation: laneHead.ownerGeneration),
            await store.heads(projectUUID: projectUUID)[laneKey]?.manifestID == lane.id
        else { return [] }
        let branches = try await latestProjectHistoryByBranch(
            projectUUID: projectUUID, laneHead: lane, writerDeviceID: ownerDeviceID,
            ownerGeneration: lane.manifest.ownerGeneration,
            keyGeneration: lane.manifest.keyGeneration ?? 1)
        var tips: [String] = []
        for tip in [lane.manifest.branchTipSHA].compactMap({ $0 }) + branches.branches.map(\.tipSHA)
        where Self.isObjectID(tip) && !tips.contains(tip) {
            let present = try? await git.run(
                ["cat-file", "-e", "\(tip)^{commit}"], in: repoPath)
            if present?.ok == true { tips.append(tip) }
        }
        return tips
    }

    // MARK: - Session history compaction

    /// Savings below which a compaction is not worth a new pack plus a mesh-wide re-fetch.
    public static let historyCompactionMinimumSavings: UInt64 = 64 << 20
    /// Smallest fixed-size-cut chain worth re-cutting into content-defined shards. A few shards
    /// share too little with anything for the re-fetch to pay.
    public static let historyRechunkMinimumBytes: UInt64 = 8 << 20
    /// Longest chain a compaction walks; a deeper one is left alone rather than walked unbounded.
    static let historyCompactionMaxDepth = 4096

    public struct HistoryCompaction: Sendable, Equatable {
        public let manifestID: String
        /// Summed shard bytes of the chain the new head supersedes: once every holder's orphan GC
        /// has run, this is what the mesh stops storing, less `addedBytes`.
        public let supersededBytes: UInt64
        public let packBytes: UInt64
        /// The re-cut pack's shard bytes the store did not already hold. Content-defined shards
        /// a sibling chain already carries cost nothing, so this can be far below `packBytes`.
        public let addedBytes: UInt64
        /// Whether the chain was cut by the fixed-size slicer older builds used, so the new head
        /// is (also) a re-cut into content-defined shards.
        public let rechunked: Bool
    }

    /// Why a compaction left a chain as it was. Surfaced so a chain that never shrinks can be
    /// told apart from one never offered — the two looked identical while ~80 GB sat unreclaimed.
    public enum HistoryCompactionDecline: Sendable, Equatable, CustomStringConvertible {
        /// This owner has no head for the chain at this generation: nothing of ours to re-cut.
        case noOwnedHead
        /// Already found not worth re-cutting at this head this launch.
        case alreadyDeclined
        /// Another compaction or retirement of this session is running.
        case inFlight
        /// The chain was deleted (``retireSessionStreams(project:sessionID:ownerDeviceID:ownerGeneration:)``).
        case retired
        /// The owned head is not the one this store projects — a newer writer has moved it.
        case notProjectedHead
        /// The head records no tip to pack towards.
        case noTip
        /// A link belongs to another stream, session or payload kind, or records a malformed tip.
        case foreignLink
        /// The chain runs deeper than ``historyCompactionMaxDepth`` or names a parent this store
        /// does not hold.
        case unwalkable
        /// The whole chain is smaller than the minimum saving.
        case belowMinimum(supersededBytes: UInt64)
        /// Neither origin nor the project lane supplies anything the chain carries.
        case noNegatives(supersededBytes: UInt64)
        /// The re-cut would not save enough: the shards it adds to the store come too close to
        /// the chain shards it frees — the chain's content is its own.
        case insufficientSavings(freedBytes: UInt64, addedBytes: UInt64)
        /// ``HydrangeaCompactionEstimator`` judged, from the manifests alone and before anything was
        /// staged, that no pass could clear the savings floor. `expectedMaxNetBytes` is the most the
        /// chain was expected to net (its own distinct bytes under the exact rule).
        case estimated(expectedMaxNetBytes: UInt64, chainBytes: UInt64)
        /// The pass was asked not to stage (`allowStaging: false`, the sweep's footprint gate) and
        /// this chain needs staging. Not remembered: it is judged when staging is allowed.
        case deferred

        public var description: String {
            switch self {
            case .noOwnedHead: "no-owned-head"
            case .alreadyDeclined: "already-declined"
            case .inFlight: "in-flight"
            case .retired: "retired"
            case .notProjectedHead: "not-projected-head"
            case .noTip: "no-tip"
            case .foreignLink: "foreign-link"
            case .unwalkable: "unwalkable"
            case .belowMinimum(let superseded): "below-minimum superseded=\(superseded)"
            case .noNegatives(let superseded): "no-negatives superseded=\(superseded)"
            case .insufficientSavings(let freed, let added):
                "insufficient-savings freed=\(freed) added=\(added)"
            case .estimated(let expected, let chain):
                "estimated expectedMaxNet=\(expected) chain=\(chain)"
            case .deferred: "deferred"
            }
        }

        /// Whether the decline says something about the chain worth logging, rather than being a
        /// repeat or not our chain at all.
        public var isNoteworthy: Bool {
            switch self {
            case .noOwnedHead, .alreadyDeclined, .deferred: false
            default: true
            }
        }

        /// A decline that is a steady-state answer rather than an event: the chain is simply below
        /// the savings floor, and every new head of a chain that stays small repeats it. Worth a
        /// line now and then (rate-limited by the caller), not one per head.
        public var isRoutine: Bool {
            if case .belowMinimum = self { return true }
            return false
        }
    }

    public enum HistoryCompactionOutcome: Sendable, Equatable {
        case compacted(HistoryCompaction)
        case declined(HistoryCompactionDecline)

        public var compaction: HistoryCompaction? {
            if case .compacted(let compaction) = self { compaction } else { nil }
        }
    }

    /// What was judged about each session's chain head, and what real passes measured: an idle
    /// session is judged at most once per head (a lane-dependent verdict also lapses after seven
    /// days), across launches when ``compactionLedgerURL`` is set. Loaded on first use.
    private var compactionLedger = HydrangeaCompactionLedger()
    private var compactionLedgerLoaded = false

    private func loadedCompactionLedger() -> HydrangeaCompactionLedger {
        if !compactionLedgerLoaded {
            compactionLedgerLoaded = true
            if let url = compactionLedgerURL { compactionLedger = .load(from: url) }
        }
        return compactionLedger
    }

    /// Apply `change` to the ledger and persist it. A failed write loses only the memory of the
    /// judgement, so it is not an error.
    private func updateCompactionLedger(_ change: (inout HydrangeaCompactionLedger) -> Void) {
        _ = loadedCompactionLedger()
        change(&compactionLedger)
        if let url = compactionLedgerURL { compactionLedger.save(to: url) }
    }

    /// Sessions with a compaction or retirement running. Both write the session's next head from
    /// the one they read, across awaits on this actor, so two at once cut the same chain twice and
    /// the loser's pack is written only to be refused as stale — 1.4 GB once, when Clean Up and the
    /// background sweep overlapped. Keyed by project and session.
    private var sessionStreamsInFlight: Set<HydrangeaStreamKey> = []

    private static func inFlightKey(projectUUID: UUID, sessionID: String) -> HydrangeaStreamKey {
        HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: sessionID)
    }

    /// Replace a session's history chain with one parentless manifest cut against the project lane.
    ///
    /// Chains cut before ``projectLaneNegatives(projectUUID:ownerDeviceID:repoPath:)`` existed
    /// open with a whole-repository pack, and every later link only adds to it — a chat that made
    /// one commit still costs the mesh the full history, for as long as its heads are kept. This
    /// re-cuts the chain losslessly: every tip the chain ever shipped is a positive, so the new
    /// pack reaches everything the old packs did, minus only what the projected project lane (and
    /// origin, exactly as ``snapshotHistory`` already assumes) supplies to any restore ahead of
    /// the session chain. The worktree stream's `^branchTip` packs therefore keep their bases.
    ///
    /// The new manifest continues the chain's `snapshotSeq` without a parent — the same restart
    /// shape as a worktree checkpoint — so the superseded manifests fall out of every head's
    /// closure and orphan-only GC reclaims them on each holder. `advanceHead` fences this against
    /// a concurrent producer pass: whichever lands second is refused as stale and nothing is lost.
    ///
    /// Declines (with the reason) unless this owner's chain is the projected head, the lane or
    /// origin contributes a negative, and the saving clears `minimumSavings`; and while another
    /// compaction or retirement of the session is running. Throws on store or git failures. A tip
    /// the repository no longer has is re-read from the chain's own packs
    /// (``stageChainObjects(_:positives:crypto:repoPath:)``) rather than failing the pack.
    ///
    /// Every decision about a head is recorded in the ``HydrangeaCompactionLedger`` and honoured
    /// until the chain moves past it; before anything is staged, ``HydrangeaCompactionEstimator``
    /// declines a chain no pass could pay for. `allowStaging: false` judges from the ledger, the
    /// size floor and the estimate only, and answers `.declined(.deferred)` (not remembered) for a
    /// chain that would need staging. `nowMs` is the ledger's clock (tests).
    public func compactSessionHistory(
        project: HydrangeaManifest.ProjectRef, sessionID: String, repoPath: String,
        originSafeSHA: String?, ownerDeviceID: String, ownerGeneration: UInt64,
        minimumSavings: UInt64 = historyCompactionMinimumSavings,
        allowStaging: Bool = true, nowMs: UInt64? = nil
    ) async throws -> HistoryCompactionOutcome {
        let flight = Self.inFlightKey(projectUUID: project.uuid, sessionID: sessionID)
        guard sessionStreamsInFlight.insert(flight).inserted else { return .declined(.inFlight) }
        defer { sessionStreamsInFlight.remove(flight) }
        return try await store.withProjectActivity(project: project.uuid) { [self] in
            try await compactSessionHistoryWithActivity(
                project: project, sessionID: sessionID, repoPath: repoPath,
                originSafeSHA: originSafeSHA, ownerDeviceID: ownerDeviceID,
                ownerGeneration: ownerGeneration, minimumSavings: minimumSavings,
                allowStaging: allowStaging, nowMs: nowMs ?? Self.nowMs())
        }
    }

    private func compactSessionHistoryWithActivity(
        project: HydrangeaManifest.ProjectRef, sessionID: String, repoPath: String,
        originSafeSHA: String?, ownerDeviceID: String, ownerGeneration: UInt64,
        minimumSavings: UInt64, allowStaging: Bool, nowMs: UInt64
    ) async throws -> HistoryCompactionOutcome {
        let projectUUID = project.uuid
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: sessionID)
        guard
            let head = try await latestManifest(
                key: chainKey, writerDeviceID: ownerDeviceID, generation: ownerGeneration)
        else { return .declined(.noOwnedHead) }
        guard
            loadedCompactionLedger().standingJudgement(
                projectUUID: projectUUID, sessionID: sessionID, head: head.id, nowMs: nowMs) == nil
        else {
            return .declined(.alreadyDeclined)
        }
        // Every decline below is a property of this head (and, for the lane-dependent ones, of the
        // lane at the time), so it is remembered against it, durably.
        func decline(
            _ reason: HistoryCompactionDecline, as judged: HydrangeaCompactionJudgementReason,
            chainBytes: UInt64 = 0, freed: UInt64? = nil, added: UInt64? = nil
        ) -> HistoryCompactionOutcome {
            updateCompactionLedger {
                $0.record(
                    HydrangeaCompactionJudgementRecord(
                        head: head.id, seq: head.manifest.snapshotSeq, reason: judged,
                        judgedAtMs: nowMs, chainBytes: chainBytes, freedBytes: freed,
                        addedBytes: added),
                    projectUUID: projectUUID, sessionID: sessionID)
            }
            return .declined(reason)
        }
        guard !Self.isRetiredStream(head.manifest) else { return decline(.retired, as: .retired) }
        guard await store.heads(projectUUID: projectUUID)[chainKey]?.manifestID == head.id else {
            // Not remembered: projection can change without this owner's head moving.
            return .declined(.notProjectedHead)
        }
        guard let tip = head.manifest.branchTipSHA, Self.isObjectID(tip) else {
            return decline(.noTip, as: .noTip)
        }

        var positives = [tip]
        var supersededBytes: UInt64 = 0
        var chainShards: [String: UInt64] = [:]
        var rechunk = false
        var chain: [HydrangeaManifest] = []
        var cursor: (id: String, manifest: HydrangeaManifest)? = head
        var depth = 0
        while let entry = cursor {
            guard entry.manifest.stream == .history, entry.manifest.sessionID == sessionID,
                entry.manifest.payloadKind == .gitPack
            else { return decline(.foreignLink, as: .foreignLink) }
            chain.append(entry.manifest)
            supersededBytes += entry.manifest.shards.reduce(0) { $0 + $1.byteCount }
            for shard in entry.manifest.shards { chainShards[shard.id] = shard.byteCount }
            rechunk = rechunk || HydrangeaChunker.isFixedSizeCut(entry.manifest.shards)
            if let chainTip = entry.manifest.branchTipSHA, !positives.contains(chainTip) {
                guard Self.isObjectID(chainTip) else {
                    return decline(.foreignLink, as: .foreignLink)
                }
                positives.append(chainTip)
            }
            depth += 1
            guard let parentID = entry.manifest.parentManifest else { break }
            guard depth < Self.historyCompactionMaxDepth,
                let parent = try await store.manifest(id: parentID, projectUUID: projectUUID)
            else {
                // A missing parent may yet arrive from a peer, so this one is not remembered.
                return .declined(.unwalkable)
            }
            cursor = (parentID, parent)
        }
        // A chain cut by the fixed-size slicer shares no shard with anything cut since, so it is
        // re-cut once however little a pack would drop — the saving is the dedup against sibling
        // chains afterwards, not this chain's own size.
        let floor = rechunk ? min(minimumSavings, Self.historyRechunkMinimumBytes) : minimumSavings
        guard supersededBytes >= floor else {
            return decline(
                .belowMinimum(supersededBytes: supersededBytes), as: .belowMinimum,
                chainBytes: supersededBytes)
        }

        // Before anything is staged: could a pass pay at all? Exact for a chain whose distinct
        // shards are under the floor, statistical (with a probe) otherwise; see
        // ``HydrangeaCompactionEstimator`` for the rules and their error margin.
        let chainDistinctBytes = chainShards.values.reduce(UInt64(0), +)
        let shape = HydrangeaCompactionShape(depth: depth)
        // The probe counter this advances is persisted by the next record, not by the estimate.
        _ = loadedCompactionLedger()
        let estimate = compactionLedger.estimate(
            projectUUID: projectUUID, shape: shape, chainDistinctBytes: chainDistinctBytes,
            minimumSavings: minimumSavings, rechunk: rechunk)
        if case .decline(_, let expected) = estimate {
            return decline(
                .estimated(expectedMaxNetBytes: expected, chainBytes: chainDistinctBytes),
                as: .estimated, chainBytes: chainDistinctBytes)
        }

        // A negative equal to a positive would drop that tip's own commit from the pack; the
        // lane supplies it either way, but the chain keeps its tips self-evident, as capture does.
        var negatives: [String] = []
        for negative in [originSafeSHA].compactMap({ $0 })
            + (try await projectLaneNegatives(
                projectUUID: projectUUID, ownerDeviceID: ownerDeviceID, repoPath: repoPath))
        where !positives.contains(negative) && !negatives.contains(negative) {
            negatives.append(negative)
        }
        guard !negatives.isEmpty || rechunk else {
            return decline(
                .noNegatives(supersededBytes: supersededBytes), as: .noNegatives,
                chainBytes: chainDistinctBytes)
        }
        // From here the pass stages and packs: the expensive part. Held off, not remembered.
        guard allowStaging else { return .declined(.deferred) }

        let crypto = HydrangeaCrypto(projectKey: key)
        let staged = try await stageChainObjects(
            chain, positives: positives, crypto: crypto, repoPath: repoPath)
        defer { if let staged { try? FileManager.default.removeItem(at: staged.directory) } }
        let pack = try await packObjects(
            revs: positives + negatives.map { "^\($0)" }, in: repoPath, env: staged?.env ?? [:])
        let packBytes = UInt64(pack.count)

        // Count what the store would actually gain and lose, not pack against chain: a
        // content-defined shard some sibling chain already holds costs nothing to add. `freed` is
        // an upper bound — a chain shard another head also reaches is not reclaimed.
        let planned = try HydrangeaPayload.plannedShards(pack, crypto: crypto)
        var plannedIDs: Set<String> = []
        var addedBytes: UInt64 = 0
        for shard in planned where plannedIDs.insert(shard.id).inserted {
            if chainShards[shard.id] == nil,
                !(await store.hasShard(id: shard.id, projectUUID: projectUUID))
            {
                addedBytes += shard.byteCount
            }
        }
        let freedBytes = chainShards.reduce(UInt64(0)) {
            plannedIDs.contains($1.key) ? $0 : $0 + $1.value
        }
        // A re-cut of a chain with nothing to drop grows the store by at most the pack's
        // compression jitter, once, in exchange for shards the next chain can share.
        let worthIt =
            rechunk
            ? freedBytes > 0 && addedBytes <= freedBytes + freedBytes / 8
            : addedBytes + minimumSavings <= freedBytes
        // What this real pass measured teaches the estimator (a rechunk has its own test).
        if !rechunk {
            updateCompactionLedger {
                $0.recordSample(
                    projectUUID: projectUUID, shape: shape,
                    chainDistinctBytes: chainDistinctBytes, freedBytes: freedBytes,
                    addedBytes: addedBytes)
            }
        }
        guard worthIt else {
            return decline(
                .insufficientSavings(freedBytes: freedBytes, addedBytes: addedBytes),
                as: .insufficientSavings, chainBytes: chainDistinctBytes, freed: freedBytes,
                added: addedBytes)
        }
        let shards = try await HydrangeaPayload.shard(
            pack, projectUUID: projectUUID, crypto: crypto, store: store)
        let manifest = HydrangeaManifest(
            project: project, stream: .history, sessionID: sessionID,
            branch: head.manifest.branch, baseSHA: head.manifest.baseSHA,
            ownerDeviceID: ownerDeviceID, ownerGeneration: ownerGeneration,
            snapshotSeq: head.manifest.snapshotSeq + 1, parentManifest: nil,
            branchTipSHA: tip, payloadKind: .gitPack, shards: shards,
            createdAtMs: Self.nowMs())
        let id = try await persist(manifest, crypto: crypto)
        // The head just written is thin against the lane by construction: re-packing it would
        // yield the same shards, which is most of what canary 1034's sweep staged and declined.
        // Remembered at the new head, so only a chain that moves past it is judged again.
        let compactedChainBytes = shards.reduce(UInt64(0)) { $0 + $1.byteCount }
        updateCompactionLedger {
            $0.record(
                HydrangeaCompactionJudgementRecord(
                    head: id, seq: manifest.snapshotSeq, reason: .compacted, judgedAtMs: nowMs,
                    chainBytes: compactedChainBytes,
                    freedBytes: freedBytes, addedBytes: addedBytes),
                projectUUID: projectUUID, sessionID: sessionID)
        }
        return .compacted(
            HistoryCompaction(
                manifestID: id, supersededBytes: supersededBytes, packBytes: packBytes,
                addedBytes: addedBytes, rechunked: rechunk))
    }

    // MARK: - Session stream retirement

    /// `branch` of a retired session stream's tombstone. A real session branch is a short name
    /// (`nucleic/...`), never a full ref, so no capture can ever produce this.
    public static let retiredStreamBranch = "refs/nucleic/retired"

    /// The session streams a chat owns, all of which its deletion retires.
    public static let retirableSessionStreams: [HydrangeaStreamKind] = [
        .history, .worktreeSnapshot, .nativeTranscript,
    ]

    /// Whether `manifest` is the tombstone ``retireSessionStreams(project:sessionID:ownerDeviceID:ownerGeneration:)``
    /// writes: parentless, shardless, and on the retired branch.
    public static func isRetiredStream(_ manifest: HydrangeaManifest) -> Bool {
        manifest.sessionID != nil && manifest.branch == retiredStreamBranch
            && manifest.parentManifest == nil && manifest.shards.isEmpty
    }

    /// Delete a session's Hydrangea data: advance each of its streams this owner heads to an empty,
    /// parentless tombstone, so every manifest and shard the chat ever wrote falls out of every
    /// head's closure and orphan-only GC reclaims it — here, and on each peer that adopts the
    /// tombstone heads. Heads replicate monotonically, so a peer holding an older head cannot bring
    /// the chain back, and the tombstone itself is a few hundred bytes.
    ///
    /// Deletion used to retire only the chat's anchor refs, leaving its chains rooted by their heads
    /// for good: ~21 GB of a store where no chat row remained to reach them from.
    ///
    /// A tombstone is an ordinary manifest (the schema is frozen): no tip, no worktree commits, no
    /// shards, which restore already treats as nothing to restore. The worktree stream's head also
    /// declares an empty retention assertion, withdrawing every checkpoint root it pinned.
    ///
    /// Only a stream this owner heads at `ownerGeneration`, and whose projected head is that one, is
    /// retired — never a chain another Mac writes. Idempotent: an already-retired stream is
    /// skipped. Waits out a compaction of the same session rather than racing it for the next seq.
    /// Returns the streams whose heads advanced, for the caller to announce.
    public func retireSessionStreams(
        project: HydrangeaManifest.ProjectRef, sessionID: String, ownerDeviceID: String,
        ownerGeneration: UInt64
    ) async throws -> [HydrangeaStreamKind] {
        let flight = Self.inFlightKey(projectUUID: project.uuid, sessionID: sessionID)
        while !sessionStreamsInFlight.insert(flight).inserted {
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        defer { sessionStreamsInFlight.remove(flight) }
        return try await store.withProjectActivity(project: project.uuid) { [self] in
            guard let key = keyProvider(project.uuid) else {
                throw HydrangeaStoreError.keyMissing(project.uuid)
            }
            let crypto = HydrangeaCrypto(projectKey: key)
            let projected = await store.heads(projectUUID: project.uuid)
            var retired: [HydrangeaStreamKind] = []
            for stream in Self.retirableSessionStreams {
                let streamKey = HydrangeaStreamKey(
                    projectUUID: project.uuid, stream: stream, sessionID: sessionID)
                guard
                    let head = try await latestManifest(
                        key: streamKey, writerDeviceID: ownerDeviceID, generation: ownerGeneration),
                    head.manifest.ownerDeviceID == ownerDeviceID,
                    projected[streamKey]?.manifestID == head.id,
                    !Self.isRetiredStream(head.manifest)
                else { continue }
                let tombstone = HydrangeaManifest(
                    project: project, stream: stream, sessionID: sessionID,
                    branch: Self.retiredStreamBranch, ownerDeviceID: ownerDeviceID,
                    ownerGeneration: ownerGeneration,
                    snapshotSeq: head.manifest.snapshotSeq + 1, parentManifest: nil,
                    payloadKind: head.manifest.payloadKind,
                    segmentOffset: head.manifest.payloadKind == .jsonlSegment ? 0 : nil,
                    shards: [], createdAtMs: Self.nowMs())
                let id = try await putManifest(tombstone, crypto: crypto)
                if stream == .worktreeSnapshot {
                    try await store.advanceHead(
                        Self.head(
                            tombstone, manifestID: id,
                            retention: HydrangeaHeadRetention(retainedRestoreRoots: [])))
                } else {
                    try await advanceHead(tombstone, manifestID: id)
                }
                retired.append(stream)
            }
            return retired
        }
    }

    /// Session IDs in `projectUUID` whose streams this owner heads at `ownerGeneration` (any
    /// generation when nil), not yet retired — every chat whose Hydrangea data this device may
    /// compact or delete.
    ///
    /// The owner is read from each head's manifest rather than the head: session heads are not
    /// writer-discriminated, and a chain another Mac writes must never be re-stamped as ours.
    /// Since the session fence, each chat has its own generation, so the service asks for any:
    /// a head whose manifest is this owner's is at the generation this owner writes.
    public func ownedSessionIDs(
        projectUUID: UUID, ownerDeviceID: String, ownerGeneration: UInt64?
    ) async -> [String] {
        var ids: Set<String> = []
        for (key, head) in await store.heads(projectUUID: projectUUID)
        where Self.retirableSessionStreams.contains(key.stream)
            && (ownerGeneration.map { head.ownerGeneration == $0 } ?? true)
        {
            guard let sessionID = key.sessionID, !ids.contains(sessionID),
                let manifest = try? await store.manifest(
                    id: head.manifestID, projectUUID: projectUUID),
                manifest.ownerDeviceID == ownerDeviceID, !Self.isRetiredStream(manifest)
            else { continue }
            ids.insert(sessionID)
        }
        return ids.sorted()
    }

    /// Stage a chain's own packs where `pack-objects` can read them, when the repository has lost
    /// any of the chain's tips; nil when it still has them all.
    ///
    /// The chains worth compacting are archived chats', and archive retires their anchor refs
    /// (``HydrangeaService/retireSession(_:repoPath:)``) and usually deletes the branch, so the
    /// repo's `git gc` has since dropped the very commits compaction must pack — by design, since
    /// the shard store is their authoritative copy. On a long-lived store that was most chains.
    ///
    /// The packs are indexed into a scratch object directory that the repository backs as an
    /// alternate: `--fix-thin` still completes thin packs from the repo, and `pack-objects` run
    /// with the returned `env` sees the union, but the repository itself never grows by a chain
    /// it has already let go. The caller removes `directory` once the pack is cut.
    private func stageChainObjects(
        _ chain: [HydrangeaManifest], positives: [String], crypto: HydrangeaCrypto,
        repoPath: String
    ) async throws -> (directory: URL, env: [String: String])? {
        var complete = true
        for tip in positives {
            let present = try? await git.run(["cat-file", "-e", "\(tip)^{commit}"], in: repoPath)
            if present?.ok != true { complete = false; break }
        }
        guard !complete else { return nil }
        let common = try await git.run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], in: repoPath,
            timeout: HostGitHardening.unprofiledReadTimeout)
        guard common.ok else {
            throw GitError.commandFailed(
                command: "git rev-parse", status: common.status, stderr: common.stderr)
        }
        let objects = URL(
            fileURLWithPath: common.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            .appendingPathComponent("objects").path
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-compact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("pack"), withIntermediateDirectories: true)
        let env = [
            "GIT_OBJECT_DIRECTORY": directory.path, "GIT_ALTERNATE_OBJECT_DIRECTORIES": objects,
        ]
        let store = self.store
        do {
            // Oldest first, as a restore applies them: a later link's thin pack may delta
            // against objects only an earlier link carried.
            for manifest in chain.reversed() where !manifest.shards.isEmpty {
                let result = try await git.runStreamingInput(
                    ["index-pack", "--fix-thin", "--stdin"], in: repoPath, env: env,
                    timeout: HydrangeaRestore.packStreamIdleTimeout
                ) { sink in
                    try await HydrangeaPayload.decryptedChunks(
                        manifest.shards, projectUUID: manifest.project.uuid,
                        crypto: crypto, store: store
                    ) { chunk in
                        try await sink.write(chunk)
                    }
                }
                guard result.ok else {
                    throw GitError.commandFailed(
                        command: "git index-pack", status: result.status, stderr: result.stderr)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return (directory, env)
    }

    // MARK: - Segmented self-contained project history

    /// One stored capture group: every segment of it, in sorted segment order.
    public struct ProjectHistoryGroup: Sendable, Equatable {
        /// Canonical uppercase UUID shared by every segment of this group.
        public let captureID: String
        /// Full `refs/heads/...` ref this group promises.
        public let ref: String
        public let branchTipSHA: String
        public let coverage: HydrangeaHistoryCoverage
        /// Segment manifest IDs in segment order; the last one is the new lane head.
        public let segmentManifestIDs: [String]
        public let firstSnapshotSeq: UInt64
        public let lastSnapshotSeq: UInt64
        /// Summed ciphertext of every segment (checked).
        public let totalCiphertextBytes: UInt64
        /// Segments whose ciphertext exceeds the relay limit because they hold a single
        /// indivisible object: legal, but reachable only over a direct link.
        public let directLinkRequiredSegments: [UInt32]

        /// The manifest the lane head now names.
        public var headManifestID: String { segmentManifestIDs[segmentManifestIDs.count - 1] }
    }

    public enum ProjectHistoryOutcome: Sendable, Equatable {
        /// The exact lane already represents this ref at this tip and no reseed is owed.
        case unchanged
        case captured(ProjectHistoryGroup)
    }

    public struct PreparedProjectHistoryCapture: Sendable, Equatable {
        public let head: HydrangeaHead
        public let groups: [ProjectHistoryGroup]
        public let branchIndexWriter: HydrangeaHistoryBranchIndex.Writer
    }

    public enum PreparedProjectHistoryCaptureOutcome: Sendable, Equatable {
        case unchanged
        case prepared(PreparedProjectHistoryCapture)
    }

    private final class ProjectHistoryBudgetMeter: @unchecked Sendable {
        let budget: HydrangeaProjectHistoryCaptureBudget
        let startedAt: UInt64
        var traversedObjects: UInt64 = 0
        var expandedObjectBytes: UInt64 = 0
        var ciphertextBytes: UInt64 = 0
        var segments: UInt64 = 0

        init(_ budget: HydrangeaProjectHistoryCaptureBudget) {
            self.budget = budget
            self.startedAt = DispatchTime.now().uptimeNanoseconds
        }

        func remainingSeconds() throws -> TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsedNanos = now >= startedAt ? now - startedAt : 0
            let limitNanos = budget.maxElapsedSeconds.multipliedReportingOverflow(by: 1_000_000_000)
            if limitNanos.overflow || elapsedNanos < limitNanos.partialValue {
                if limitNanos.overflow { return GitRunner.defaultTimeout }
                return max(0.001, Double(limitNanos.partialValue - elapsedNanos) / 1_000_000_000)
            }
            throw elapsedError(elapsedNanos: elapsedNanos)
        }

        func elapsedError(elapsedNanos: UInt64? = nil) -> HydrangeaProjectHistoryError {
            let elapsed = elapsedNanos ?? max(
                DispatchTime.now().uptimeNanoseconds, startedAt) - startedAt
            let roundedUp = elapsed == 0 ? 0 : (elapsed - 1) / 1_000_000_000 + 1
            let crossed = budget.maxElapsedSeconds.addingReportingOverflow(1)
            return .captureBudgetExceeded(
                dimension: .elapsedSeconds, limit: budget.maxElapsedSeconds,
                observedAtLeast: max(roundedUp, crossed.overflow ? UInt64.max : crossed.partialValue))
        }

        func recordObject(expandedBytes: UInt64) throws {
            if expandedBytes > budget.maxSingleObjectBytes {
                throw HydrangeaProjectHistoryError.captureBudgetExceeded(
                    dimension: .singleObjectBytes, limit: budget.maxSingleObjectBytes,
                    observedAtLeast: expandedBytes)
            }
            traversedObjects = try checkedTotal(
                traversedObjects, adding: 1, limit: budget.maxTraversedObjects,
                dimension: .objectCount)
            expandedObjectBytes = try checkedTotal(
                expandedObjectBytes, adding: expandedBytes,
                limit: budget.maxExpandedObjectBytes, dimension: .expandedObjectBytes)
        }

        func recordSegment(ciphertext: UInt64) throws {
            segments = try checkedTotal(
                segments, adding: 1, limit: UInt64(budget.maxSegments), dimension: .segmentCount)
            ciphertextBytes = try checkedTotal(
                ciphertextBytes, adding: ciphertext, limit: budget.maxCiphertextBytes,
                dimension: .ciphertextBytes)
        }

        private func checkedTotal(
            _ current: UInt64, adding value: UInt64, limit: UInt64,
            dimension: HydrangeaProjectHistoryBudgetDimension
        ) throws -> UInt64 {
            let sum = current.addingReportingOverflow(value)
            guard !sum.overflow, sum.partialValue <= limit else {
                throw HydrangeaProjectHistoryError.captureBudgetExceeded(
                    dimension: dimension, limit: limit,
                    observedAtLeast: sum.overflow ? UInt64.max : sum.partialValue)
            }
            return sum.partialValue
        }
    }

    private struct PreparedProjectHistoryGroupState {
        let group: ProjectHistoryGroup
        let head: HydrangeaHead
        let manifest: HydrangeaManifest
        let branchIndexWriter: HydrangeaHistoryBranchIndex.Writer
    }

    /// Capture one project-history group for `ref`: a set of packs each of which indexes on its
    /// own, sharded, stored, and published as **one** head — the group's final segment.
    ///
    /// Project-only by construction. A session's history keeps the origin-safe thin-pack behavior
    /// of ``snapshotHistory(project:sessionID:repoPath:ref:baseSHA:originSafeSHA:ownerDeviceID:ownerGeneration:)``,
    /// so a non-nil `sessionID` is refused here rather than quietly given segmented semantics.
    ///
    /// `reseed` forces `full` coverage (parentless) for a lane that already has a head; a lane
    /// with no head at this generation is a new writer epoch and is always `full`.
    ///
    /// `laneRestarted` says that *this pass* has already restarted the lane (or is about to), so
    /// the unchanged fast path below must not fire for this ref. It is separate from `reseed`
    /// because exactly one ref in a reseeding pass carries the `full`, and every other promised
    /// ref still has to be re-proven against the chain that ref just started: its tip has not
    /// moved, so without this it would be skipped, and the restarted chain would hold nothing
    /// proving it. A pin promises every branch it lists, so one reseed pass has to leave every
    /// promised ref proven — a half-reseeded set is a project that is silently never ready.
    public func snapshotProjectHistoryGroup(
        project: HydrangeaManifest.ProjectRef, sessionID: String?, repoPath: String, ref: String,
        ownerDeviceID: String, ownerGeneration: UInt64, keyGeneration: UInt64? = nil,
        reseed: Bool = false, laneRestarted: Bool = false
    ) async throws -> ProjectHistoryOutcome {
        guard sessionID == nil else { throw HydrangeaProjectHistoryError.sessionScoped }
        return try await store.withProjectActivity(project: project.uuid) { [self] in
            let meter = ProjectHistoryBudgetMeter(.standard)
            let outcome = try await prepareProjectHistoryCaptureWithActivity(
                project: project, repoPath: repoPath, refs: [ref],
                ownerDeviceID: ownerDeviceID, ownerGeneration: ownerGeneration,
                keyGeneration: keyGeneration, reseed: reseed, meter: meter,
                forceCaptureExistingRefs: laneRestarted)
            switch outcome {
            case .unchanged:
                return .unchanged
            case .prepared(let prepared):
                try await store.advanceHead(prepared.head)
                let index = (await store.historyBranchIndex(projectUUID: project.uuid)
                    ?? HydrangeaHistoryBranchIndex(writers: []))
                    .replacing(writer: prepared.branchIndexWriter)
                try await store.replaceHistoryBranchIndex(index, projectUUID: project.uuid)
                guard let group = prepared.groups.last else {
                    throw HydrangeaProjectHistoryError.emptyGroup
                }
                return .captured(group)
            }
        }
    }

    package func prepareProjectHistoryCapture(
        project: HydrangeaManifest.ProjectRef,
        repoPath: String,
        refs: [String],
        ownerDeviceID: String,
        ownerGeneration: UInt64,
        keyGeneration: UInt64? = nil,
        reseed: Bool,
        budget: HydrangeaProjectHistoryCaptureBudget
    ) async throws -> PreparedProjectHistoryCaptureOutcome {
        let meter = ProjectHistoryBudgetMeter(budget)
        return try await withThrowingTaskGroup(
            of: PreparedProjectHistoryCaptureOutcome.self
        ) { group in
            group.addTask { [self] in
                try await store.withProjectActivity(project: project.uuid) { [self] in
                    try await prepareProjectHistoryCaptureWithActivity(
                        project: project, repoPath: repoPath, refs: refs,
                        ownerDeviceID: ownerDeviceID, ownerGeneration: ownerGeneration,
                        keyGeneration: keyGeneration, reseed: reseed, meter: meter,
                        forceCaptureExistingRefs: false)
                }
            }
            group.addTask {
                let seconds = budget.maxElapsedSeconds
                if seconds > UInt64.max / 1_000_000_000 {
                    try await Task.sleep(nanoseconds: UInt64.max)
                } else if seconds > 0 {
                    try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                }
                throw meter.elapsedError()
            }
            guard let first = try await group.next() else {
                throw HydrangeaProjectHistoryError.emptyGroup
            }
            group.cancelAll()
            return first
        }
    }

    private func prepareProjectHistoryCaptureWithActivity(
        project: HydrangeaManifest.ProjectRef, repoPath: String, refs: [String],
        ownerDeviceID: String, ownerGeneration: UInt64, keyGeneration: UInt64?, reseed: Bool,
        meter: ProjectHistoryBudgetMeter, forceCaptureExistingRefs: Bool
    ) async throws -> PreparedProjectHistoryCaptureOutcome {
        if refs.isEmpty {
            if reseed { throw HydrangeaProjectHistoryError.emptyGroup }
            return .unchanged
        }
        let normalizedKeyGeneration = keyGeneration ?? 1
        let chainKey = HydrangeaStreamKey(
            projectUUID: project.uuid, stream: .history, sessionID: nil)
        let durableLaneHead = try await latestManifest(
            key: chainKey, writerDeviceID: ownerDeviceID, generation: ownerGeneration)
        var lane = (durableLaneHead?.manifest.keyGeneration ?? 1) == normalizedKeyGeneration
            ? durableLaneHead : nil
        var branchWriter = try await latestProjectHistoryByBranch(
            projectUUID: project.uuid, laneHead: lane, writerDeviceID: ownerDeviceID,
            ownerGeneration: ownerGeneration, keyGeneration: normalizedKeyGeneration)
        var groups: [ProjectHistoryGroup] = []
        var finalHead: HydrangeaHead?

        for (index, ref) in refs.enumerated() {
            try Task.checkCancellation()
            _ = try meter.remainingSeconds()
            let prepared = try await prepareProjectHistoryGroupWithActivity(
                project: project, repoPath: repoPath, ref: ref,
                ownerDeviceID: ownerDeviceID, ownerGeneration: ownerGeneration,
                keyGeneration: keyGeneration, reseed: reseed && index == 0,
                laneRestarted: forceCaptureExistingRefs || reseed, laneHead: lane,
                durableLaneHead: durableLaneHead, laneBranches: branchWriter, meter: meter)
            guard let prepared else { continue }
            groups.append(prepared.group)
            finalHead = prepared.head
            lane = (prepared.head.manifestID, prepared.manifest)
            branchWriter = prepared.branchIndexWriter
        }
        guard let finalHead else { return .unchanged }
        return .prepared(
            PreparedProjectHistoryCapture(
                head: finalHead, groups: groups, branchIndexWriter: branchWriter))
    }

    private func prepareProjectHistoryGroupWithActivity(
        project: HydrangeaManifest.ProjectRef, repoPath: String, ref: String,
        ownerDeviceID: String, ownerGeneration: UInt64, keyGeneration: UInt64?, reseed: Bool,
        laneRestarted: Bool,
        laneHead: (id: String, manifest: HydrangeaManifest)?,
        durableLaneHead: (id: String, manifest: HydrangeaManifest)?,
        laneBranches: HydrangeaHistoryBranchIndex.Writer,
        meter: ProjectHistoryBudgetMeter
    ) async throws -> PreparedProjectHistoryGroupState? {
        let projectUUID = project.uuid
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        guard HydrangeaHistoryBranchIndex.isFullBranchRef(ref) else {
            throw HydrangeaProjectHistoryError.invalidBranchRef(ref)
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        // Step 1: resolve the tip once, and validate it before it is ever handed to git again.
        let newTip = try await historyChecked(["rev-parse", ref], in: repoPath, meter: meter)
        guard Self.isObjectID(newTip) else {
            throw HydrangeaProjectHistoryError.invalidObjectID(newTip)
        }

        let sameRef = laneBranches.branches.first { $0.ref == ref }
        if !reseed, !laneRestarted, laneHead != nil, sameRef?.tipSHA == newTip { return nil }

        // Step 2: coverage and parent are fixed *before* enumeration, so the negatives below can
        // never disagree with what the group claims to cover.
        let coverage: HydrangeaHistoryCoverage =
            (reseed || laneHead == nil) ? .full : .selfContainedDelta
        let parentManifest: String? = coverage == .full ? nil : laneHead?.id
        var negatives: [String] = []
        if coverage == .selfContainedDelta {
            // Only tips this exact lane proves it already holds: the prior group tip, and the
            // prior same-ref tip. The cache contributed the latter only after being validated
            // against this lane head — it is never a negative on its own authority.
            if let priorGroupTip = laneHead?.manifest.branchTipSHA,
                Self.isObjectID(priorGroupTip)
            {
                negatives.append(priorGroupTip)
            }
            if let sameRefTip = sameRef?.tipSHA, Self.isObjectID(sameRefTip),
                !negatives.contains(sameRefTip)
            {
                negatives.append(sameRefTip)
            }
        }

        let scratch = try Self.makeScratchDirectory()
        var retainedPacks: [URL] = []
        defer {
            for pack in retainedPacks { try? FileManager.default.removeItem(at: pack) }
            try? FileManager.default.removeItem(at: scratch)
        }

        // Steps 3-5: enumerate, normalize with a bounded external merge, and plan the batches
        // from git's own reported sizes.
        let objects = try await enumerateProjectHistoryObjects(
            tip: newTip, negatives: negatives, in: repoPath, scratch: scratch, meter: meter)
        let batches = try await planProjectHistoryBatches(
            objects: objects, in: repoPath, scratch: scratch, meter: meter)

        // Steps 6-9: repack, shard, and bisect until every segment fits — or is one object.
        var segments: [SegmentPayload] = []
        for batch in batches {
            segments += try await packProjectHistorySegments(
                batch: batch, in: repoPath, scratch: scratch, projectUUID: projectUUID,
                crypto: crypto, meter: meter)
        }
        retainedPacks = segments.compactMap(\.packFile)
        if segments.isEmpty {
            // A moved-but-nothing-new ref is still a real capture: one zero-shard metadata
            // segment represents it rather than the group vanishing.
            segments = [
                SegmentPayload(shards: [], ciphertextBytes: 0, objectCount: 0, packFile: nil)
            ]
            try meter.recordSegment(ciphertext: 0)
        }
        guard segments.count <= UInt32.max else {
            throw HydrangeaProjectHistoryError.tooManySegments(segments.count)
        }
        let count = UInt32(segments.count)

        // Step 10: one capture ID, sorted segment order, contiguous checked sequences.
        let captureID = UUID().uuidString
        // Sequences belong to the *head*, not to the key generation: the stored head key is
        // (stream, writer) alone, so a re-keyed lane still has to climb above what the old key
        // published or the store rejects it as stale. Only a new owner generation — which
        // `latestManifest` filters out entirely — opens an epoch that restarts at 1.
        var seq = durableLaneHead?.manifest.snapshotSeq ?? 0
        if let stagedSeq = laneHead?.manifest.snapshotSeq { seq = max(seq, stagedSeq) }
        var parent = parentManifest
        var manifestIDs: [String] = []
        var total: UInt64 = 0
        var directLinkRequired: [UInt32] = []
        var finalManifest: HydrangeaManifest?
        for (offset, segment) in segments.enumerated() {
            try Task.checkCancellation()
            _ = try meter.remainingSeconds()
            let (next, overflow) = seq.addingReportingOverflow(1)
            guard !overflow else { throw HydrangeaProjectHistoryError.sequenceOverflow }
            seq = next
            let (sum, sumOverflow) = total.addingReportingOverflow(segment.ciphertextBytes)
            guard !sumOverflow else { throw HydrangeaProjectHistoryError.byteCountOverflow }
            total = sum
            if segment.ciphertextBytes > HydrangeaSyncCoordinator.defaultRelayPayloadLimit {
                directLinkRequired.append(UInt32(offset))
            }
            let manifest = HydrangeaManifest(
                project: project, stream: .history, sessionID: nil, branch: ref,
                ownerDeviceID: ownerDeviceID, ownerGeneration: ownerGeneration, snapshotSeq: seq,
                parentManifest: parent, branchTipSHA: newTip, payloadKind: .gitPack,
                shards: segment.shards, createdAtMs: Self.nowMs(), keyGeneration: keyGeneration,
                historySegment: HydrangeaHistorySegment(
                    captureID: captureID, index: UInt32(offset), count: count,
                    coverage: coverage))
            // Step 11: every segment is stored, and none of them is announced. Only the final
            // manifest, below, becomes a head — a throw anywhere in this loop leaves the old one.
            let id = try await putManifest(manifest, crypto: crypto)
            manifestIDs.append(id)
            parent = id
            finalManifest = manifest
        }
        guard let headManifest = finalManifest, let headID = manifestIDs.last else {
            throw HydrangeaProjectHistoryError.emptyGroup
        }
        let head = headManifest.head(manifestID: headID)

        // Step 12: the cache candidate is returned without publication. The caller writes it only
        // cache describing the previous head — stale, discarded, and rebuilt. What goes back is
        // the lane view this capture actually used (rebuilt from manifests when the file was
        // missing or untrustworthy), so a destroyed cache is repaired rather than replaced by a
        // one-ref stub. Other writers' lanes are carried across untouched.
        //
        // A `full` group is the exception, and it has to be: it is parentless, so the chain it
        // starts reaches none of the manifests the old chain's entries name. Carrying those
        // entries forward left every *other* ref in the cache pointing at a pre-restart tip, and
        // the next capture of one of those refs happily negated against it — producing a group
        // labelled `selfContainedDelta` whose negative is not in its own chain, which is to say
        // not self-contained at all, and which `validatedProjectPin` then declared ready. The
        // restart empties the lane so the only entries in it are ones this chain actually proves.
        let laneBefore = coverage == .full
            ? HydrangeaHistoryBranchIndex.Writer(
                writerDeviceID: laneBranches.writerDeviceID,
                ownerGeneration: laneBranches.ownerGeneration,
                keyGeneration: laneBranches.keyGeneration, branches: [])
            : laneBranches
        let updatedWriter = laneBefore.replacing(
            branch: HydrangeaHistoryBranchIndex.Branch(
                ref: ref, manifestID: headID, tipSHA: newTip, snapshotSeq: seq))

        return PreparedProjectHistoryGroupState(
            group: ProjectHistoryGroup(
                captureID: captureID, ref: ref, branchTipSHA: newTip, coverage: coverage,
                segmentManifestIDs: manifestIDs,
                firstSnapshotSeq: seq - UInt64(segments.count) + 1, lastSnapshotSeq: seq,
                totalCiphertextBytes: total, directLinkRequiredSegments: directLinkRequired),
            head: head, manifest: headManifest, branchIndexWriter: updatedWriter)
    }

    /// One packed, sharded segment awaiting its manifest.
    private struct SegmentPayload {
        let shards: [HydrangeaManifest.ShardRef]
        let ciphertextBytes: UInt64
        let objectCount: Int
        /// Retained until the whole group's bisection has settled and `count` is known.
        let packFile: URL?
    }

    /// A candidate segment's object IDs, newline-delimited on disk in sorted order. Batches live
    /// in files, never in arrays: the whole point of the producer is that its memory does not
    /// scale with how much history it is capturing.
    private struct ObjectBatch {
        let url: URL
        let count: Int
    }

    private func historyChecked(
        _ args: [String], in repoPath: String, meter: ProjectHistoryBudgetMeter
    ) async throws -> String {
        let remaining = try meter.remainingSeconds()
        do {
            return try await git.checked(
                args, in: repoPath, timeout: min(GitRunner.defaultTimeout, remaining))
        } catch let error as GitError {
            if case .timedOut = error, remaining <= GitRunner.defaultTimeout {
                throw meter.elapsedError()
            }
            throw error
        }
    }

    private func historyRunRedirected(
        _ args: [String], in repoPath: String, stdinFile: URL? = nil,
        stdoutFile: URL? = nil, meter: ProjectHistoryBudgetMeter
    ) async throws -> GitCommandResult {
        let remaining = try meter.remainingSeconds()
        do {
            return try await git.runRedirected(
                args, in: repoPath, stdinFile: stdinFile, stdoutFile: stdoutFile,
                timeout: min(GitRunner.defaultTimeout, remaining))
        } catch let error as GitError {
            if case .timedOut = error, remaining <= GitRunner.defaultTimeout {
                throw meter.elapsedError()
            }
            throw error
        }
    }

    /// Steps 3 and 4: enumerate the group's objects and normalize them to one sorted, deduplicated,
    /// newline-delimited file, using fixed-size in-memory runs and a streaming k-way merge. The
    /// complete list is never an `[String]` or a `Data`, and the order is raw-byte order rather
    /// than anything a locale could reinterpret.
    private func enumerateProjectHistoryObjects(
        tip: String, negatives: [String], in repoPath: String, scratch: URL,
        meter: ProjectHistoryBudgetMeter
    ) async throws -> ObjectBatch {
        let raw = scratch.appendingPathComponent("objects-raw")
        var args = ["rev-list", "--objects", "--no-object-names", tip]
        args += negatives.map { "^\($0)" }
        let result = try await historyRunRedirected(
            args, in: repoPath, stdoutFile: raw, meter: meter)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git rev-list --objects --no-object-names", status: result.status,
                stderr: result.stderr)
        }
        defer { try? FileManager.default.removeItem(at: raw) }

        // Pass 1: fixed-size runs, sorted and deduplicated bytewise in memory.
        var runs: [URL] = []
        var run: [[UInt8]] = []
        run.reserveCapacity(Self.historyRunObjectLimit)
        let reader = try ByteLineReader(url: raw)
        defer { reader.close() }
        func flushRun() throws {
            guard !run.isEmpty else { return }
            run.sort { Self.bytesLess($0, $1) }
            let url = scratch.appendingPathComponent("objects-run-\(runs.count)")
            let writer = try ByteLineWriter(url: url)
            var previous: [UInt8]?
            for line in run where line != previous {
                try writer.write(line)
                previous = line
            }
            try writer.finish()
            runs.append(url)
            run.removeAll(keepingCapacity: true)
        }
        while let line = try reader.next() {
            try Task.checkCancellation()
            _ = try meter.remainingSeconds()
            run.append(line)
            if run.count == Self.historyRunObjectLimit { try flushRun() }
        }
        try flushRun()
        reader.close()

        // Pass 2: streaming k-way merge into one sorted, deduplicated file.
        let sorted = scratch.appendingPathComponent("objects-sorted")
        defer { for url in runs { try? FileManager.default.removeItem(at: url) } }
        let count = try Self.mergeSortedRuns(runs, into: sorted)
        return ObjectBatch(url: sorted, count: count)
    }

    /// Step 5: ask git for every object's real size and cut the initial batches greedily in sorted
    /// order. The comparison is `nextSize > limit - runningSize` — subtraction on the limit, so a
    /// pathological size can never wrap a sum into looking small.
    private func planProjectHistoryBatches(
        objects: ObjectBatch, in repoPath: String, scratch: URL,
        meter: ProjectHistoryBudgetMeter
    ) async throws -> [ObjectBatch] {
        guard objects.count > 0 else { return [] }
        let checked = scratch.appendingPathComponent("objects-checked")
        let result = try await historyRunRedirected(
            ["cat-file", "--batch-check=%(objectname) %(objecttype) %(objectsize)"],
            in: repoPath, stdinFile: objects.url, stdoutFile: checked, meter: meter)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git cat-file --batch-check", status: result.status, stderr: result.stderr)
        }
        defer { try? FileManager.default.removeItem(at: checked) }

        let limit = HydrangeaSyncCoordinator.defaultRelayPayloadLimit
        var batches: [ObjectBatch] = []
        var writer: ByteLineWriter?
        var currentURL: URL?
        var currentCount = 0
        var running: UInt64 = 0
        func closeBatch() throws {
            guard let writer, let currentURL, currentCount > 0 else { return }
            try writer.finish()
            batches.append(ObjectBatch(url: currentURL, count: currentCount))
        }
        let reader = try ByteLineReader(url: checked)
        defer { reader.close() }
        while let line = try reader.next() {
            try Task.checkCancellation()
            _ = try meter.remainingSeconds()
            let fields = String(decoding: line, as: UTF8.self).split(
                separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 3, let size = UInt64(fields[2]), Self.isObjectID(String(fields[0]))
            else {
                // `<name> missing` and anything else unparsable fail the whole group: a segment
                // built from a list git could not fully describe would not be self-contained.
                throw HydrangeaProjectHistoryError.unresolvedObject(
                    String(decoding: line, as: UTF8.self))
            }
            try meter.recordObject(expandedBytes: size)
            let name = Array(fields[0].utf8)
            if currentCount > 0, size > limit - min(running, limit) {
                try closeBatch()
                writer = nil
                currentURL = nil
                currentCount = 0
                running = 0
            }
            if writer == nil {
                let url = scratch.appendingPathComponent("batch-\(batches.count)-\(currentCount)")
                writer = try ByteLineWriter(url: url)
                currentURL = url
            }
            try writer?.write(name)
            currentCount += 1
            let (sum, overflow) = running.addingReportingOverflow(size)
            running = overflow ? UInt64.max : sum
        }
        try closeBatch()
        reader.close()
        return batches
    }

    /// Steps 6-8: repack one candidate batch, shard it straight off disk, and bisect the sorted ID
    /// interval at its exact midpoint (left before right) when the result is over the relay limit.
    /// Segments are defined by *repacking*, never by slicing bytes, so each one indexes alone.
    private func packProjectHistorySegments(
        batch: ObjectBatch, in repoPath: String, scratch: URL, projectUUID: UUID,
        crypto: HydrangeaCrypto, meter: ProjectHistoryBudgetMeter
    ) async throws -> [SegmentPayload] {
        let packFile = scratch.appendingPathComponent("pack-\(UUID().uuidString)")
        let result = try await historyRunRedirected(
            ["pack-objects", "--stdout", "--threads=1", "--no-reuse-delta", "--no-reuse-object"],
            in: repoPath, stdinFile: batch.url, stdoutFile: packFile, meter: meter)
        guard result.ok else {
            try? FileManager.default.removeItem(at: packFile)
            throw GitError.commandFailed(
                command: "git pack-objects", status: result.status, stderr: result.stderr)
        }
        let shards = try await HydrangeaPayload.shard(
            fileURL: packFile, projectUUID: projectUUID, crypto: crypto, store: store)
        var total: UInt64 = 0
        for shard in shards {
            let (sum, overflow) = total.addingReportingOverflow(shard.byteCount)
            guard !overflow else { throw HydrangeaProjectHistoryError.byteCountOverflow }
            total = sum
        }
        if total > HydrangeaSyncCoordinator.defaultRelayPayloadLimit, batch.count > 1 {
            // The candidate's shards stay on disk as unheaded immutable orphans; only the pack
            // is discarded, because the segments are about to be defined by a different pack.
            try? FileManager.default.removeItem(at: packFile)
            let (left, right) = try Self.bisect(batch, scratch: scratch)
            var out = try await packProjectHistorySegments(
                batch: left, in: repoPath, scratch: scratch, projectUUID: projectUUID,
                crypto: crypto, meter: meter)
            out += try await packProjectHistorySegments(
                batch: right, in: repoPath, scratch: scratch, projectUUID: projectUUID,
                crypto: crypto, meter: meter)
            return out
        }
        // A single object over the limit is legal and stays whole: cutting its ciphertext into
        // 2 MiB shards would not make the manifest relay-safe, so it is reported direct-only.
        try meter.recordSegment(ciphertext: total)
        return [
            SegmentPayload(
                shards: shards, ciphertextBytes: total, objectCount: batch.count,
                packFile: packFile)
        ]
    }

    /// The exact midpoint of a sorted ID interval — the only split rule, so two runs over the same
    /// history cut in the same places regardless of sizes, timing, or pack layout.
    private static func bisect(_ batch: ObjectBatch, scratch: URL) throws -> (ObjectBatch, ObjectBatch) {
        let mid = batch.count / 2
        let leftURL = scratch.appendingPathComponent("bisect-l-\(UUID().uuidString)")
        let rightURL = scratch.appendingPathComponent("bisect-r-\(UUID().uuidString)")
        let reader = try ByteLineReader(url: batch.url)
        defer { reader.close() }
        let left = try ByteLineWriter(url: leftURL)
        let right = try ByteLineWriter(url: rightURL)
        var seen = 0
        while let line = try reader.next() {
            try (seen < mid ? left : right).write(line)
            seen += 1
        }
        try left.finish()
        try right.finish()
        return (ObjectBatch(url: leftURL, count: mid), ObjectBatch(url: rightURL, count: seen - mid))
    }

    /// The exact writer lane's branch entries: the validated cache when it still describes this
    /// lane head, and otherwise a rebuild that walks the lane itself.
    ///
    /// A cache entry earns its place by naming a manifest this store holds, on this exact
    /// `(writer, owner generation, key generation)` lane, carrying that ref and tip — and by being
    /// **reachable from the current lane head along parent links**, proven by the same bounded walk
    /// the rebuild performs. Anything else is discarded rather than trusted.
    ///
    /// Sequence order used to stand in for that proof: an entry at or below the head's sequence was
    /// taken to be behind it in one strictly appended chain. A parentless `full` group breaks that
    /// premise — it restarts the chain *above* the old sequences while reaching none of them — so
    /// after a reseed every pre-reseed entry still passed, and the next capture of another ref
    /// negated against a tip its own chain did not contain. The group said `selfContainedDelta`,
    /// was not self-contained, and the pin that rested on it was declared ready. Sequence survives
    /// only as the cheap pre-filter it always was; reachability is the rule.
    private func latestProjectHistoryByBranch(
        projectUUID: UUID, laneHead: (id: String, manifest: HydrangeaManifest)?,
        writerDeviceID: String, ownerGeneration: UInt64, keyGeneration: UInt64
    ) async throws -> HydrangeaHistoryBranchIndex.Writer {
        func lane(
            _ branches: [HydrangeaHistoryBranchIndex.Branch]
        ) -> HydrangeaHistoryBranchIndex.Writer {
            HydrangeaHistoryBranchIndex.Writer(
                writerDeviceID: writerDeviceID, ownerGeneration: ownerGeneration,
                keyGeneration: keyGeneration, branches: branches)
        }
        guard let laneHead else { return lane([]) }

        // Field agreement first, because it is one store read per entry and rejects a cache that
        // could never be trusted without walking anything at all.
        var candidate: [HydrangeaHistoryBranchIndex.Branch]?
        var unproven = Set<String>()
        if let cached = await store.historyBranchIndex(projectUUID: projectUUID)?.writers.first(
            where: {
                $0.writerDeviceID == writerDeviceID && $0.ownerGeneration == ownerGeneration
                    && $0.keyGeneration == keyGeneration
            })
        {
            var verified: [HydrangeaHistoryBranchIndex.Branch] = []
            var trustworthy = true
            for entry in cached.branches {
                guard entry.snapshotSeq <= laneHead.manifest.snapshotSeq,
                    let manifest = try await store.manifest(
                        id: entry.manifestID, projectUUID: projectUUID),
                    manifest.stream == .history, manifest.sessionID == nil,
                    manifest.ownerDeviceID == writerDeviceID,
                    manifest.ownerGeneration == ownerGeneration,
                    (manifest.keyGeneration ?? 1) == keyGeneration,
                    manifest.branch == entry.ref, manifest.branchTipSHA == entry.tipSHA,
                    manifest.snapshotSeq == entry.snapshotSeq
                else {
                    trustworthy = false
                    break
                }
                verified.append(entry)
                unproven.insert(entry.manifestID)
            }
            if trustworthy { candidate = verified }
        }
        // A lane cached as empty asserts nothing, so there is nothing to reach.
        if let candidate, unproven.isEmpty { return lane(candidate) }

        // One walk of the exact lane, newest-first, doing both jobs at once: it strikes cached
        // manifests off as it reaches them, and it accumulates the rebuild that is needed anyway
        // if some entry is never reached. A valid cache stops it early — which is the whole reason
        // the file exists — and an invalid one has already paid for its own replacement.
        var branches: [String: HydrangeaHistoryBranchIndex.Branch] = [:]
        var cursor: (id: String, manifest: HydrangeaManifest)? = laneHead
        while let entry = cursor {
            let manifest = entry.manifest
            guard manifest.ownerDeviceID == writerDeviceID,
                manifest.ownerGeneration == ownerGeneration,
                (manifest.keyGeneration ?? 1) == keyGeneration
            else { break }
            if let ref = manifest.branch, let tip = manifest.branchTipSHA,
                HydrangeaHistoryBranchIndex.isFullBranchRef(ref), branches[ref] == nil,
                manifest.historySegment.map({ $0.index == $0.count - 1 }) ?? true
            {
                branches[ref] = HydrangeaHistoryBranchIndex.Branch(
                    ref: ref, manifestID: entry.id, tipSHA: tip, snapshotSeq: manifest.snapshotSeq)
            }
            unproven.remove(entry.id)
            if let candidate, unproven.isEmpty { return lane(candidate) }
            guard let parentID = manifest.parentManifest,
                let parent = try await store.manifest(id: parentID, projectUUID: projectUUID)
            else { break }
            cursor = (parentID, parent)
        }
        return lane(
            branches.values.sorted { HydrangeaHistoryBranchIndex.utf8Less($0.ref, $1.ref) })
    }

    // MARK: - nativeTranscript (§6.5)

    /// Ship the native resume file's growth since the last manifest as a byte segment; a
    /// shrunken file (the CLI rewrote/compacted it) emits a rebase manifest — offset 0, whole
    /// file, chain restart. Returns nil when the file hasn't grown.
    public func snapshotNativeTranscript(
        context: SessionContext, fileURL: URL, backendSessionID: String
    ) async throws -> String? {
        try await store.withProjectActivity(project: context.project.uuid) { [self] in
            try await snapshotNativeTranscriptWithActivity(
                context: context, fileURL: fileURL, backendSessionID: backendSessionID)
        }
    }

    /// The largest native transcript snapshotted: 8 GiB, the limit the transfer and lane code
    /// (`TransferTranscriptFile.byteLimit`, `LaneNativeTail.nativeByteLimit`) use for the same files.
    private static let nativeTranscriptByteLimit: UInt64 = 8 << 30
    /// Sessions whose over-limit native transcript has been logged, so it is logged once each.
    private var oversizedNativeLogged: Set<String> = []

    private func snapshotNativeTranscriptWithActivity(
        context: SessionContext, fileURL: URL, backendSessionID: String
    ) async throws -> String? {
        let projectUUID = context.project.uuid
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .nativeTranscript, sessionID: context.sessionID)
        let previous = try await latestManifest(
            key: chainKey, writerDeviceID: context.ownerDeviceID,
            generation: context.ownerGeneration)

        // The agent's container can write this file's directory: read it without following a
        // link at its name and without blocking on a FIFO (a link to a user file would ship that
        // file's bytes to peers). The file is opened ONCE and its size taken from that descriptor;
        // only the unshipped part is read below, in shard-sized windows, so memory is bounded by
        // one window and a transcript of any size keeps being snapshotted. An unopenable entry
        // (missing, a link, a FIFO) ships nothing this time.
        guard let handle = try? TranscriptFileOpen.openExisting(fileURL, .read) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        // A sparse file of any size costs the agent nothing, but reading it costs the host: an
        // over-limit file is skipped like an unreadable one.
        guard size <= Self.nativeTranscriptByteLimit else {
            if oversizedNativeLogged.insert(context.sessionID).inserted {
                transcriptLog.notice(
                    "Native transcript snapshot skipped: size \(size, privacy: .public) bytes exceeds the limit (session \(context.sessionID, privacy: .public))")
            }
            return nil
        }
        // The next segment starts where the previous one ended: its offset + plaintext length
        // (recovered from ciphertext sizes — each shard carries a 28-byte nonce+tag envelope).
        let lastOffset = previous.map { prev in
            (prev.manifest.segmentOffset ?? 0) + prev.manifest.shards.reduce(UInt64(0)) {
                $0 + $1.byteCount - 28
            }
        } ?? 0

        let rebase = size < lastOffset
        if !rebase && size == lastOffset { return nil }
        let segmentStart = rebase ? 0 : lastOffset

        // The whole unshipped tail `[segmentStart, size)` goes out in this one pass (this rides
        // the worktree cadence, which backs off on an idle chat: a partial advance would leave
        // the remainder waiting on a backed-off tick), but one window at a time: the same loop as
        // `HydrangeaPayload.shard(fileURL:...)`, so the boundaries are the ones `shard(_:)` finds,
        // over positioned reads of the one open descriptor.
        let windowCapacity = HydrangeaPayload.maxShardPlaintextBytes
        var shards: [HydrangeaManifest.ShardRef] = []
        var window = Data()
        var readAt = segmentStart
        var exhausted = false
        while true {
            try Task.checkCancellation()
            if !exhausted, window.count < windowCapacity {
                let wanted = Int(min(UInt64(windowCapacity - window.count), size - readAt))
                let more = try TranscriptFileOpen.readWindow(
                    of: handle, at: readAt, atMost: wanted)
                window.append(more)
                readAt += UInt64(more.count)
                // A short read is a file that shrank: ship what was there.
                if more.count < wanted || readAt >= size { exhausted = true }
            }
            if window.isEmpty { break }
            let cut = window.withUnsafeBytes { HydrangeaChunker.boundary(in: $0) }
            let sealed = try crypto.seal(Data(window.prefix(cut)))
            try await store.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
            shards.append(.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count)))
            window = Data(window.dropFirst(cut))
        }
        // A grown file that shrank under the read: nothing to ship this pass (the next one sees
        // the shrink and rebases). A rebase onto an empty file still ships, with no shards, as
        // the whole-file read did.
        if shards.isEmpty, !rebase { return nil }
        let manifest = HydrangeaManifest(
            project: context.project, stream: .nativeTranscript, sessionID: context.sessionID,
            ownerDeviceID: context.ownerDeviceID, ownerGeneration: context.ownerGeneration,
            snapshotSeq: (previous?.manifest.snapshotSeq ?? 0) + 1,
            parentManifest: rebase ? nil : previous?.id, payloadKind: .jsonlSegment,
            segmentOffset: segmentStart, backendSessionID: backendSessionID, shards: shards,
            createdAtMs: Self.nowMs())
        return try await persist(manifest, crypto: crypto)
    }

    // MARK: - Producer-side GC hook (§7.3 rule 6)

    /// On session archive, drop the hidden anchor refs so the repo's own `git gc` can reclaim
    /// snapshot objects, and the session's persistent scratch index (its worktree usually goes
    /// with the session, but `repoPath` may outlive it).
    ///
    /// Best-effort and idempotent throughout: every step is `try?`, and deleting a ref that
    /// isn't there is a no-op, so retiring a session that never snapshotted costs two cheap git
    /// calls and changes nothing. Losing the snapshots is not a risk — `HydrangeaRestore`
    /// replays every chain from the shard store and never resolves an anchor ref.
    ///
    /// One bounded side effect when `repoPath` is a project root shared by another in-root
    /// session: the scratch index below is per-gitdir, not per-session, so that session's index
    /// goes too. It self-heals — `snapshotWorktree` re-seeds a missing index from `branchTip`
    /// and pays one full re-hash tick.
    public func dropAnchorRefs(sessionID: String, repoPath: String) async {
        // Before the first await, so it is atomic against a capture already in flight on this
        // actor: that pass re-checks the epoch before anchoring and aborts instead of
        // re-creating the refs about to be deleted here.
        retireEpoch[sessionID, default: 0] &+= 1
        try? await deleteAnchorRefs(sessionID: sessionID, repoPath: repoPath)
        // H3 (review MF1): the session's scratch index is the package's file for this git directory;
        // nothing under the git directory is read or removed by name any more.
        guard let gitDir = try? await absoluteGitDirectory(worktree: repoPath),
            let scratch = HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDir, purpose: "snapshot")
        else { return }
        for path in [scratch, scratch + ".lock"] {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    // MARK: - Plumbing

    /// Do the anchor commits the previous worktree-snapshot manifest names still exist locally?
    /// `true` when there is no previous manifest (nothing to build on anyway) and when every SHA
    /// it names still resolves. A retire plus a later `git gc` is the only way they go missing;
    /// `cat-file -e` is one cheap plumbing call per non-nil SHA, and a non-zero status is
    /// absence rather than an error, which is why this uses `run` and not `checked`.
    private func previousAnchorsExist(
        _ previous: (id: String, manifest: HydrangeaManifest)?, in repoPath: String
    ) async throws -> Bool {
        guard let previous else { return true }
        // A deleted stream's tombstone anchors nothing: the chat's first capture after it (an
        // archived chat whose history retention lapsed, then unarchived) starts a checkpoint.
        guard !Self.isRetiredStream(previous.manifest) else { return false }
        for sha in [previous.manifest.wtCommitSHA, previous.manifest.idxCommitSHA] {
            guard let sha else { continue }
            let result = try await git.run(["cat-file", "-e", "\(sha)^{commit}"], in: repoPath)
            if !result.ok { return false }
        }
        return true
    }

    /// Where the scratch index of `purpose` for `worktree` lives (H3, review MF1): in the package's
    /// own folder, one file per git directory and purpose (`HostGitSDKProfile.scratchIndexPath`),
    /// never under the repository, whose git directory an agent writes. It is per-session for a
    /// linked worktree (its git directory is its own) and invisible to porcelain (the §16 producer
    /// invariant). Losing the file is harmless: the next tick re-seeds and pays one full re-hash.
    /// A scratch index an earlier version left in the git directory (`nucleic-carbon-index`,
    /// `nucleic-hydrangea-index`) is never read, written or removed again: it was only a stat cache.
    ///
    /// Review SF5 first: the working directory must hold the `.git` entry itself (a directory or a
    /// pointer file, never a link). Without it git would walk upward and capture the repository
    /// above (a session worktree whose `.git` was deleted would record the main checkout); a missing
    /// entry is the "no repository" outcome (`.notGitWorktree`).
    func scratchIndexPath(worktree: String, purpose: String = "snapshot") async throws -> String {
        try Self.requireOwnGitEntry(worktree)
        let gitDir = try await absoluteGitDirectory(worktree: worktree)
        guard let path = HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDir, purpose: purpose) else {
            throw HostGitSDKRefusal.profileUnavailable
        }
        return path
    }

    /// Review SF5: `<worktree>/.git` is a directory or a regular file, by `lstat`.
    private static func requireOwnGitEntry(_ worktree: String) throws {
        var info = stat()
        guard lstat((worktree as NSString).appendingPathComponent(".git"), &info) == 0 else {
            throw HydrangeaProjectCaptureError.ineligible(.notGitWorktree)
        }
        let kind = UInt32(info.st_mode) & UInt32(S_IFMT)
        guard kind == UInt32(S_IFDIR) || kind == UInt32(S_IFREG) else {
            throw HydrangeaProjectCaptureError.ineligible(.notGitWorktree)
        }
    }

    /// Internal resolver for the first future anchor-ref reader. Carbon remains authoritative
    /// throughout dual maintenance: a hydrangea-only ref may be stale residue from a down-window
    /// update or deletion and must never resurrect a snapshot. The future carbon-ref retirement
    /// step is where this deliberately flips to current-then-legacy. A missing legacy ref is
    /// absence; an unexpected Git failure remains an error.
    func anchorCommit(
        sessionID: String, leaf: HydrangeaAnchorRefLeaf, repoPath: String
    ) async throws -> String? {
        // An ID we refuse to write is an ID we refuse to read back: no anchor exists for it, and
        // resolving the name anyway would let a crafted ID report some unrelated ref as this
        // session's anchor.
        guard Self.isSafeAnchorRefComponent(sessionID) else { return nil }
        return try await resolveAnchorRef(
            legacyAnchorRef(sessionID: sessionID, leaf: leaf), repoPath: repoPath)
    }

    private func legacyAnchorRef(sessionID: String, leaf: HydrangeaAnchorRefLeaf) -> String {
        "refs/nucleic/carbon/\(sessionID)/\(leaf.rawValue)"
    }

    private func currentAnchorRef(sessionID: String, leaf: HydrangeaAnchorRefLeaf) -> String {
        "refs/nucleic/hydrangea/\(sessionID)/\(leaf.rawValue)"
    }

    /// Is `sessionID` safe to embed verbatim in an anchor-ref name? Callers supply it, and it
    /// ends up both in a git argv and — under dual maintenance — inside a `git update-ref --stdin`
    /// transaction, where the newline-delimited format would read an embedded newline as the start
    /// of another command and let a crafted ID delete refs belonging to some other session. That
    /// vector is closed by the `-z` format below; this is the second layer, and a conservative
    /// whitelist rather than a blacklist so anything unanticipated fails closed.
    ///
    /// The set is a strict subset of what `git check-ref-format` accepts: ASCII alphanumerics plus
    /// `-`, `_`, `.`. Control characters, whitespace and every git metacharacter (`~ ^ : ? * [ \`,
    /// `@{`) are outside it by construction; the explicit tail checks cover the sequences git
    /// rejects even when every character is individually fine. Nucleic's own session IDs are
    /// UUIDs, so nothing legitimate is refused.
    ///
    /// The character whitelist alone is not enough, because a *loose* ref is a file: on the
    /// case-insensitive filesystem macOS ships by default, `…/carbon/ABC/wt` and `…/carbon/abc/wt`
    /// are the same path. An attacker who chooses a session ID (a peer's session arrives over sync)
    /// could therefore pick a case variant of a victim's ID, pass a purely character-based guard,
    /// and address the victim's anchor. So the guard additionally makes every accepted ID the only
    /// legal spelling of its own case-fold class, in two rules:
    ///
    ///   1. UUID-shaped (8-4-4-4-12 hex, judged case-insensitively) ⇒ must be canonical *uppercase*
    ///      — exactly what `UUID().uuidString` mints, so every real session passes and its ref
    ///      bytes are unchanged.
    ///   2. Anything else ⇒ must contain no uppercase ASCII letter at all.
    ///
    /// Each case-fold class is then a singleton. Take accepted `c`, `c'` with
    /// `lower(c) == lower(c')`. UUID-shape is a case-insensitive property, so either both are
    /// UUID-shaped — and rule 1 forces both to canonical uppercase, hence `c == c'` — or neither
    /// is, and rule 2 gives `c == lower(c) == lower(c') == c'`. A lowercase variant of a real
    /// session's uppercase UUID is refused by rule 1; a mixed-case non-UUID by rule 2.
    static func isSafeAnchorRefComponent(_ sessionID: String) -> Bool {
        guard !sessionID.isEmpty, sessionID.utf8.count <= 128 else { return false }
        for scalar in sessionID.unicodeScalars {
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", "-", "_", ".": continue
            default: return false
            }
        }
        if sessionID.contains("..") || sessionID.contains("@{") { return false }
        if sessionID.hasPrefix(".") || sessionID.hasSuffix(".") { return false }
        if sessionID.hasSuffix(".lock") { return false }
        if isUUIDShaped(sessionID) {
            guard sessionID == sessionID.uppercased() else { return false }
        } else if sessionID != sessionID.lowercased() {
            return false
        }
        return true
    }

    /// Canonical UUID *shape* — 8-4-4-4-12 hex — judged without regard to case, so that
    /// ``isSafeAnchorRefComponent`` classifies an ID and its case variants identically.
    private static func isUUIDShaped(_ candidate: String) -> Bool {
        let groups = candidate.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.count == 5 else { return false }
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    private func updateAnchorRefs(
        sessionID: String, wtCommit: String, idxCommit: String?, repoPath: String
    ) async throws {
        guard Self.isSafeAnchorRefComponent(sessionID) else {
            throw HydrangeaAnchorRefError.unsafeSessionID
        }
        guard dualRefMaintenanceActivated else {
            try await git.checked(
                ["update-ref", legacyAnchorRef(sessionID: sessionID, leaf: .wt), wtCommit],
                in: repoPath)
            if let idxCommit {
                try await git.checked(
                    ["update-ref", legacyAnchorRef(sessionID: sessionID, leaf: .idx), idxCommit],
                    in: repoPath)
            }
            return
        }

        var commands: [AnchorRefCommand] = [
            .update(ref: legacyAnchorRef(sessionID: sessionID, leaf: .wt), oid: wtCommit),
            .update(ref: currentAnchorRef(sessionID: sessionID, leaf: .wt), oid: wtCommit),
        ]
        if let idxCommit {
            commands.append(
                .update(ref: legacyAnchorRef(sessionID: sessionID, leaf: .idx), oid: idxCommit))
            commands.append(
                .update(ref: currentAnchorRef(sessionID: sessionID, leaf: .idx), oid: idxCommit))
        }
        try await runAnchorRefTransaction(commands, repoPath: repoPath)
    }

    private func deleteAnchorRefs(sessionID: String, repoPath: String) async throws {
        // Refusing here is a pure no-op, not a loss: `updateAnchorRefs` refuses the same IDs, so
        // an unsafe one never had refs of its own to drop — and the alternative, building the
        // names anyway, is precisely how a crafted ID would delete someone else's.
        guard Self.isSafeAnchorRefComponent(sessionID) else {
            throw HydrangeaAnchorRefError.unsafeSessionID
        }
        guard dualRefMaintenanceActivated else {
            for leaf in HydrangeaAnchorRefLeaf.allCases {
                _ = try? await git.run(
                    ["update-ref", "-d", legacyAnchorRef(sessionID: sessionID, leaf: leaf)],
                    in: repoPath)
            }
            return
        }

        var commands: [AnchorRefCommand] = []
        for leaf in HydrangeaAnchorRefLeaf.allCases {
            commands.append(.delete(ref: legacyAnchorRef(sessionID: sessionID, leaf: leaf)))
            commands.append(.delete(ref: currentAnchorRef(sessionID: sessionID, leaf: leaf)))
        }
        try await runAnchorRefTransaction(commands, repoPath: repoPath)
    }

    private func resolveAnchorRef(_ ref: String, repoPath: String) async throws -> String? {
        let result = try await git.run(["rev-parse", "--verify", "--quiet", ref], in: repoPath)
        if result.ok { return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        if result.status == 1 { return nil }
        throw GitError.commandFailed(
            command: "git rev-parse --verify --quiet \(ref)", status: result.status,
            stderr: result.stderr)
    }

    private enum AnchorRefCommand {
        case update(ref: String, oid: String)
        case delete(ref: String)
    }

    /// One all-or-nothing `update-ref` transaction over the anchor refs.
    ///
    /// Deliberately the NUL-terminated (`-z`) input format, not the newline-delimited one: ref
    /// names here embed a caller-supplied session ID, and in the newline format a single embedded
    /// newline would be read as the start of another command in the same transaction — a crafted
    /// ID could append `delete refs/heads/main`. `-z` is the format git provides for exactly this,
    /// and there is no escape hatch out of a NUL-terminated field. `isSafeAnchorRefComponent`
    /// rejects such IDs before we get here; this is the layer that holds if that one ever slips.
    /// The empty field after each ref is the "old value" slot: empty means *missing* (no
    /// precondition), which is not the same as git's all-zero OID (meaning "must not exist").
    private func runAnchorRefTransaction(
        _ commands: [AnchorRefCommand], repoPath: String
    ) async throws {
        let transactionFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-update-ref-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: transactionFile) }
        var input = Data()
        func field(_ value: String) {
            input.append(contentsOf: Array(value.utf8))
            input.append(0)
        }
        field("start")
        for command in commands {
            switch command {
            case let .update(ref, oid):
                field("update \(ref)")
                field(oid)
                field("")
            case let .delete(ref):
                field("delete \(ref)")
                field("")
            }
        }
        field("prepare")
        field("commit")
        try input.write(to: transactionFile)
        let result = try await git.runRedirected(
            ["update-ref", "--stdin", "-z"], in: repoPath, stdinFile: transactionFile)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git update-ref --stdin -z", status: result.status, stderr: result.stderr)
        }
    }

    private func absoluteGitDirectory(worktree: String) async throws -> String {
        try await git.checked(
            ["rev-parse", "--absolute-git-dir"], in: worktree, timeout: HostGitHardening.unprofiledReadTimeout)
    }

    // MARK: - Bounded object-list plumbing (project-history producer)

    /// Object IDs held in memory at once during normalization. One run of this many 40/64-byte
    /// IDs is the producer's list-side memory ceiling; everything larger goes through disk.
    static let historyRunObjectLimit = 100_000

    /// A 40- or 64-hex-character object ID, lowercase. Anything else never reaches a git argument.
    private static func isObjectID(_ value: String) -> Bool {
        guard value.count == 40 || value.count == 64 else { return false }
        for unit in value.utf8 {
            let hex = (unit >= 0x30 && unit <= 0x39) || (unit >= 0x61 && unit <= 0x66)
            if !hex { return false }
        }
        return true
    }

    /// Raw-byte lexicographic order, stated explicitly: `String`'s own `<` is Unicode ordering,
    /// which would let two builds disagree about batch boundaries.
    private static func bytesLess(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        let shared = min(lhs.count, rhs.count)
        var index = 0
        while index < shared {
            if lhs[index] != rhs[index] { return lhs[index] < rhs[index] }
            index += 1
        }
        return lhs.count < rhs.count
    }

    private static func makeScratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Streaming k-way merge of already-sorted runs into one sorted, deduplicated file. Only one
    /// line per run is resident, so the merge's memory is the number of runs and not the number
    /// of objects. Returns how many unique IDs were written.
    private static func mergeSortedRuns(_ runs: [URL], into destination: URL) throws -> Int {
        let writer = try ByteLineWriter(url: destination)
        guard !runs.isEmpty else {
            try writer.finish()
            return 0
        }
        var readers: [ByteLineReader] = []
        defer { for reader in readers { reader.close() } }
        var fronts: [[UInt8]?] = []
        for run in runs {
            let reader = try ByteLineReader(url: run)
            readers.append(reader)
            fronts.append(try reader.next())
        }
        var written = 0
        var previous: [UInt8]?
        while true {
            try Task.checkCancellation()
            var pick: Int?
            for (index, front) in fronts.enumerated() {
                guard let front else { continue }
                if let current = pick, !bytesLess(front, fronts[current]!) { continue }
                pick = index
            }
            guard let pick, let line = fronts[pick] else { break }
            if line != previous {
                try writer.write(line)
                previous = line
                written += 1
            }
            fronts[pick] = try readers[pick].next()
        }
        try writer.finish()
        return written
    }

    /// A buffered newline-delimited reader. Reads a fixed chunk at a time and hands back one line
    /// as raw bytes — never the whole file.
    private final class ByteLineReader {
        private let handle: FileHandle
        private let chunkSize: Int
        private var buffer: [UInt8] = []
        private var position = 0
        private var atEOF = false
        private var closed = false

        init(url: URL, chunkSize: Int = 1 << 20) throws {
            self.handle = try FileHandle(forReadingFrom: url)
            self.chunkSize = chunkSize
        }

        func next() throws -> [UInt8]? {
            while true {
                if let newline = buffer[position...].firstIndex(of: 0x0A) {
                    let line = Array(buffer[position..<newline])
                    position = newline + 1
                    if line.isEmpty { continue }
                    return line
                }
                if atEOF {
                    let line = Array(buffer[position...])
                    position = buffer.count
                    return line.isEmpty ? nil : line
                }
                if position > 0 {
                    buffer.removeFirst(position)
                    position = 0
                }
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    atEOF = true
                    continue
                }
                buffer.append(contentsOf: chunk)
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            try? handle.close()
        }
    }

    /// A buffered newline-delimited writer. Flushes every `flushThreshold` bytes so a list of any
    /// size costs one buffer, and propagates every write failure (a full disk included).
    private final class ByteLineWriter {
        private let handle: FileHandle
        private var buffer: Data
        private let flushThreshold: Int
        private var finished = false

        init(url: URL, flushThreshold: Int = 1 << 20) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            self.handle = try FileHandle(forWritingTo: url)
            self.buffer = Data()
            self.flushThreshold = flushThreshold
            self.buffer.reserveCapacity(flushThreshold + 128)
        }

        func write(_ line: [UInt8]) throws {
            buffer.append(contentsOf: line)
            buffer.append(0x0A)
            if buffer.count >= flushThreshold { try flush() }
        }

        private func flush() throws {
            guard !buffer.isEmpty else { return }
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }

        func finish() throws {
            guard !finished else { return }
            finished = true
            try flush()
            try handle.close()
        }
    }

    private func packObjects(
        revs: [String], in repoPath: String, env: [String: String] = [:]
    ) async throws -> Data {
        let tmpDir = FileManager.default.temporaryDirectory
        let revsFile = tmpDir.appendingPathComponent("hydrangea-revs-\(UUID().uuidString)")
        let packFile = tmpDir.appendingPathComponent("hydrangea-pack-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: revsFile)
            try? FileManager.default.removeItem(at: packFile)
        }
        try Data((revs.joined(separator: "\n") + "\n").utf8).write(to: revsFile)
        let result = try await git.runRedirected(
            ["pack-objects", "--revs", "--thin", "--delta-base-offset", "--stdout"],
            in: repoPath, env: env, stdinFile: revsFile, stdoutFile: packFile)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git pack-objects", status: result.status, stderr: result.stderr)
        }
        return try Data(contentsOf: packFile)
    }

    /// The newest manifest of a chain **at this generation** — a lower-generation head means a
    /// prior owner's chain; this owner starts a fresh chain (seq 1) rather than extending a
    /// chain it cannot fence (§10).
    private func latestManifest(
        key: HydrangeaStreamKey, writerDeviceID: String, generation: UInt64
    ) async throws -> (id: String, manifest: HydrangeaManifest)? {
        let storedKey = HydrangeaStoredHeadKey(
            streamKey: key, writerDeviceID: writerDeviceID)
        guard let head = try await store.strictWriterHeads(
                projectUUID: key.projectUUID)[storedKey],
            head.ownerGeneration == generation,
            let manifest = try await store.manifest(
                id: head.manifestID, projectUUID: key.projectUUID),
            !HydrangeaStoredHeadKey.isWriterDiscriminated(key)
                || (head.ownerDeviceID == writerDeviceID
                    && manifest.ownerDeviceID == writerDeviceID)
        else { return nil }
        return (head.manifestID, manifest)
    }

    /// Walk back from `start` to the newest chain manifest whose `branch` equals `ref` —
    /// the dedup anchor for interleaved per-project chains (§3.2). Bounded: an interleaved
    /// chain rarely runs more than a few manifests deep between touches of one ref.
    private func latestManifest(
        forRef ref: String, from start: (id: String, manifest: HydrangeaManifest)?,
        projectUUID: UUID
    ) async throws -> (id: String, manifest: HydrangeaManifest)? {
        var cursor = start
        var hops = 0
        while let entry = cursor, hops < 32 {
            if entry.manifest.branch == ref { return entry }
            guard let parentID = entry.manifest.parentManifest,
                let parent = try await store.manifest(id: parentID, projectUUID: projectUUID)
            else { return nil }
            cursor = (parentID, parent)
            hops += 1
        }
        return cursor?.manifest.branch == ref ? cursor : nil
    }

    /// How many manifests deep the segment ending at `start` runs — `start` itself counts as one,
    /// and the walk stops at the parentless manifest that opened the segment. Capped at
    /// ``checkpointSegmentDepth``: the only question ever asked is "has it reached the cadence?",
    /// so a deeper segment need not be counted out, and the walk is bounded by the cadence and not
    /// by chain age. A parent this store cannot open ends the walk at the cap — fail closed
    /// towards a checkpoint, since a segment we cannot measure is one we should stop extending,
    /// and the parentless successor that results both stands alone and pins what it severs.
    private func segmentDepth(
        from start: (id: String, manifest: HydrangeaManifest)?, projectUUID: UUID
    ) async throws -> Int {
        guard var cursor = start else { return 0 }
        var depth = 1
        while depth < Self.checkpointSegmentDepth {
            guard let parentID = cursor.manifest.parentManifest else { return depth }
            guard let parent = try await store.manifest(id: parentID, projectUUID: projectUUID)
            else { return Self.checkpointSegmentDepth }
            cursor = (parentID, parent)
            depth += 1
        }
        return depth
    }

    /// What this stream currently advertises as retained, from the ledger that has just been
    /// adopted or verified. Falls back to the previous head's own recognised assertion when the
    /// ledger has no page it can back in full (`rehydratedRetention` answers nil rather than
    /// under-claiming), and to the explicit known-empty assertion when neither has anything to
    /// say — honest, because reaching here means `ensureRetentionLedger` succeeded and the audit
    /// it ran *is* having looked. Never nil: nil is the unknown reading, and a head this producer
    /// writes is never unknown.
    private func advertisedRetention(
        key: HydrangeaStreamKey, previousHead: HydrangeaHead?
    ) async -> HydrangeaHeadRetention {
        // Prefer gap-free durable evidence, then the previous head's own wire assertion; a sticky
        // gap makes the page historical evidence only, so it must never synthesize a new claim.
        if let page = await store.retentionLedger(project: key.projectUUID)?[key],
            !page.legacyWriterGap,
            let rehydrated = page.rehydratedRetention()
        {
            return Self.sortedRetention(rehydrated.retainedRestoreRoots)
        }
        if let declared = previousHead?.retention, declared.v == HydrangeaHeadRetention.version {
            return Self.sortedRetention(declared.retainedRestoreRoots)
        }
        return HydrangeaHeadRetention(retainedRestoreRoots: [])
    }

    /// A checkpoint's assertion: everything this stream already advertises, plus the head this
    /// checkpoint displaces — pinned against the checkpoint that severed it, which is why it can
    /// only be built once the new manifest has an id.
    ///
    /// Declaring it is not local bookkeeping. The head is what gossip carries, so it is the only
    /// part of a checkpoint another member can act on: the sync path fetches each advertised
    /// root's closure *before* adopting the head, and the receiving store folds the same set into
    /// its own ledger — so a severance nobody is told about is a segment the owner keeps and every
    /// mirror is free to reclaim. It is also what makes retirement possible at all, since a root
    /// becomes eligible by being omitted from a later head's assertion, and nothing can be omitted
    /// from a claim that was always empty.
    ///
    /// A displaced head that is somehow already advertised is re-pinned rather than duplicated:
    /// the new checkpoint is the truer successor, and two records of one id is a malformed
    /// assertion that receivers reject outright.
    private static func checkpointRetention(
        base: HydrangeaHeadRetention, severing previousHead: HydrangeaHead?, successor: String
    ) -> HydrangeaHeadRetention {
        guard let previousHead else { return sortedRetention(base.retainedRestoreRoots) }
        var roots = base.retainedRestoreRoots.filter { $0.manifestID != previousHead.manifestID }
        roots.append(
            HydrangeaRetainedRestoreRoot(
                manifestID: previousHead.manifestID,
                ownerGeneration: previousHead.ownerGeneration,
                snapshotSeq: previousHead.snapshotSeq,
                successorCheckpointManifestID: successor))
        return sortedRetention(roots)
    }

    /// Producers emit roots ascending by `(ownerGeneration, snapshotSeq, manifestID)` and the wire
    /// never re-sorts, so two members retaining the same set gossip the same bytes and a
    /// difference between two heads is a real one.
    private static func sortedRetention(
        _ roots: [HydrangeaRetainedRestoreRoot]
    ) -> HydrangeaHeadRetention {
        HydrangeaHeadRetention(
            retainedRestoreRoots: roots.sorted {
                ($0.ownerGeneration, $0.snapshotSeq, $0.manifestID)
                    < ($1.ownerGeneration, $1.snapshotSeq, $1.manifestID)
            })
    }

    /// ``HydrangeaManifest/head(manifestID:)`` with a retention assertion attached — the shape the
    /// worktree stream writes now that its heads carry one.
    private static func head(
        _ manifest: HydrangeaManifest, manifestID: String, retention: HydrangeaHeadRetention?
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: manifest.project.uuid, stream: manifest.stream,
                sessionID: manifest.sessionID),
            manifestID: manifestID, ownerGeneration: manifest.ownerGeneration,
            snapshotSeq: manifest.snapshotSeq, retention: retention)
    }

    private func persist(_ manifest: HydrangeaManifest, crypto: HydrangeaCrypto) async throws -> String {
        let id = try await putManifest(manifest, crypto: crypto)
        try await advanceHead(manifest, manifestID: id)
        return id
    }

    /// First half of ``persist(_:crypto:)``: seal and store, announcing nothing. Split out so the
    /// worktree path can interpose a retire re-check between the write and the announcement.
    private func putManifest(
        _ manifest: HydrangeaManifest, crypto: HydrangeaCrypto
    ) async throws -> String {
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id,
            projectUUID: manifest.project.uuid)
        return sealed.id
    }

    /// Second half: make the stored manifest this member's head for its stream.
    ///
    /// Deliberately retention-nil, and deliberately still the path the history, native-transcript
    /// and lock streams take: Stage 2a checkpoints the worktree stream and nothing else, so those
    /// three are never severed and have no roots to pin. `nil` is the *maximal* reading here —
    /// "unknown", which licenses no deletion — and never the empty one, so saying nothing about
    /// streams nobody prunes costs nothing and claims nothing. When a later stage starts cutting
    /// them, this is where their assertion goes; the worktree path builds its own head above.
    private func advanceHead(_ manifest: HydrangeaManifest, manifestID: String) async throws {
        try await store.advanceHead(manifest.head(manifestID: manifestID))
    }

    private static func nowMs() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1000)
    }
}

/// `git add -A` for the stagings Nucleic makes on its own — a session's worktree snapshot, and the
/// WIP commit that saves a chat's work before its checkout is reclaimed — minus untracked build
/// output the repository forgot to ignore.
///
/// A plain `add -A` takes whatever the repo doesn't ignore, so one un-ignored scratch build became
/// part of a chat's history for good: a SwiftPM tree and a staged toolchain (4.67 GB of files in
/// four commits on one chat), `windows/*/bin|obj`. No compaction can shed that, since it is real
/// content of a past state. Only wholly-untracked directories that are unambiguously regenerable
/// are left out: a tool-owned name (`directoryNames`), a directory tagged with the standard
/// `CACHEDIR.TAG` marker (SwiftPM and Cargo write one into every scratch path, however it is
/// named), or a .NET `bin`/`obj` beside its project file. A new `build/`, `out/` or `bin/` an
/// agent wrote is as likely source as output, so those names alone never qualify. Tracked files
/// are staged exactly as before — nothing already in the index can be skipped — and the skipped
/// directories are only ever regenerable, so the reclaim that force-removes them loses nothing.
public enum GeneratedOutputGuard {
    /// Directory names that only ever hold generated output or fetched dependencies.
    public static let directoryNames: Set<String> = [
        ".build", "DerivedData", ".derivedData", "node_modules", "__pycache__", ".gradle",
        ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".pytest_cache",
        ".mypy_cache", ".ruff_cache",
    ]
    private static let dotnetProjectExtensions: Set<String> = ["csproj", "fsproj", "vbproj"]
    /// How far below a wholly-untracked directory to look for generated output: deep enough for a
    /// scratch tree staged under a new directory (`.linux-verify/spm`), bounded because this runs
    /// on every snapshot tick.
    private static let searchDepth = 2

    /// Stage everything in `cwd` into the index `env` selects, as `git add -A` would, except
    /// untracked generated output. Returns the repo-relative paths it left unstaged.
    ///
    /// H3 (review MF2): a whole-tree `add` starts `git status` inside every populated submodule with a
    /// stat-dirty file, with the submodule's own config (its clean filter runs on the host), and no pin
    /// stops it. So every gitlink of the index the `add` uses is excluded by a literal pathspec, listed
    /// from that same index first (`ls-files -s`, which starts no child). That listing and the `add` see
    /// the same entries only when no agent can write the index: the index `env` names
    /// (`GIT_INDEX_FILE`, absolute) must lie outside the repository (the package's scratch index, the
    /// app's checked copy); the repository's own index, or one inside the work tree or the git
    /// directories, is refused (`HostGitSDKRefusal.profileUnavailable`, as staging that is unavailable).
    /// A gitlink that moved is therefore not staged by this `add`; an entry already in the index stays
    /// as it is. Above `excludeBytesLimit` of exclude pathspecs the call is refused, never split.
    @discardableResult
    public static func stageAll(
        in cwd: String, git: GitRunner, env: [String: String] = [:]
    ) async throws -> [String] {
        try requireIndexOutsideRepository(cwd: cwd, env: env)
        // `--directory` reports a directory with nothing tracked beneath it as one entry, so
        // everything below an entry is untracked and excluding it can't skip a tracked change.
        let untracked = try await git.checked(
            ["ls-files", "-z", "--others", "--exclude-standard", "--directory"], in: cwd, env: env)
        var skipped = untracked.split(separator: "\0").map(String.init)
            .filter { $0.hasSuffix("/") }
            .flatMap { generatedOutput(under: String($0.dropLast()), root: cwd, depth: 0) }
        if !skipped.isEmpty {
            // The walk above reads the filesystem, not the ignore rules, so beneath an untracked
            // directory it can find output a nested `.gitignore` already covers. `add` refuses a
            // pathspec naming an ignored path — even an exclude — so those are dropped here: the
            // add leaves them out on its own.
            let ignored = try await git.checked(
                ["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory",
                 "--"] + skipped.map { ":(literal)\($0)" }, in: cwd, env: env)
            let ignoredDirectories = Set(ignored.split(separator: "\0").map(String.init))
            skipped.removeAll { ignoredDirectories.contains($0 + "/") }
        }
        let excluded = skipped + (try await gitlinkPaths(in: cwd, git: git, env: env))
        guard !excluded.isEmpty else {
            try await git.checked(["add", "-A"], in: cwd, env: env)
            return []
        }
        let excludes = excluded.map { ":(exclude,literal)\($0)" }
        guard excludes.reduce(0, { $0 + $1.utf8.count + 1 }) <= excludeBytesLimit else {
            throw HostGitSDKRefusal.profileUnavailable
        }
        try await git.checked(["add", "-A", "--", "."] + excludes, in: cwd, env: env)
        return skipped
    }

    /// The exclude pathspecs one `add` may carry: well under `ARG_MAX` (1 MiB on macOS, the
    /// environment and the pins counted in it). One `add` cannot be split without letting a later part
    /// stage what an earlier part excluded, so above it the staging is refused.
    static let excludeBytesLimit = 256 * 1024

    /// Review MF2: the paths of the index's gitlinks (mode 160000), from `ls-files -z -s` on the index
    /// `env` names (the listing reads the index only and starts no child; traced with git 2.47.3).
    private static func gitlinkPaths(
        in cwd: String, git: GitRunner, env: [String: String]
    ) async throws -> [String] {
        let listing = try await git.run(["ls-files", "-z", "-s"], in: cwd, env: env, outputLimit: 256 << 20)
        guard listing.ok else {
            throw GitError.commandFailed(
                command: "git ls-files -s", status: listing.status, stderr: listing.stderr)
        }
        var paths: [String] = []
        var seen = Set<String>()
        for record in listing.stdout.split(separator: "\0", omittingEmptySubsequences: true) {
            // `<mode> <object> <stage>\t<path>`
            guard record.hasPrefix("160000 "), let tab = record.firstIndex(of: "\t") else { continue }
            let path = String(record[record.index(after: tab)...])
            if !path.isEmpty, seen.insert(path).inserted { paths.append(path) }
        }
        return paths
    }

    /// Review MF2: the index `env` names must be absolute and lie outside the repository of `cwd`
    /// (its work tree, git directory and common directory, as named and resolved), and must not be a
    /// link; the repository's own index (no `GIT_INDEX_FILE`) is refused.
    private static func requireIndexOutsideRepository(cwd: String, env: [String: String]) throws {
        guard let index = env["GIT_INDEX_FILE"], index.hasPrefix("/") else {
            throw HostGitSDKRefusal.profileUnavailable
        }
        let lexical = HostGitHardening.standardized(index)
        guard case .success(let found?) = HostGitHardening.location(cwd: cwd, args: ["add"]) else {
            throw HostGitSDKRefusal.profileUnavailable
        }
        let parent = (lexical as NSString).deletingLastPathComponent
        var forms = [lexical]
        if let resolved = HostGitHardening.canonicalPath(parent) {
            forms.append((resolved as NSString).appendingPathComponent((lexical as NSString).lastPathComponent))
        }
        var roots = [found.gitDirectory, found.commonDirectory]
        if let workTree = found.workTree { roots.append(workTree) }
        for root in roots + roots.compactMap({ HostGitHardening.canonicalPath($0) }) {
            for form in forms where form == root || root == "/" || form.hasPrefix(root + "/") {
                throw HostGitSDKRefusal.profileUnavailable
            }
        }
        var info = stat()
        if lstat(lexical, &info) == 0, UInt32(info.st_mode) & UInt32(S_IFMT) != UInt32(S_IFREG) {
            throw HostGitSDKRefusal.profileUnavailable
        }
    }

    /// `path` itself when it is generated output, else whatever generated output lies within
    /// `searchDepth` levels beneath it.
    private static func generatedOutput(under path: String, root: String, depth: Int) -> [String] {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: root).appendingPathComponent(path)
        if isGeneratedOutput(url, fm: fm) { return [path] }
        guard depth < searchDepth,
            let children = try? fm.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        else { return [] }
        return children.filter { child in
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        .flatMap {
            generatedOutput(
                under: path + "/" + $0.lastPathComponent, root: root, depth: depth + 1)
        }
    }

    /// Whether `directory` holds only generated output by the rules above — for callers that judge
    /// a path already in the index, which the untracked-directory walk never sees.
    public static func isGeneratedDirectory(_ directory: URL) -> Bool {
        isGeneratedOutput(directory, fm: .default)
    }

    private static func isGeneratedOutput(_ directory: URL, fm: FileManager) -> Bool {
        let name = directory.lastPathComponent
        if directoryNames.contains(name) { return true }
        if fm.fileExists(atPath: directory.appendingPathComponent("CACHEDIR.TAG").path) {
            return true
        }
        guard name == "bin" || name == "obj",
            let siblings = try? fm.contentsOfDirectory(
                atPath: directory.deletingLastPathComponent().path)
        else { return false }
        return siblings.contains {
            dotnetProjectExtensions.contains(URL(fileURLWithPath: $0).pathExtension.lowercased())
        }
    }
}
