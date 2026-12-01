import Foundation
import HydrangeaProtocol

/// Materialize a session worktree — branch, working files, staged/unstaged split, native
/// transcript — from Hydrangea shards (docs/HYDRANGEA_SHARDING.md §9.1). Ownership-agnostic: the
/// resuscitation fence, the manual restore browser, and device replacement all call this the
/// same way; the caller decides *whether* restoring is legitimate, this decides only *how*.
///
/// Restore consumes only the **local** store. Callers that may be missing data first use
/// `HydrangeaSyncCoordinator.prepareRestore`, then pass its ready manifest locator here.
public struct HydrangeaRestore: Sendable {
    private let git: GitRunner
    private let store: HydrangeaShardStore
    private let keyProvider: HydrangeaShardStore.KeyProvider
    /// Validated chains ``chain(from:projectUUID:)`` may splice instead of re-reading. Only the
    /// service's closure validation passes one; every restore and the lock fence walk the store.
    private let chainMemo: HydrangeaValidatedClosureMemo?

    public init(
        git: GitRunner = GitRunner(), store: HydrangeaShardStore,
        keyProvider: @escaping HydrangeaShardStore.KeyProvider
    ) {
        self.git = git
        self.store = store
        self.keyProvider = keyProvider
        self.chainMemo = nil
    }

    init(
        git: GitRunner, store: HydrangeaShardStore,
        keyProvider: @escaping HydrangeaShardStore.KeyProvider,
        chainMemo: HydrangeaValidatedClosureMemo?
    ) {
        self.git = git
        self.store = store
        self.keyProvider = keyProvider
        self.chainMemo = chainMemo
    }

    /// What a completed worktree restore hands back to session reconstruction.
    public struct RestoredSession: Sendable, Equatable {
        public let branch: String
        public let branchTipSHA: String
        public let baseSHA: String?
        public let worktreePath: String
        /// The snapshot was captured with an unmerged index (spec §6.1 step 2), or with an empty or
        /// missing index beside a non-empty HEAD (the index round) — restore stages every change:
        /// the index equals the working-files tree; surface the honest note.
        public let indexUnavailable: Bool

        public init(
            branch: String, branchTipSHA: String, baseSHA: String?, worktreePath: String,
            indexUnavailable: Bool
        ) {
            self.branch = branch
            self.branchTipSHA = branchTipSHA
            self.baseSHA = baseSHA
            self.worktreePath = worktreePath
            self.indexUnavailable = indexUnavailable
        }
    }

    // MARK: - §9.1 steps 2–6

    /// Restore a session's worktree at `worktreePath` from the newest local snapshot (or an
    /// explicit older `manifestID`, for the restore browser). The project repo must already
    /// exist (§9.1 step 1 — ensure-project — is the caller's, phase 4).
    public func materializeWorktree(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String? = nil
    ) async throws -> RestoredSession {
        try await store.withProjectActivity(project: projectUUID) { [self] in
            try await materializeWorktreeWithActivity(
                projectRepoPath: projectRepoPath, projectUUID: projectUUID,
                sessionID: sessionID, at: worktreePath, manifestID: manifestID)
        }
    }

    /// Internal entry for a caller that already holds the project's activity lease across
    /// back-fill and materialization. It has exactly the same restore semantics as the public
    /// lease-owning entry above.
    func materializeWorktreeWithActivity(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String?
    ) async throws -> RestoredSession {
        let crypto = try crypto(projectUUID)

        // Step 2: select the snapshot manifest + verify chain integrity by walking to a start.
        let heads = await store.heads(projectUUID: projectUUID)
        let headKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: sessionID)
        guard let snapshotHeadID = manifestID ?? heads[headKey]?.manifestID else {
            throw HydrangeaRestoreError.noSnapshotForSession(sessionID)
        }
        let snapshotChain = try await chain(from: snapshotHeadID, projectUUID: projectUUID)
        guard let target = snapshotChain.last else {
            throw HydrangeaRestoreError.missingManifest(snapshotHeadID)
        }

