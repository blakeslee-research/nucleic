import Foundation
import HydrangeaProtocol

public enum HydrangeaSnapshotRefMigration {
    /// Flipped only at the local-ABI cutover. While false, snapshots touch carbon refs only.
    public static let dualMaintenanceActivated = false
}

public enum HydrangeaScratchIndexMigration {
    /// Independent from ref maintenance so each local spelling can be trialed and rolled back.
    public static let newNameActivated = false
}

enum HydrangeaAnchorRefLeaf: String, CaseIterable, Sendable {
    case wt
    case idx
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
/// only read (`write-tree`), the worktree tree is built through a throwaway `GIT_INDEX_FILE`,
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
        newScratchIndexNameActivated: Bool = HydrangeaScratchIndexMigration.newNameActivated
    ) {
        self.git = git
        self.store = store
        self.keyProvider = keyProvider
        self.dualRefMaintenanceActivated = dualRefMaintenanceActivated
        self.newScratchIndexNameActivated = newScratchIndexNameActivated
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
        let porcelain = try await git.checked(
            ["status", "--porcelain", "--no-renames"], in: wt)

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
        let previous = try await latestManifest(key: streamKey, generation: context.ownerGeneration)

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

        // 2. Index tree from the session's REAL index (read-only; may refresh cache-tree).
        var indexUnavailable = false
        var indexTree: String?
        let wtResult = try await git.run(["write-tree"], in: wt)
        if wtResult.ok {
            indexTree = wtResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if wtResult.stderr.contains("unmerged") {
            indexUnavailable = true  // capture working files anyway; restore leaves all unstaged
        } else {
            throw GitError.commandFailed(
                command: "git write-tree", status: wtResult.status, stderr: wtResult.stderr)
        }

        // 3. Worktree tree via a scratch index — never touch the session's real index. The
        //    scratch index is PERSISTENT (one file per session, in the worktree's own git dir,
        //    so `git worktree remove` reclaims it): a throwaway index re-seeded from `branchTip`
        //    each tick had no stat cache, so `add -A` re-read and re-hashed every tracked and
        //    untracked byte of the worktree — minutes of CPU/disk per tick on a multi-GB
        //    checkout, which blew GitRunner's wall-clock bound under load and turned the
        //    cadence into a kill/retry storm (2026-08-03 canary). Reusing the index makes each
        //    tick incremental: only files whose stat changed since the last tick are re-hashed.
        //    Correctness is unchanged — `add -A` converges the index to the worktree's current
        //    contents (including deletions) no matter what state the index starts in, so the
        //    `branchTip` seed is only needed once, when the file doesn't exist yet.
        let branchTip = try await git.checked(
            ["rev-parse", "refs/heads/\(context.branch)"], in: wt)
        let scratchIndex = try await scratchIndexPath(worktree: wt)
        // This actor is the scratch index's only writer and ticks are serial, so a lock file
        // present now is a leftover from a killed tick (git removes it on SIGTERM, but not
        // SIGKILL) — swept here so one killed tick can't wedge every later one.
        try? FileManager.default.removeItem(atPath: scratchIndex + ".lock")
        let scratchEnv = ["GIT_INDEX_FILE": scratchIndex]
        if !FileManager.default.fileExists(atPath: scratchIndex) {
            try await git.checked(["read-tree", branchTip], in: wt, env: scratchEnv)
        }
        try await git.checked(["add", "-A"], in: wt, env: scratchEnv)
        let worktreeTree = try await git.checked(["write-tree"], in: wt, env: scratchEnv)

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
        let previous = try await latestManifest(key: chainKey, generation: ownerGeneration)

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
        let previous = try await latestManifest(key: chainKey, generation: context.ownerGeneration)

        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let size = UInt64(data.count)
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
        let segment = data.suffix(from: Int(segmentStart))

        let shards = try await HydrangeaPayload.shard(
            Data(segment), projectUUID: projectUUID, crypto: crypto, store: store)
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
        guard let gitDir = try? await absoluteGitDirectory(worktree: repoPath) else { return }
        let legacy = (gitDir as NSString).appendingPathComponent("nucleic-carbon-index")
        if newScratchIndexNameActivated {
            let current = (gitDir as NSString).appendingPathComponent("nucleic-hydrangea-index")
            for path in [legacy, legacy + ".lock", current, current + ".lock"] {
                try? FileManager.default.removeItem(atPath: path)
            }
        } else {
            try? FileManager.default.removeItem(atPath: legacy)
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
        for sha in [previous.manifest.wtCommitSHA, previous.manifest.idxCommitSHA] {
            guard let sha else { continue }
            let result = try await git.run(["cat-file", "-e", "\(sha)^{commit}"], in: repoPath)
            if !result.ok { return false }
        }
        return true
    }

    /// Where the persistent scratch index for `worktree` lives: inside that worktree's own git
    /// dir (`.git/worktrees/<name>/` for a linked worktree), so it is per-session, invisible to
    /// porcelain (the §16 producer invariant), and reclaimed by `git worktree remove`. Losing
    /// the file is harmless — the next tick re-seeds and pays one full re-hash.
    func scratchIndexPath(worktree: String) async throws -> String {
        let gitDir = try await absoluteGitDirectory(worktree: worktree)
        let legacy = (gitDir as NSString).appendingPathComponent("nucleic-carbon-index")
        guard newScratchIndexNameActivated else { return legacy }
        try? FileManager.default.removeItem(atPath: legacy)
        try? FileManager.default.removeItem(atPath: legacy + ".lock")
        return (gitDir as NSString).appendingPathComponent("nucleic-hydrangea-index")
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
        try await git.checked(["rev-parse", "--absolute-git-dir"], in: worktree)
    }

    private func packObjects(revs: [String], in repoPath: String) async throws -> Data {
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
            in: repoPath, stdinFile: revsFile, stdoutFile: packFile)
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
        key: HydrangeaStreamKey, generation: UInt64
    ) async throws -> (id: String, manifest: HydrangeaManifest)? {
        guard let head = await store.heads(projectUUID: key.projectUUID)[key],
            head.ownerGeneration == generation,
            let manifest = try await store.manifest(
                id: head.manifestID, projectUUID: key.projectUUID)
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
