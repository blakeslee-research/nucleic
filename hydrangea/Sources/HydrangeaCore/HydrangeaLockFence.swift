import Foundation
import HydrangeaProtocol

// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

/// Same subsystem/category as the lock engine's own logger, so one `LOCKTRACE` grep shows the
/// release, the fence verdict and the resulting block interleaved. Before this the fence was
/// entirely silent: a stuck fence blocked a path with nothing in the archive naming which of the
/// three layers refused, which is what made the 2026-08-20 stall undiagnosable from the outside.
private let fenceLog = Logger(subsystem: "com.nucleic", category: "locks")

/// The observation half of the release fence (docs/HYDRANGEA_SHARDING.md §17.4 stage 2): does
/// *this device* hold a release's `requiredHeads`?
///
/// "Hold" is three-layered, each checked in order:
///
/// 1. **Chain held** — the local store's head for the stream is at or past the required
///    `(generation, seq)`. Heads only advance once every reachable manifest + shard is
///    persisted (the honest-head rule, §8.2 step 3), so this alone proves the *data* is here.
/// 2. **Packs applied** — for a device with a local clone, the history manifests' git packs
///    are in the repo's object store. Applied on demand (idempotent) when missing.
/// 3. **Ref fast-forwarded** — the manifest's named branch ref points at (or past) its
///    `branchTipSHA`. Fast-forward only: a diverged local branch (the §17.8 non-FF row) fails
///    the fence — the lock holds at `releasing`, surfaced like an update-on-grant conflict,
///    never forced.
///
/// The landing host passes trivially (it produced the heads and its refs already contain the
/// landing), so single-host release keeps zero added latency — the degenerate case, not a
/// special case.
public struct HydrangeaLockFence: Sendable {
    private let git: GitRunner
    private let store: HydrangeaShardStore
    private let keyProvider: HydrangeaShardStore.KeyProvider
    /// Resolve a project's local clone root. nil ⇒ no clone on this device — the store-level
    /// check (layer 1) is the whole fence.
    private let repoPath: @Sendable (UUID) -> String?

    public init(
        git: GitRunner = GitRunner(), store: HydrangeaShardStore,
        keyProvider: @escaping HydrangeaShardStore.KeyProvider,
        repoPath: @escaping @Sendable (UUID) -> String?
    ) {
        self.git = git
        self.store = store
        self.keyProvider = keyProvider
        self.repoPath = repoPath
    }

    /// Whether this device satisfies the fence for `heads` — the `HydrangeaLockManager`
    /// `fenceCheck` collaborator. Fails closed: anything unresolved (missing chain, apply
    /// failure, diverged ref) keeps the lock at `releasing`.
    public func satisfied(_ heads: [HydrangeaHead]) async -> Bool {
        for head in heads {
            guard await chainHeld(head) else {
                refused(head, "chain-not-held")
                return false
            }
            if let path = repoPath(head.key.projectUUID) {
                guard await appliedAndFastForwarded(head, repoPath: path) else { return false }
            }
        }
        return true
    }

    /// Name the layer that refused, at `.notice` so it reaches the archive. Every refusal parks the
    /// path in `releasing` and blocks acquires on it, so "which layer said no" is the first thing
    /// anyone debugging a stalled release needs — and the one thing the fence never said.
    private func refused(_ head: HydrangeaHead, _ layer: String) {
        fenceLog.notice(
            "LOCKTRACE fence refused layer=\(layer, privacy: .public) project=\(head.key.projectUUID.uuidString, privacy: .public) gen=\(head.ownerGeneration) seq=\(head.snapshotSeq) manifest=\(head.manifestID, privacy: .public)"
        )
    }

    // MARK: - Layer 1: chain held

    private func chainHeld(_ head: HydrangeaHead) async -> Bool {
        guard let heads = try? await store.strictWriterHeads(
                projectUUID: head.key.projectUUID)
        else { return false }
        let local: HydrangeaHead?
        // Only writer-discriminated streams (project-level history/worktree snapshot) have lanes.
        // Every other stream — every session-scoped one — is stored under `(streamKey, nil)`
        // whatever the head's owner says, so a bare required head there is an exact lookup, not
        // a legacy lane guess. Routing it through the single-named-lane rule below refused it
        // unconditionally (its only lane is always unattributed), parking every session-stream
        // release in `releasing` forever — hundreds of permanent "Syncing files" rows.
        if head.ownerDeviceID == nil,
            HydrangeaStoredHeadKey.isWriterDiscriminated(head.key)
        {
            // A peer that predates writer discrimination releases with no writer named, so
            // `HydrangeaStoredHeadKey(head:)` would build `(streamKey, nil)` and miss every named
            // lane — the release could never be satisfied and the lock parks in `releasing`
            // forever. Resolve it the one non-arbitrary way `HydrangeaShardStore.legacyProjection`
            // does: a bare key names a lane only when the project has exactly one lane for that
            // stream. Two or more and there is no winner to pick, so the fence still refuses.
            let lanes = heads.filter { $0.key.streamKey == head.key }
            // An unattributed lane (writerDeviceID == nil) proves that some head is at this
            // position, not that the writer's is — only a single NAMED lane can stand in.
            local = (lanes.count == 1 && lanes.first?.key.writerDeviceID != nil)
                ? lanes.values.first : nil
        } else {
            local = heads[HydrangeaStoredHeadKey(head: head)]
        }
        guard let local, (local.keyGeneration ?? 1) == (head.keyGeneration ?? 1)
        else { return false }
        // At-or-past suffices only inside the exact writer/key-generation lane: heads are
        // cumulative there, while a foreign writer's higher tuple proves nothing about this pin.
        return local.ownerGeneration > head.ownerGeneration
            || (local.ownerGeneration == head.ownerGeneration
                && local.snapshotSeq >= head.snapshotSeq)
    }