        // Step 3: apply packs oldest→newest — per-project base chain first (localOnly's whole
        // graph / base deltas), then the session history chain (thin bases for the snapshots),
        // then the snapshot chain itself.
        //
        // §10: an *explicitly older* target — a segment a checkpoint severed and the retention
        // ledger pinned — is thin against the branch tip it was captured against, and the live
        // history chain need no longer reach that tip. So every retained history root's closure
        // goes in as well, deduplicated, ahead of the worktree segment, and `--fix-thin` then has
        // every base this store can offer it. Those closures are deliberately *additive and
        // best-effort*: a pinned history root this member no longer holds in full is a base we
        // cannot supply, never a reason to refuse a restore that may not need it. What must be
        // complete is the target's own closure, and that is checked below.
        let older = snapshotHeadID != heads[headKey]?.manifestID
        let retained =
            older ? try await store.readRetentionLedger(project: projectUUID) : nil
        var retainedBases: [(id: String, manifest: HydrangeaManifest)] = []
        var required: [(id: String, manifest: HydrangeaManifest)] = []
        for chainSession in [nil, sessionID] {
            let key = HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: chainSession)
            for root in Self.retainedRoots(of: retained?[key]) {
                if let closure = try? await chain(
                    from: root.manifestID, projectUUID: projectUUID)
                {
                    var complete = true
                    for entry in closure
                    where entry.manifest.payloadKind == .gitPack
                        && !entry.manifest.shards.isEmpty
                    {
                        if !(await store.missingShards(for: entry.manifest)).isEmpty {
                            complete = false
                            break
                        }
                    }
                    if complete { retainedBases += closure }
                }
            }
            if let head = heads[key] {
                required += try await chain(from: head.manifestID, projectUUID: projectUUID)
            } else if chainSession == nil,
                let lane = await sessionOwnerProjectLane(
                    projectUUID: projectUUID, sessionID: sessionID, heads: heads),
                let closure = try? await chain(from: lane, projectUUID: projectUUID)
            {
                // A session chain captured while its owner was the project's only history writer
                // is thin against that owner's lane (`projectLaneNegatives`). A second writer
                // since then removes the lane from the projection above, so offer the owner's
                // lane directly — additive and best-effort, exactly like a retained base.
                var complete = true
                for entry in closure
                where entry.manifest.payloadKind == .gitPack && !entry.manifest.shards.isEmpty {
                    if !(await store.missingShards(for: entry.manifest)).isEmpty {
                        complete = false
                        break
                    }
                }
                if complete { retainedBases += closure }
            }
        }
        required += snapshotChain

        // Fail closed over the target and live history closures *before* the first pack lands.
        // Retained history closures were checked independently above and an incomplete optional
        // base was dropped; it must not refuse a target that never needed it. Applying a required
        // closure partway and then discovering a gap could leave a partial worktree.
        for entry in required
        where entry.manifest.payloadKind == .gitPack && !entry.manifest.shards.isEmpty
        {
            if let missing = await store.missingShards(for: entry.manifest).first {
                throw HydrangeaRestoreError.missingShard(missing)
            }
        }
        var seen = Set<String>()
        let plan = (retainedBases + required)
            .filter { seen.insert($0.id).inserted }.map { $0.manifest }
        for manifest in plan {
            try await apply(manifest, crypto: crypto, repoPath: projectRepoPath)
        }

        guard let tip = target.manifest.branchTipSHA, let branch = target.manifest.branch,
            let wtTree = target.manifest.worktreeTreeSHA
        else {
            throw HydrangeaRestoreError.missingManifest(target.id)
        }

        // Step 4: branch + worktree. An existing branch pointing elsewhere means another live
        // copy may exist — abort and surface, never force (§9.1).
        let existing = try await git.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: projectRepoPath)
        if existing.ok {
            let sha = existing.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard sha == tip else {
                throw HydrangeaRestoreError.branchCollision(branch: branch, existing: sha)
            }
        } else {
            try await git.checked(["branch", branch, tip], in: projectRepoPath)
        }
        guard !FileManager.default.fileExists(atPath: worktreePath) else {
            throw HydrangeaRestoreError.worktreeExists(worktreePath)
        }
        try await git.checked(["worktree", "add", worktreePath, branch], in: projectRepoPath)

        // Step 5: re-dirty the tree — two-tree merge updates working files incl. deletions;
        // untracked-at-snapshot files materialize (they are tracked in wtTree).
        try await git.checked(["read-tree", "-u", "-m", tip, wtTree], in: worktreePath)

        // Step 6: replay the staged/unstaged split (D10). The index round (D-IDX-5): an empty staged
        // tree beside a non-empty working-files tree and a non-empty tip tree is an index that was
        // emptied or missing at capture (an app older than the index round recorded it so); it is
        // not replayed, so the index stays as step 5 left it (every change staged), never emptied.
        var skipsEmptyStagedTree = false
        if let idxTree = target.manifest.indexTreeSHA, HydrangeaStagedTree.isEmptyTree(idxTree) {
            let headTree = try await git.checked(
                ["rev-parse", "--verify", "--end-of-options", "\(tip)^{tree}"], in: worktreePath)
            skipsEmptyStagedTree = HydrangeaStagedTree.standsForUnavailableIndex(
                staged: idxTree, worktree: wtTree, headTree: headTree)
        }
        if let idxTree = target.manifest.indexTreeSHA, !skipsEmptyStagedTree {
            try await git.checked(["read-tree", idxTree], in: worktreePath)
            // Best effort: non-zero just reports files whose stat differs.
            _ = try? await git.run(["update-index", "--refresh"], in: worktreePath)
        }

        return RestoredSession(
            branch: branch, branchTipSHA: tip, baseSHA: target.manifest.baseSHA,
            worktreePath: worktreePath,
            indexUnavailable: target.manifest.indexUnavailable || skipsEmptyStagedTree)
    }

    // MARK: - §10 restore points

    /// The planner's K is also the browser's active-generation bound: every manifest counted as
    /// coverage must remain discoverable as a restore point. Archived and permanent roots remain
    /// unbounded below this limit.
    public static let defaultRestorePointLimit =
        HydrangeaRetention.defaultSnapshotManifestsPerChain

    /// Every snapshot of `sessionID` this member can restore *right now*, newest first, with the
    /// current head always at index 0 (§10).
    ///
    /// Read-only: it never advances a head and never adopts a ledger where none exists. A store
    /// with no retention ledger — a Stage-1 member, or a project that has never checkpointed —
    /// therefore offers exactly its current head, which is exactly what a Stage-1 member could
    /// restore. A ledger that exists but cannot be read **throws**: the honest answer to "what
    /// can I still get back?" is never a shorter list than the truth, because a shorter list is
    /// indistinguishable from lost history and invites the user to give up on a session that is
    /// in fact intact.
    public func restorePoints(
        projectUUID: UUID, sessionID: String,
        limit: Int = HydrangeaRestore.defaultRestorePointLimit
    ) async throws -> [HydrangeaRestorePoint] {
        try await store.withProjectActivity(project: projectUUID) { [self] in
            try await restorePointsWithActivity(
                projectUUID: projectUUID, sessionID: sessionID, limit: limit)
        }
    }

    private func restorePointsWithActivity(
        projectUUID: UUID, sessionID: String, limit: Int
    ) async throws -> [HydrangeaRestorePoint] {
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: sessionID)
        guard let current = await store.heads(projectUUID: projectUUID)[key] else { return [] }
        // The live segment is newest-first from the head to the parentless checkpoint that opened
        // it. Every point in that segment names that start as `checkpointManifestID`; only the
        // actual head is current. Keep the head even for a caller-supplied zero limit, preserving
        // the API's long-standing "current at index 0" guarantee.
        let liveChain = try await chain(from: current.manifestID, projectUUID: projectUUID)
        var liveNewest: [(id: String, manifest: HydrangeaManifest)] = []
        for entry in liveChain.reversed() {
            guard entry.manifest.ownerGeneration == current.ownerGeneration,
                  entry.manifest.project.uuid == projectUUID,
                  entry.manifest.stream == .worktreeSnapshot,
                  entry.manifest.sessionID == sessionID
            else { break }
            liveNewest.append(entry)
        }
        let liveCheckpointID = liveNewest.last?.id ?? current.manifestID
        let activeLimit = max(1, limit)
        var seenManifestIDs = Set<String>()
        var active: [HydrangeaRestorePoint] = []
        for (index, entry) in liveNewest.enumerated() where active.count < activeLimit {
            guard seenManifestIDs.insert(entry.id).inserted else { continue }
            active.append(Self.restorePoint(
                key: key, id: entry.id, manifest: entry.manifest,
                keyMissing: current.keyMissing, isCurrent: index == 0,
                checkpointManifestID: liveCheckpointID))
        }

        // Fail closed on unreadable; nil means genuinely absent. This strict read never mutates.
        guard let ledger = try await store.readRetentionLedger(project: projectUUID) else {
            return active
        }

        // Routine boundary roots contribute every held manifest in their checkpoint segment,
        // newest-first, just as the full-mode planner counts them toward K. A missing ancestor
        // stops discovery for that segment but does not hide its held newer points; the explicit
        // older-target path performs the required closure audit before applying any bytes.
        var preserved: [HydrangeaRestorePoint] = []
        for record in Self.retainedRecords(of: ledger[key])
        where record.root.manifestID != current.manifestID {
            let root = record.root
            // Archived (an older owner generation) and permanent (`legacyPreserved`) roots are
            // the ones a user reaches for after a device swap or a legacy adoption — they are
            // rare, they are not replaceable, and they are never what a "keep it short" bound
            // is for. Only this generation's routine checkpoints compete for the K slots.
            if record.state == .legacyPreserved || root.ownerGeneration != current.ownerGeneration
            {
                guard await store.manifestBlob(
                    id: root.manifestID, projectUUID: projectUUID) != nil
                else { continue }
                preserved.append(HydrangeaRestorePoint(
                    head: HydrangeaHead(
                        key: key, manifestID: root.manifestID,
                        ownerGeneration: root.ownerGeneration, snapshotSeq: root.snapshotSeq,
                        keyMissing: current.keyMissing, retention: nil),
                    isCurrent: false,
                    checkpointManifestID: root.successorCheckpointManifestID))
                continue
            }
            var cursor: String? = root.manifestID
            var walked = Set<String>()
            while let id = cursor, active.count < activeLimit,
                  walked.insert(id).inserted
            {
                guard let manifest = try await store.manifest(
                    id: id, projectUUID: projectUUID)
                else { break }
                guard manifest.ownerGeneration == current.ownerGeneration,
                      manifest.project.uuid == projectUUID,
                      manifest.stream == .worktreeSnapshot,
                      manifest.sessionID == sessionID
                else { break }
                if seenManifestIDs.insert(id).inserted {
                    active.append(Self.restorePoint(
                        key: key, id: id, manifest: manifest,
                        keyMissing: current.keyMissing, isCurrent: false,
                        checkpointManifestID: root.successorCheckpointManifestID))
                }
                cursor = manifest.parentManifest
            }
        }
        return active + preserved
    }

    private static func restorePoint(
        key: HydrangeaStreamKey,
        id: String,
        manifest: HydrangeaManifest,
        keyMissing: Bool,
        isCurrent: Bool,
        checkpointManifestID: String
    ) -> HydrangeaRestorePoint {
        HydrangeaRestorePoint(
            head: HydrangeaHead(
                key: key, manifestID: id, ownerGeneration: manifest.ownerGeneration,
                snapshotSeq: manifest.snapshotSeq, keyMissing: keyMissing, retention: nil),
            isCurrent: isCurrent, checkpointManifestID: checkpointManifestID)
    }

    /// One ledger page's non-retired records, newest first. `.retired` is the single state that
    /// licenses deletion, so a retired root is a closure this member has stopped promising.
    private static func retainedRecords(
        of page: HydrangeaRetentionStreamLedger?
    ) -> [HydrangeaRetainedRootRecord] {
        (page?.ledger ?? []).filter { $0.state != .retired }.sorted {
            ($1.root.ownerGeneration, $1.root.snapshotSeq, $1.root.manifestID)
                < ($0.root.ownerGeneration, $0.root.snapshotSeq, $0.root.manifestID)
        }
    }

    /// The non-retired roots one ledger page pins, oldest → newest: the order their closures
    /// must be applied in when an explicitly older target needs them as bases.
    private static func retainedRoots(
        of page: HydrangeaRetentionStreamLedger?
    ) -> [HydrangeaRetainedRestoreRoot] {
        retainedRecords(of: page).reversed().map { $0.root }
    }

    // MARK: - §9.1 step 7: native memory

    /// Reassemble the native resume file from its segment chain (honoring rebase restarts).
    /// Returns the `backendSessionID` to resume with, or nil when no chain exists — the
    /// caller falls back to fresh context.
    @discardableResult
    public func restoreNativeTranscript(
        projectUUID: UUID, sessionID: String, to fileURL: URL
    ) async throws -> String? {
        try await store.withProjectActivity(project: projectUUID) { [self] in
            try await restoreNativeTranscriptWithActivity(
                projectUUID: projectUUID, sessionID: sessionID, to: fileURL)
        }
    }

    private func restoreNativeTranscriptWithActivity(
        projectUUID: UUID, sessionID: String, to fileURL: URL
    ) async throws -> String? {
        let crypto = try crypto(projectUUID)
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .nativeTranscript, sessionID: sessionID)
        guard let head = await store.heads(projectUUID: projectUUID)[key] else { return nil }
        // A rebase manifest restarts the chain (`parentManifest = nil`, offset 0), so walking
        // to the chain start naturally lands on the newest rebase.
        let segments = try await chain(from: head.manifestID, projectUUID: projectUUID)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Stream the chain into a staged file (incident S1, D11): one segment's payload is in
        // memory at a time, never the whole transcript, and the destination is replaced by one
        // atomic rename after the staged size is verified. A differing file already at the
        // destination is kept as `.<name>.pre-restore-<UTC>` (the latest only).
        try await DurableFileReplace.replaceAsync(
            at: fileURL, backup: DurableFileReplace.Backup()
        ) { staged in
            var size: UInt64 = 0
            var expected: UInt64 = 0
            for entry in segments {
                let payload = try await HydrangeaPayload.assemble(
                    entry.manifest.shards, projectUUID: projectUUID, crypto: crypto, store: store)
                let offset = entry.manifest.segmentOffset ?? 0
                // Segments are contiguous by construction; tolerate overlap by truncating back.
                if offset < size {
                    try staged.truncate(atOffset: offset)
                    size = offset
                }
                try staged.seek(toOffset: size)
                try staged.write(contentsOf: payload)
                size += UInt64(payload.count)
                expected = offset + UInt64(payload.count)
            }
            let actual = try staged.seekToEnd()
            guard actual == expected, actual == size else {
                throw DurableFileReplace.SizeMismatch(expected: expected, actual: actual)
            }
        }
        return segments.last?.manifest.backendSessionID
    }

    // MARK: - Project history and root replay

    /// Apply the project history a materialization pin names into `repoPath`, refusing anything
    /// the pin does not prove.
    ///
    /// The pin addresses **one exact writer lane**, so the closure is walked from the pinned
    /// history manifest back to its parentless start and every manifest on the way is held to
    /// that lane: same project, `history`, nil session, writer, owner generation and normalized
    /// key generation, with strictly decreasing position walking backward. The closure is then
    /// partitioned on `captureID` and each capture group is checked whole —
    /// ``validateHistorySegments(_:pin:)`` says exactly what "whole" means — before a single byte
    /// of pack is indexed. A closure that reaches a legacy marker-less manifest is
    /// ``HydrangeaRestoreError/incompleteHistoryBase``: its pack may lean on objects only the
    /// origin had, and no amount of the destination happening to already hold them makes it
    /// self-contained.
    ///
    /// Groups apply oldest → newest and segments by index. Afterwards every promised tip must be
    /// a commit here and the object graph reachable from those tips must be closed
    /// (``verifyPromisedTips(_:repoPath:)``) — a repo that indexed every pack but cannot walk the
    /// history it was promised is a failed restore, not a partial success.
    public func applyProjectHistory(
        _ pin: HydrangeaMaterializationPin, repoPath: String
    ) async throws {
        try await store.withProjectActivity(project: pin.projectUUID) { [self] in
            try await applyProjectHistoryWithActivity(pin, repoPath: repoPath)
        }
    }

    /// Internal entry for a caller already holding the project's activity lease. Identical
    /// semantics to the lease-owning entry above.
    func applyProjectHistoryWithActivity(
        _ pin: HydrangeaMaterializationPin, repoPath: String
    ) async throws {
        let crypto = try crypto(pin.projectUUID)
        let closure = try await chain(
            from: pin.history.manifestID, projectUUID: pin.projectUUID)
        let groups = try Self.validateHistorySegments(closure, pin: pin)

        // Fail closed over the whole closure before the first pack lands: applying half a
        // history and *then* discovering a gap leaves a repo whose objects nobody can account
        // for. Nothing here is optional — every segment of a self-contained group is required.
        for group in groups {
            for segment in group where !segment.manifest.shards.isEmpty {
                if let missing = await store.missingShards(for: segment.manifest).first {
                    throw HydrangeaRestoreError.missingShard(missing)
                }
            }
        }

        for group in groups {
            for segment in group {
                try await apply(segment.manifest, crypto: crypto, repoPath: repoPath)
            }
        }

        try await verifyPromisedTips(pin, repoPath: repoPath)
    }

    /// Index the pinned root checkout's objects into `repoPath` **without touching any working
    /// tree**, and return the three objects it promises (§5.6).
    ///
    /// A materialization has to be able to prove the root snapshot's tip, worktree tree and index
    /// tree really are here, as objects of the right type, before it registers anything — and
    /// that proof is impossible until the root-checkout lane's packs are indexed. So this applies
    /// exactly that closure and stops: no `read-tree`, no checkout, no ref moved. The dirtying
    /// half runs later, per session, in
    /// ``redirtyExistingWorktreeWithActivity(projectUUID:manifestID:at:)``, which re-applies this
    /// same closure idempotently.
    ///
    /// Safe to rerun: `index-pack` on objects the repository already holds is a no-op, so a
    /// journal retry pays bandwidth it already spent, never correctness.
    public func applyRootCheckoutObjects(
        _ pin: HydrangeaMaterializationPin, repoPath: String
    ) async throws -> HydrangeaPinnedCheckoutObjects {
        try await store.withProjectActivity(project: pin.projectUUID) { [self] in
            try await applyRootCheckoutObjectsWithActivity(pin, repoPath: repoPath)
        }
    }

    /// Internal entry for a caller already holding the project's activity lease.
    func applyRootCheckoutObjectsWithActivity(
        _ pin: HydrangeaMaterializationPin, repoPath: String
    ) async throws -> HydrangeaPinnedCheckoutObjects {
        let crypto = try crypto(pin.projectUUID)
        let closure = try await chain(
            from: pin.rootCheckout.manifestID, projectUUID: pin.projectUUID)
        guard let target = closure.last else {
            throw HydrangeaRestoreError.missingManifest(pin.rootCheckout.manifestID)
        }
        // The root lane is `(project, worktreeSnapshot, nil session)` and nothing else. A session
        // snapshot carries a branch and a worktree of its own; accepting one here would let a
        // pin promise a checkout that never described the project's root at all.
        guard target.manifest.project.uuid == pin.projectUUID,
            target.manifest.stream == .worktreeSnapshot, target.manifest.sessionID == nil,
            let tip = target.manifest.branchTipSHA, let wtTree = target.manifest.worktreeTreeSHA
        else {
            throw HydrangeaRestoreError.missingManifest(pin.rootCheckout.manifestID)
        }

        // Fail closed over the whole closure before the first pack lands, exactly as the history
        // and re-dirty paths do.
        for entry in closure
        where entry.manifest.payloadKind == .gitPack && !entry.manifest.shards.isEmpty {
            if let missing = await store.missingShards(for: entry.manifest).first {
                throw HydrangeaRestoreError.missingShard(missing)
            }
        }
        for entry in closure {
            try await apply(entry.manifest, crypto: crypto, repoPath: repoPath)
        }

        let objects = HydrangeaPinnedCheckoutObjects(
            branchTipSHA: tip, worktreeTreeSHA: wtTree,
            indexTreeSHA: target.manifest.indexTreeSHA)
        try await verifyPinnedCheckoutObjects(objects, repoPath: repoPath)
        return objects
    }

    /// Read the three objects the pinned root checkout promises **without applying anything**.
    ///
    /// The apply path returns the same triple, but it also spends the closure's packs to get
    /// there. A prepared start (§6.2) and applied-holder proof (§7.1) are asking a question about
    /// a repository that is supposed to be finished already, so they need the manifest's claim on
    /// its own — the live probe that follows is what decides whether the claim still holds.
    public func pinnedRootCheckoutObjects(
        _ pin: HydrangeaMaterializationPin
    ) async throws -> HydrangeaPinnedCheckoutObjects {
        let closure = try await chain(
            from: pin.rootCheckout.manifestID, projectUUID: pin.projectUUID)
        guard let target = closure.last else {
            throw HydrangeaRestoreError.missingManifest(pin.rootCheckout.manifestID)
        }
        // The same lane guard the apply performs: only `(project, worktreeSnapshot, nil session)`
        // ever described the project's root, and a session snapshot answering here would hand a
        // start the wrong worktree tree.
        guard target.manifest.project.uuid == pin.projectUUID,
            target.manifest.stream == .worktreeSnapshot, target.manifest.sessionID == nil,
            let tip = target.manifest.branchTipSHA, let wtTree = target.manifest.worktreeTreeSHA
        else {
            throw HydrangeaRestoreError.missingManifest(pin.rootCheckout.manifestID)
        }
        return HydrangeaPinnedCheckoutObjects(
            branchTipSHA: tip, worktreeTreeSHA: wtTree,
            indexTreeSHA: target.manifest.indexTreeSHA)
    }

    /// Live-probe the three promised root-checkout objects as objects of the expected *type*.
    ///
    /// Type matters: `cat-file -e <sha>` succeeds for any object, so a tree ID that happens to
    /// name a blob would pass a bare existence check and then fail at `read-tree` — after a
    /// session has already been created. `^{commit}` and `^{tree}` make the probe say what it
    /// means, and this is the same probe §6.2 reruns before a prepared start and §7.1 reruns
    /// before advertising applied-pin proof.
    public func verifyPinnedCheckoutObjects(
        _ objects: HydrangeaPinnedCheckoutObjects, repoPath: String
    ) async throws {
        var probes: [(String, String)] = [
            (objects.branchTipSHA, "commit"), (objects.worktreeTreeSHA, "tree"),
        ]
        if let indexTree = objects.indexTreeSHA { probes.append((indexTree, "tree")) }
        for (object, kind) in probes {
            let existing = try await git.run(
                ["cat-file", "-e", "\(object)^{\(kind)}"], in: repoPath)
            guard existing.ok else {
                throw HydrangeaRestoreError.promisedTipMissing(object)
            }
        }
    }

    /// Whether `repoPath` still satisfies everything `pin` promises — every branch tip as a
    /// commit, the closure behind them intact, and the root checkout's three objects present with
    /// the right types (§5.6, §6.2, §7.1).
    ///
    /// Returns rather than throws, because every caller is asking a question ("is the stored
    /// applied marker still good?") rather than performing a step. A `false` means re-run the
    /// idempotent apply; it never means the repository is broken.
    public func pinRemainsApplied(
        _ pin: HydrangeaMaterializationPin, objects: HydrangeaPinnedCheckoutObjects,
        repoPath: String
    ) async -> Bool {
        do {
            try await verifyPromisedTips(pin, repoPath: repoPath)
            try await verifyPinnedCheckoutObjects(objects, repoPath: repoPath)
            return true
        } catch {
            return false
        }
    }

    /// Replay a nil-session root snapshot's staged/unstaged state onto a worktree that already
    /// exists and is already sitting on the snapshot's tip.
    ///
    /// Strictly the re-dirtying half of ``materializeWorktreeWithActivity(projectRepoPath:projectUUID:sessionID:at:manifestID:)``:
    /// it creates no repository, no branch and no worktree. `HEAD` must already equal the
    /// manifest's `branchTipSHA` — this replays a checkout, it never moves one, so a worktree
    /// pointing anywhere else is reported rather than forced.
    public func redirtyExistingWorktree(
        projectUUID: UUID, manifestID: String, at worktreePath: String
    ) async throws {
        try await store.withProjectActivity(project: projectUUID) { [self] in
            try await redirtyExistingWorktreeWithActivity(
                projectUUID: projectUUID, manifestID: manifestID, at: worktreePath)
        }
    }

    /// Internal entry for a caller already holding the project's activity lease.
    func redirtyExistingWorktreeWithActivity(
        projectUUID: UUID, manifestID: String, at worktreePath: String
    ) async throws {
        let crypto = try crypto(projectUUID)
        let closure = try await chain(from: manifestID, projectUUID: projectUUID)
        guard let target = closure.last else {
            throw HydrangeaRestoreError.missingManifest(manifestID)
        }
        // The root lane is `(project, worktreeSnapshot, nil session)`. A session snapshot has a
        // branch and a worktree of its own and belongs on the materialize path; refusing here
        // keeps the two from being confused by a caller holding the wrong locator.
        guard target.manifest.project.uuid == projectUUID,
            target.manifest.stream == .worktreeSnapshot, target.manifest.sessionID == nil,
            let tip = target.manifest.branchTipSHA, let wtTree = target.manifest.worktreeTreeSHA
        else {
            throw HydrangeaRestoreError.missingManifest(manifestID)
        }

        // Same fail-closed audit the worktree path performs: the root snapshot's pack closure is
        // history-dependent, and a gap must surface before anything touches the working tree.
        for entry in closure
        where entry.manifest.payloadKind == .gitPack && !entry.manifest.shards.isEmpty {
            if let missing = await store.missingShards(for: entry.manifest).first {
                throw HydrangeaRestoreError.missingShard(missing)
            }
        }
        for entry in closure {
            try await apply(entry.manifest, crypto: crypto, repoPath: worktreePath)
        }

        let head = try await git.run(["rev-parse", "HEAD"], in: worktreePath)
        let headSHA = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard head.ok, headSHA == tip else {
            throw HydrangeaRestoreError.branchCollision(
                branch: target.manifest.branch ?? "HEAD", existing: headSHA)
        }

        // The same two replay steps §9.1 steps 5–6 perform, byte for byte, the index round's skip of
        // an empty staged tree beside a non-empty working-files tree and tip tree included (D-IDX-5).
        try await git.checked(["read-tree", "-u", "-m", tip, wtTree], in: worktreePath)
        var skipsEmptyStagedTree = false
        if let idxTree = target.manifest.indexTreeSHA, HydrangeaStagedTree.isEmptyTree(idxTree) {
            let headTree = try await git.checked(
                ["rev-parse", "--verify", "--end-of-options", "\(tip)^{tree}"], in: worktreePath)
            skipsEmptyStagedTree = HydrangeaStagedTree.standsForUnavailableIndex(
                staged: idxTree, worktree: wtTree, headTree: headTree)
        }
        if let idxTree = target.manifest.indexTreeSHA, !skipsEmptyStagedTree {
            try await git.checked(["read-tree", idxTree], in: worktreePath)
            // Best effort: non-zero just reports files whose stat differs.
            _ = try? await git.run(["update-index", "--refresh"], in: worktreePath)
        }
    }

    /// One validated segment of a pinned project-history closure.
    typealias HistorySegmentEntry = (
        id: String, manifest: HydrangeaManifest, segment: HydrangeaHistorySegment
    )

    /// Structural validation of a pinned project-history closure, oldest → newest, returning it
    /// partitioned into capture groups ready to apply in that order.
    ///
    /// Pure and total: it decides entirely from the manifests, never from what the destination
    /// repository happens to contain. That is the whole point — a destination that already holds
    /// the objects an unmarked base omitted would make a broken chain *look* applicable, and the
    /// next member to receive it would find out the hard way.
    ///
    /// Rejects, in order: a manifest off the pinned lane; a position that does not strictly
    /// advance; a legacy marker-less manifest (``HydrangeaRestoreError/incompleteHistoryBase``);
    /// a non-pack payload; a capture ID that reappears after its group closed; a group whose
    /// segments disagree on capture ID, count, coverage, branch ref or tip; a group holding
    /// other than `count` segments or whose indices are not exactly `0...(count - 1)` in order;
    /// non-adjacent `snapshotSeq` or a broken parent link between segments; a first group that
    /// is not a parentless `full`; and any later group that is not `selfContainedDelta`.
    static func validateHistorySegments(
        _ entries: [(id: String, manifest: HydrangeaManifest)],
        pin: HydrangeaMaterializationPin
    ) throws -> [[HistorySegmentEntry]] {
        guard !entries.isEmpty else {
            throw HydrangeaRestoreError.invalidHistorySegments("the pinned closure is empty")
        }

        let pinnedKeyGeneration = pin.history.keyGeneration ?? 1
        var previousSeq: UInt64?
        var segmented: [HistorySegmentEntry] = []
        for entry in entries {
            let manifest = entry.manifest
            guard manifest.project.uuid == pin.projectUUID, manifest.stream == .history,
                manifest.sessionID == nil,
                manifest.ownerDeviceID == pin.history.writerDeviceID,
                manifest.ownerGeneration == pin.history.ownerGeneration,
                (manifest.keyGeneration ?? 1) == pinnedKeyGeneration
            else {
                throw HydrangeaRestoreError.invalidHistorySegments(
                    "manifest \(entry.id) is not on the pinned writer lane")
            }
            if let previousSeq, manifest.snapshotSeq <= previousSeq {
                throw HydrangeaRestoreError.invalidHistorySegments(
                    "manifest \(entry.id) does not advance position "
                        + "(\(previousSeq) then \(manifest.snapshotSeq))")
            }
            previousSeq = manifest.snapshotSeq
            // An unmarked manifest anywhere in the closure poisons everything after it: it may
            // negate objects only the origin ever had.
            guard let segment = manifest.historySegment else {
                throw HydrangeaRestoreError.incompleteHistoryBase
            }
            guard manifest.payloadKind == .gitPack else {
                throw HydrangeaRestoreError.invalidHistorySegments(
                    "manifest \(entry.id) is a \(manifest.payloadKind.rawValue) payload, "
                        + "not a git pack")
            }
            segmented.append((id: entry.id, manifest: manifest, segment: segment))
        }

        // Partition only on capture-ID changes; a capture ID that comes back after its group
        // closed is a duplicated or interleaved group, never a longer one.
        var groups: [[HistorySegmentEntry]] = []
        var openedCaptures = Set<String>()
        for item in segmented {
            if groups.last?[0].segment.captureID == item.segment.captureID {
                groups[groups.count - 1].append(item)
                continue
            }
            guard openedCaptures.insert(item.segment.captureID).inserted else {
                throw HydrangeaRestoreError.invalidHistorySegments(
                    "capture \(item.segment.captureID) reappears after its group closed")
            }
            groups.append([item])
        }

        for (groupIndex, group) in groups.enumerated() {
            let anchor = group[0]
            let captureID = anchor.segment.captureID
            guard let ref = anchor.manifest.branch, let tip = anchor.manifest.branchTipSHA else {
                throw HydrangeaRestoreError.invalidHistorySegments(
                    "capture \(captureID) names no branch ref or tip")
            }
            for item in group {
                guard item.segment.count == anchor.segment.count,
                    item.segment.coverage == anchor.segment.coverage,
                    item.manifest.branch == ref, item.manifest.branchTipSHA == tip
                else {
                    throw HydrangeaRestoreError.invalidHistorySegments(
                        "capture \(captureID) segments disagree on count, coverage, ref or tip")
                }
            }
            guard group.count == Int(anchor.segment.count) else {
                throw HydrangeaRestoreError.invalidHistorySegments(
                    "capture \(captureID) holds \(group.count) of "
                        + "\(anchor.segment.count) segments")
            }
            for (offset, item) in group.enumerated() {
                guard item.segment.index == UInt32(offset) else {
                    throw HydrangeaRestoreError.invalidHistorySegments(
                        "capture \(captureID) expected segment \(offset), "
                            + "found segment \(item.segment.index)")
                }
            }
            if group.count > 1 {
                for offset in 1..<group.count {
                    let previous = group[offset - 1]
                    guard group[offset].manifest.snapshotSeq
                        == previous.manifest.snapshotSeq + 1
                    else {
                        throw HydrangeaRestoreError.invalidHistorySegments(
                            "capture \(captureID) segments are not adjacent in position")
                    }
                    guard group[offset].manifest.parentManifest == previous.id else {
                        throw HydrangeaRestoreError.invalidHistorySegments(
                            "capture \(captureID) segment \(offset) does not link to its "
                                + "predecessor")
                    }
                }
            }

            if groupIndex == 0 {
                // A later parentless `full` is a restart, and by definition the walk from the
                // selected head lands on it first — so the base of *this* closure being anything
                // other than a parentless full means the closure is not self-contained.
                guard anchor.segment.coverage == .full else {
                    throw HydrangeaRestoreError.invalidHistorySegments(
                        "the closure's base capture \(captureID) is "
                            + "\(anchor.segment.coverage.rawValue), not a full reseed")
                }
                guard anchor.manifest.parentManifest == nil else {
                    throw HydrangeaRestoreError.invalidHistorySegments(
                        "the closure's base capture \(captureID) depends on a parent")
                }
            } else {
                guard anchor.segment.coverage == .selfContainedDelta else {
                    throw HydrangeaRestoreError.invalidHistorySegments(
                        "capture \(captureID) is a full reseed inside the closure")
                }
                guard anchor.manifest.parentManifest == groups[groupIndex - 1].last?.id else {
                    throw HydrangeaRestoreError.invalidHistorySegments(
                        "capture \(captureID) does not link to the previous capture's "
                            + "final segment")
                }
            }
        }

        return groups
    }

    /// Prove the applied history actually reaches what the pin promised.
    ///
    /// Two questions, both asked only after every pack indexed. First, is each unique promised
    /// tip a commit here — `git cat-file -e <tip>^{commit}` per tip, so the failure names the tip
    /// that is missing rather than a batch. Second, is the graph under those tips closed: one
    /// `git rev-list --objects --no-object-names --missing=print` rooted at the promised tips and
    /// nothing else. Rooting it at the tips (rather than `--all`) is deliberate — unrelated refs
    /// an existing destination repository already carries must not get a vote on whether *this*
    /// closure arrived complete, in either direction.
    ///
    /// A nonzero exit, a line this cannot read as an object ID, or any line `--missing=print`
    /// marked with a leading `?` fails the restore.
    func verifyPromisedTips(
        _ pin: HydrangeaMaterializationPin, repoPath: String
    ) async throws {
        var tips: [String] = []
        var seen = Set<String>()
        for branch in pin.branches where seen.insert(branch.tipSHA).inserted {
            tips.append(branch.tipSHA)
        }
        guard !tips.isEmpty else {
            throw HydrangeaRestoreError.invalidHistorySegments("the pin promises no branch")
        }

        for tip in tips {
            let existing = try await git.run(["cat-file", "-e", "\(tip)^{commit}"], in: repoPath)
            guard existing.ok else {
                throw HydrangeaRestoreError.promisedTipMissing(tip)
            }
        }

        // h3-sdk-fix-9 (S8-1): the traversal prints one line per reachable object (41 bytes each for SHA-1), so its
        // honest size has no bound; it goes to a scratch file (the runner's redirected limit, 16 GiB, bounds it; past
        // that the restore fails closed with the runner's refusal) and is read back one chunk at a time, never whole.
        // The scratch folder is made new (a fresh name, not made if it exists), as the snapshotter makes its own, and
        // removed on every way out of this function.
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory
            .appendingPathComponent("hydrangea-verify-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        let listing = scratch.appendingPathComponent("objects")
        let traversal = try await git.runRedirected(
            ["rev-list", "--objects", "--no-object-names", "--missing=print"] + tips,
            in: repoPath, stdoutFile: listing)
        guard traversal.ok else {
            let reason = traversal.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw HydrangeaRestoreError.connectivityCheckFailed(
                reason.isEmpty ? "rev-list exited \(traversal.status)" : reason)
        }
        func check(_ bytes: ArraySlice<UInt8>) throws {
            let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return }
            if line.hasPrefix("?") {
                throw HydrangeaRestoreError.connectivityCheckFailed(
                    "object \(line.dropFirst()) is missing from the applied history")
            }
            guard Self.isObjectID(line) else {
                throw HydrangeaRestoreError.connectivityCheckFailed(
                    "unreadable rev-list output: \(line.prefix(200))")
            }
        }
        let reader = try FileHandle(forReadingFrom: listing)
        defer { try? reader.close() }
        var pending: [UInt8] = []
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            pending.append(contentsOf: chunk)
            var start = pending.startIndex
            while let end = pending[start...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                try check(pending[start..<end])
                start = end + 1
            }
            pending.removeSubrange(..<start)
            // One object ID per line: a "line" this long is no rev-list output (and is never held whole).
            guard pending.count <= 4096 else {
                throw HydrangeaRestoreError.connectivityCheckFailed("unreadable rev-list output: an overlong line")
            }
        }
        try check(pending[...])
    }

    /// A bare object ID as `--no-object-names` prints one: lowercase hex, SHA-1 or SHA-256 wide.
    /// Anything else on that stream means the traversal did not say what this thinks it said,
    /// which is not a result to interpret optimistically.
    private static func isObjectID(_ line: String) -> Bool {
        guard line.count == 40 || line.count == 64 else { return false }
        return line.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    // MARK: - Plumbing

    private func crypto(_ projectUUID: UUID) throws -> HydrangeaCrypto {
        guard let projectKey = keyProvider(projectUUID) else {
            throw HydrangeaRestoreError.keyMissing(projectUUID)
        }
        return HydrangeaCrypto(projectKey: projectKey)
    }

    /// The project-history lane head of whichever device wrote `sessionID`'s history chain, for a
    /// restore whose legacy projection no longer names a single project lane. `nil` when the
    /// session has no history head, or its writer has no lane here.
    private func sessionOwnerProjectLane(
        projectUUID: UUID, sessionID: String, heads: [HydrangeaStreamKey: HydrangeaHead]
    ) async -> String? {
        let sessionKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: sessionID)
        guard let sessionHead = heads[sessionKey],
            let manifest = try? await store.manifest(
                id: sessionHead.manifestID, projectUUID: projectUUID)
        else { return nil }
        let laneKey = HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil),
            writerDeviceID: manifest.ownerDeviceID)
        return await store.writerHeads(projectUUID: projectUUID)[laneKey]?.manifestID
    }

    /// Walk `parentManifest` links from a head to the chain start; returns oldest → newest.
    /// A missing link throws — chain integrity is a precondition (§9.1 step 2). Internal so
    /// the release fence (`HydrangeaLockFence`) reuses the exact same chain/apply plumbing.
    ///
    /// With a ``chainMemo``, the walk stops at the first manifest that heads an already validated
    /// chain and splices that chain in. Manifests are content-addressed and immutable, so the result
    /// is the one a full walk would read — as long as nothing was removed and nothing invalidated
    /// since, which the token taken before the walk proves.
    func chain(
        from headID: String, projectUUID: UUID
    ) async throws -> [(id: String, manifest: HydrangeaManifest)] {
        var token: HydrangeaValidatedClosureMemo.Token?
        if let chainMemo {
            token = chainMemo.token(
                projectUUID: projectUUID,
                removalGeneration: await store.contentRemovalGeneration(projectUUID: projectUUID))
        }
        var entries: [(id: String, manifest: HydrangeaManifest)] = []
        var cursor: String? = headID
        while let id = cursor {
            if let chainMemo, let token,
                let prefix = chainMemo.chain(projectUUID: projectUUID, headID: id, token: token)
            {
                return prefix + entries.reversed()
            }
            guard let manifest = try await store.manifest(id: id, projectUUID: projectUUID)
            else { throw HydrangeaRestoreError.missingManifest(id) }
            entries.append((id, manifest))
            cursor = manifest.parentManifest
        }
        return entries.reversed()
    }

    /// Apply one manifest's git pack into the repo's object store. `--fix-thin` completes
    /// thin packs against the objects earlier chain applications (or origin) provided.
    ///
    /// The pack is **streamed**: each shard is decrypted and written into `index-pack`'s stdin,
    /// and the next shard is not even fetched until the child has swallowed the previous one
    /// (``HydrangeaPayload/decryptedChunks(_:projectUUID:crypto:store:consume:)``). Peak
    /// residency is therefore one 2 MiB plaintext regardless of pack size — no assembled `Data`,
    /// no temporary pack file. A manifest with no shards (a metadata-only segment) spawns
    /// nothing at all.
    ///
    /// A producer failure midstream — a missing shard, a shard that fails authentication — tears
    /// the child down through the same SIGTERM/grace/SIGKILL discipline every other `GitRunner`
    /// call uses and rethrows, so `index-pack` never gets to finish a truncated pack: it either
    /// indexes the whole payload or leaves the object store untouched.
    ///
    /// The bound is ``packStreamIdleTimeout`` — per shard, not per pack. See that constant for why
    /// a total bound was the wrong shape here.
    func apply(
        _ manifest: HydrangeaManifest, crypto: HydrangeaCrypto, repoPath: String
    ) async throws {
        guard manifest.payloadKind == .gitPack, !manifest.shards.isEmpty else { return }
        let store = self.store
        let result = try await git.runStreamingInput(
            ["index-pack", "--fix-thin", "--stdin"], in: repoPath,
            timeout: Self.packStreamIdleTimeout
        ) { sink in
            try await HydrangeaPayload.decryptedChunks(
                manifest.shards, projectUUID: manifest.project.uuid,
                crypto: crypto, store: store
            ) { chunk in
                try await sink.write(chunk)
            }
        }
        guard result.ok else {
            throw HydrangeaRestoreError.packApplyFailed(result.stderr)
        }
    }

    /// How long a streamed pack may go **without progress** before it is called a hang.
    ///
    /// Not a budget for the pack. `runStreamingInput`'s bound is idle-based, so this window is
    /// re-armed by every chunk `index-pack` swallows, and what it actually measures is one step of
    /// the loop: fetch the next shard (possibly across the mesh), decrypt it, hand 2 MiB to the
    /// child. Leaving it at `GitRunner.defaultTimeout` gave a *total* 600 s instead — a multi-
    /// gigabyte history arriving steadily over a slow link was killed as a timeout precisely
    /// because it was working, which is the failure this sizing exists to rule out.
    ///
    /// Five minutes is therefore enormous for what it covers, deliberately: a shard that has not
    /// moved in that long is wedged, not slow, and nothing legitimate spends it. There is no total
    /// bound at all — a caller that wants one composes it from task cancellation, which the
    /// streaming path and both payload walks honour at shard granularity.
    static let packStreamIdleTimeout: TimeInterval = 300
}

/// One snapshot a member is able to restore a session from (§10) — the current head, an ancestor
/// in its live checkpoint segment, or a manifest in a segment the retention ledger still pins.
///
/// `head` is a **locator**, not a head this member holds: for a retained root it is synthesized
/// from the ledger record and carries `retention: nil`, because a restore point asserts nothing
/// about what anyone retains. Feed `head.manifestID` to
/// `materializeWorktree(…, manifestID:)` to restore it.
public struct HydrangeaRestorePoint: Sendable, Equatable {
    /// The snapshot to restore, addressed the way a head addresses one.
    public let head: HydrangeaHead
    /// This is the stream's live head — the point a restore with no explicit manifest lands on.
    public let isCurrent: Bool
    /// The checkpoint that severed this segment, so a caller can say *which* cut a point sits
    /// behind. For every point in the live segment (including the current head), this is the
    /// parentless checkpoint manifest that opened that segment.
    public let checkpointManifestID: String

    public init(head: HydrangeaHead, isCurrent: Bool, checkpointManifestID: String) {
        self.head = head
        self.isCurrent = isCurrent
        self.checkpointManifestID = checkpointManifestID
    }
}
