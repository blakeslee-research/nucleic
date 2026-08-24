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
        case snapshotted(manifestID: String)
    }

    private let git: GitRunner
    private let store: HydrangeaShardStore
    private let keyProvider: HydrangeaShardStore.KeyProvider
    private let dualRefMaintenanceActivated: Bool
    private let newScratchIndexNameActivated: Bool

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

    /// One producer tick for one session worktree. The caller gates scheduling (cadence,
    /// transfer/integrate quiesce); this performs the capture pipeline unconditionally.
    public func snapshotWorktree(_ context: SessionContext) async throws -> Outcome {
        let wt = context.worktreePath
        let projectUUID = context.project.uuid
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        let crypto = HydrangeaCrypto(projectKey: key)

        // 1. Dirty check — cheap, always first.
        let porcelain = try await git.checked(
            ["status", "--porcelain", "--no-renames"], in: wt)
        if porcelain.isEmpty { return .clean }

        // Previous snapshot in this chain (nil at chain start / after a generation bump).
        let previous = try await latestManifest(
            key: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: context.sessionID),
            generation: context.ownerGeneration)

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

        // 4. Skip identical trees.
        if let previous, previous.manifest.worktreeTreeSHA == worktreeTree,
            previous.manifest.indexTreeSHA == indexTree
        {
            return .identical
        }

        // 5. Hidden anchor commits + refs (objects stay reachable across repo `git gc`;
        //    stable negatives for thin packs; invisible to porcelain).
        let seq = (previous?.manifest.snapshotSeq ?? 0) + 1
        let env = Self.identityEnv
        var wtArgs = ["-c", "commit.gpgsign=false", "commit-tree", worktreeTree]
        if let prev = previous?.manifest.wtCommitSHA { wtArgs += ["-p", prev] }
        wtArgs += ["-p", branchTip, "-m", "hydrangea wt snapshot seq=\(seq)"]
        let wtCommit = try await git.checked(wtArgs, in: wt, env: env)

        var idxCommit: String?
        if let indexTree {
            var idxArgs = ["-c", "commit.gpgsign=false", "commit-tree", indexTree]
            if let prev = previous?.manifest.idxCommitSHA { idxArgs += ["-p", prev] }
            idxArgs += ["-m", "hydrangea idx snapshot seq=\(seq)"]
            idxCommit = try await git.checked(idxArgs, in: wt, env: env)
        }
        try await updateAnchorRefs(
            sessionID: context.sessionID, wtCommit: wtCommit, idxCommit: idxCommit,
            repoPath: wt)

        // 6. Thin incremental pack: exactly the new objects. The `^branchTip` negative is safe
        //    because the history stream (§6.6) independently shards the tip's objects — the D1
        //    coupling that makes both streams mandatory.
        var revs = [wtCommit]
        if let idxCommit { revs.append(idxCommit) }
        if let prev = previous?.manifest.wtCommitSHA { revs.append("^\(prev)") }
        if let prev = previous?.manifest.idxCommitSHA { revs.append("^\(prev)") }
        revs.append("^\(branchTip)")
        let pack = try await packObjects(revs: revs, in: wt)

        // 7. Shard + manifest + head.
        let shards = try await HydrangeaPayload.shard(
            pack, projectUUID: projectUUID, crypto: crypto, store: store)
        let manifest = HydrangeaManifest(
            project: context.project, stream: .worktreeSnapshot, sessionID: context.sessionID,
            branch: context.branch, baseSHA: context.baseSHA,
            ownerDeviceID: context.ownerDeviceID, ownerGeneration: context.ownerGeneration,
            snapshotSeq: seq, parentManifest: previous?.id, branchTipSHA: branchTip,
            wtCommitSHA: wtCommit, worktreeTreeSHA: worktreeTree, idxCommitSHA: idxCommit,
            indexTreeSHA: indexTree, indexUnavailable: indexUnavailable, payloadKind: .gitPack,
            shards: shards, createdAtMs: Self.nowMs())
        let manifestID = try await persist(manifest, crypto: crypto)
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
    public func dropAnchorRefs(sessionID: String, repoPath: String) async {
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
        return try await resolveAnchorRef(
            legacyAnchorRef(sessionID: sessionID, leaf: leaf), repoPath: repoPath)
    }

    private func legacyAnchorRef(sessionID: String, leaf: HydrangeaAnchorRefLeaf) -> String {
        "refs/nucleic/carbon/\(sessionID)/\(leaf.rawValue)"
    }

    private func currentAnchorRef(sessionID: String, leaf: HydrangeaAnchorRefLeaf) -> String {
        "refs/nucleic/hydrangea/\(sessionID)/\(leaf.rawValue)"
    }

    private func updateAnchorRefs(
        sessionID: String, wtCommit: String, idxCommit: String?, repoPath: String
    ) async throws {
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

        var commands = [
            "update \(legacyAnchorRef(sessionID: sessionID, leaf: .wt)) \(wtCommit)",
            "update \(currentAnchorRef(sessionID: sessionID, leaf: .wt)) \(wtCommit)",
        ]
        if let idxCommit {
            commands.append(
                "update \(legacyAnchorRef(sessionID: sessionID, leaf: .idx)) \(idxCommit)")
            commands.append(
                "update \(currentAnchorRef(sessionID: sessionID, leaf: .idx)) \(idxCommit)")
        }
        try await runAnchorRefTransaction(commands, repoPath: repoPath)
    }

    private func deleteAnchorRefs(sessionID: String, repoPath: String) async throws {
        guard dualRefMaintenanceActivated else {
            for leaf in HydrangeaAnchorRefLeaf.allCases {
                _ = try? await git.run(
                    ["update-ref", "-d", legacyAnchorRef(sessionID: sessionID, leaf: leaf)],
                    in: repoPath)
            }
            return
        }

        var commands: [String] = []
        for leaf in HydrangeaAnchorRefLeaf.allCases {
            commands.append("delete \(legacyAnchorRef(sessionID: sessionID, leaf: leaf))")
            commands.append("delete \(currentAnchorRef(sessionID: sessionID, leaf: leaf))")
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

    private func runAnchorRefTransaction(_ commands: [String], repoPath: String) async throws {
        let transactionFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-update-ref-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: transactionFile) }
        let input = (["start"] + commands + ["prepare", "commit"]).joined(separator: "\n") + "\n"
        try Data(input.utf8).write(to: transactionFile)
        let result = try await git.runRedirected(
            ["update-ref", "--stdin"], in: repoPath, stdinFile: transactionFile)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git update-ref --stdin", status: result.status, stderr: result.stderr)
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

    private func persist(_ manifest: HydrangeaManifest, crypto: HydrangeaCrypto) async throws -> String {
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id,
            projectUUID: manifest.project.uuid)
        try await store.advanceHead(manifest.head(manifestID: sealed.id))
        return sealed.id
    }

    private static func nowMs() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1000)
    }
}