    // MARK: - Layers 2–3: packs applied + ref fast-forwarded

    private func appliedAndFastForwarded(_ head: HydrangeaHead, repoPath: String) async -> Bool {
        let projectUUID = head.key.projectUUID
        guard let manifest = try? await store.manifest(id: head.manifestID, projectUUID: projectUUID)
        else {
            refused(head, "manifest-unreadable")  // absent, or undecryptable with this project key
            return false
        }
        // Only git-pack manifests carry repo content; anything else (a lock-ledger head in a
        // future caller) is satisfied by layer 1 alone.
        guard manifest.payloadKind == .gitPack, let tip = manifest.branchTipSHA else { return true }

        if !(await commitPresent(tip, in: repoPath)) {
            guard await applyChain(upTo: head.manifestID, projectUUID: projectUUID, repoPath: repoPath),
                await commitPresent(tip, in: repoPath)
            else {
                refused(head, "packs-not-applied")
                return false
            }
        }
        guard let ref = manifest.branch else { return true }
        guard await fastForward(ref: ref, to: tip, in: repoPath) else {
            refused(head, "ref-diverged")  // §17.8 — never forced; a human resolves it
            return false
        }
        return true
    }

    private func commitPresent(_ sha: String, in repoPath: String) async -> Bool {
        let result = try? await git.run(["cat-file", "-e", "\(sha)^{commit}"], in: repoPath)
        return result?.ok ?? false
    }

    /// Apply the chain's packs oldest → newest, walking back only to the newest manifest
    /// whose tip is already present (a present commit implies its closure is present in a
    /// full clone — everything older was applied or produced here).
    private func applyChain(upTo headID: String, projectUUID: UUID, repoPath: String) async -> Bool {
        await store.withProjectActivity(project: projectUUID) { [self] in
            await applyChainWithActivity(
                upTo: headID, projectUUID: projectUUID, repoPath: repoPath)
        }
    }

    private func applyChainWithActivity(
        upTo headID: String, projectUUID: UUID, repoPath: String
    ) async -> Bool {
        guard let key = keyProvider(projectUUID) else { return false }
        let crypto = HydrangeaCrypto(projectKey: key)
        let restore = HydrangeaRestore(git: git, store: store, keyProvider: keyProvider)

        var pending: [HydrangeaManifest] = []
        var cursor: String? = headID
        while let id = cursor {
            guard let manifest = try? await store.manifest(id: id, projectUUID: projectUUID)
            else { return false }
            if let tip = manifest.branchTipSHA, await commitPresent(tip, in: repoPath) { break }
            pending.append(manifest)
            cursor = manifest.parentManifest
        }
        for manifest in pending.reversed() {
            guard (try? await restore.apply(manifest, crypto: crypto, repoPath: repoPath)) != nil
            else { return false }
        }
        return true
    }

    /// Fast-forward `ref` to `tip`. Never force: `tip` already an ancestor ⇒ done (the local
    /// branch moved past the landing); diverged ⇒ false (§17.8 — hold at `releasing`,
    /// surface, let a human resolve).
    private func fastForward(ref: String, to tip: String, in repoPath: String) async -> Bool {
        let current = try? await git.run(["rev-parse", "--verify", "--quiet", ref], in: repoPath)
        guard let current, current.ok else {
            // Ref absent locally (e.g. a nested child's session branch) — create it.
            return (try? await git.checked(["update-ref", ref, tip], in: repoPath)) != nil
        }
        let sha = current.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if sha == tip { return true }
        if let past = try? await git.run(["merge-base", "--is-ancestor", tip, sha], in: repoPath),
            past.status == 0
        {
            return true  // local branch already contains the landing
        }
        if let behind = try? await git.run(["merge-base", "--is-ancestor", sha, tip], in: repoPath),
            behind.status == 0
        {
            return (try? await git.checked(["update-ref", ref, tip, sha], in: repoPath)) != nil
        }
        return false  // diverged — never force
    }
}
