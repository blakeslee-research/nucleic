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

    public init(
        git: GitRunner = GitRunner(), store: HydrangeaShardStore,
        keyProvider: @escaping HydrangeaShardStore.KeyProvider
    ) {
        self.git = git
        self.store = store
        self.keyProvider = keyProvider
    }

    /// What a completed worktree restore hands back to session reconstruction.
    public struct RestoredSession: Sendable, Equatable {
        public let branch: String
        public let branchTipSHA: String
        public let baseSHA: String?
        public let worktreePath: String
        /// The snapshot was captured with an unmerged index (spec §6.1 step 2) — everything
        /// restored unstaged; surface the honest note.
        public let indexUnavailable: Bool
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

        // Step 6: replay the staged/unstaged split (D10).
        if let idxTree = target.manifest.indexTreeSHA {
            try await git.checked(["read-tree", idxTree], in: worktreePath)
            // Best effort: non-zero just reports files whose stat differs.
            _ = try? await git.run(["update-index", "--refresh"], in: worktreePath)
        }

        return RestoredSession(
            branch: branch, branchTipSHA: tip, baseSHA: target.manifest.baseSHA,
            worktreePath: worktreePath, indexUnavailable: target.manifest.indexUnavailable)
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
        var file = Data()
        for entry in segments {
            let payload = try await HydrangeaPayload.assemble(
                entry.manifest.shards, projectUUID: projectUUID, crypto: crypto, store: store)
            let offset = Int(entry.manifest.segmentOffset ?? 0)
            // Segments are contiguous by construction; tolerate overlap by truncating back.
            if offset < file.count { file = file.prefix(offset) }
            file.append(payload)
        }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try file.write(to: fileURL)
        return segments.last?.manifest.backendSessionID
    }

    // MARK: - Plumbing

    private func crypto(_ projectUUID: UUID) throws -> HydrangeaCrypto {
        guard let projectKey = keyProvider(projectUUID) else {
            throw HydrangeaRestoreError.keyMissing(projectUUID)
        }
        return HydrangeaCrypto(projectKey: projectKey)
    }

    /// Walk `parentManifest` links from a head to the chain start; returns oldest → newest.
    /// A missing link throws — chain integrity is a precondition (§9.1 step 2). Internal so
    /// the release fence (`HydrangeaLockFence`) reuses the exact same chain/apply plumbing.
    func chain(
        from headID: String, projectUUID: UUID
    ) async throws -> [(id: String, manifest: HydrangeaManifest)] {
        var entries: [(id: String, manifest: HydrangeaManifest)] = []
        var cursor: String? = headID
        while let id = cursor {
            guard let manifest = try await store.manifest(id: id, projectUUID: projectUUID)
            else { throw HydrangeaRestoreError.missingManifest(id) }
            entries.append((id, manifest))
            cursor = manifest.parentManifest
        }
        return entries.reversed()
    }

    /// Apply one manifest's git pack into the repo's object store. `--fix-thin` completes
    /// thin packs against the objects earlier chain applications (or origin) provided.
    func apply(
        _ manifest: HydrangeaManifest, crypto: HydrangeaCrypto, repoPath: String
    ) async throws {
        guard manifest.payloadKind == .gitPack, !manifest.shards.isEmpty else { return }
        let payload = try await HydrangeaPayload.assemble(
            manifest.shards, projectUUID: manifest.project.uuid, crypto: crypto, store: store)
        guard !payload.isEmpty else { return }
        let packFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-restore-\(UUID().uuidString).pack")
        defer { try? FileManager.default.removeItem(at: packFile) }
        try payload.write(to: packFile)
        let result = try await git.runRedirected(
            ["index-pack", "--fix-thin", "--stdin"], in: repoPath, stdinFile: packFile)
        guard result.ok else {
            throw HydrangeaRestoreError.packApplyFailed(result.stderr)
        }
    }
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
