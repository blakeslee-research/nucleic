import Foundation
import HydrangeaProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Every member's on-disk holder of Hydrangea shards and manifests (docs/HYDRANGEA_SHARDING.md §7)
/// — a content-addressed sibling of `TranscriptMirrorStore`. Blobs are ciphertext, write-once,
/// verified against their ID **on every write and on every read** (§7.2): a bit-rotted holder
/// must degrade to "doesn't have it," never poison the mesh.
///
/// Layout (spec §7.1):
///
///     <root>/<projectUUID>/
///       objects/<aa>/<shardID>        aa = first two hex chars; write-once ciphertext
///       objects/quarantine/           blobs that failed verify-on-read
///       manifests/<aa>/<manifestID>   ciphertext CBOR; write-once
///       manifests/quarantine/
///       heads.json                    this member's head per stream (IDs/seqs only — no
///                                     content, no secrets, so plaintext JSON is fine)
///       retention-roots.json          the retained-restore-root shadow ledger (§10, Stage 2a):
///                                     the same kind of plaintext bookkeeping as heads.json —
///                                     manifest IDs and seqs only, never content
///
/// Writes are atomic: temp file in the destination directory, `fsync`, then `rename(2)`.
/// A `put` of an existing ID is a no-op success (idempotent). Eviction of a project is a
/// directory drop, mirroring `TranscriptMirrorStore.removeSource`.
public actor HydrangeaShardStore {
    /// Resolves a project's master key (from the credential vault / escrow). Blob storage and
    /// serving never need it; it is required only to *decode* manifests (`manifest(id:)`) and
    /// to mark reachable shards during GC. A missing key makes GC retain everything — safe.
    public typealias KeyProvider = @Sendable (UUID) -> HydrangeaCrypto.ProjectKey?

    private let root: URL
    private let keyProvider: KeyProvider
    /// Read-through convenience cache for ordinary head queries. GC and head mutations bypass it
    /// so a stale or failed read can never become destructive authority.
    private var headsCache: [UUID: [HydrangeaStreamKey: HydrangeaHead]] = [:]
    /// Read-through convenience cache for the retention shadow ledger, published under exactly
    /// the same rule as ``headsCache``: only after both durable files of a retention transaction
    /// have landed. GC never consults it — it strict-loads, so an unreadable ledger blocks the
    /// pass instead of being papered over by a cached predecessor.
    private var retentionLedgerCache: [UUID: HydrangeaRetentionLedger] = [:]
    /// Last computed ``usage(project:now:)`` per project, with when it was walked — see
    /// ``usageCacheTTL``. Purely a rate limiter on the directory walk; never a source of truth.
    private var usageCache: [UUID: (usage: HydrangeaStoreUsage, computedAt: Date)] = [:]
    /// Counted across complete multi-call operations. The increment/check contain no suspension
    /// point, so either an operation has acquired its lease or GC has begun its synchronous pass.
    private var projectActivityCounts: [UUID: Int] = [:]
    private let removeItem: @Sendable (URL) throws -> Void
    private let writeHeads: @Sendable (Data, URL) throws -> Void

    public init(root: URL, keyProvider: @escaping KeyProvider) {
        self.root = root
        self.keyProvider = keyProvider
        self.removeItem = { try FileManager.default.removeItem(at: $0) }
        self.writeHeads = { try Self.atomicWrite($0, to: $1) }
    }

    /// Deterministic deletion seam for collector failure tests. Production uses the public init.
    init(
        root: URL,
        keyProvider: @escaping KeyProvider,
        removeItem: @escaping @Sendable (URL) throws -> Void
    ) {
        self.root = root
        self.keyProvider = keyProvider
        self.removeItem = removeItem
        self.writeHeads = { try Self.atomicWrite($0, to: $1) }
    }

    /// Deterministic heads persistence seam for cache-publication failure tests.
    init(
        root: URL,
        keyProvider: @escaping KeyProvider,
        writeHeads: @escaping @Sendable (Data, URL) throws -> Void
    ) {
        self.root = root
        self.keyProvider = keyProvider
        self.removeItem = { try FileManager.default.removeItem(at: $0) }
        self.writeHeads = writeHeads
    }

    // MARK: - Shards

    /// Store one shard blob. Verifies `SHA256(ciphertext) == expectedID` before anything
    /// touches disk; rejects on mismatch (spec §7.2). Idempotent for an already-held ID.
    public func putShard(ciphertext: Data, expectedID: String, projectUUID: UUID) throws {
        try put(ciphertext, expectedID: expectedID, in: objectsDir(projectUUID))
    }

    /// A verified shard blob, or nil when absent — including when the on-disk copy fails
    /// verification, in which case it is quarantined so this holder honestly stops claiming it.
    public func shard(id: String, projectUUID: UUID) -> Data? {
        verifiedRead(id: id, in: objectsDir(projectUUID))
    }

    /// Whether a verified-on-write shard blob is present (no read/verify — presence only).
    public func hasShard(id: String, projectUUID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: blobURL(id, in: objectsDir(projectUUID)).path)
    }

    // MARK: - Manifests

    public func putManifest(ciphertext: Data, expectedID: String, projectUUID: UUID) throws {
        try put(ciphertext, expectedID: expectedID, in: manifestsDir(projectUUID))
    }

    /// The verified ciphertext of a manifest (what a mirror serves to a peer — no key needed).
    public func manifestBlob(id: String, projectUUID: UUID) -> Data? {
        verifiedRead(id: id, in: manifestsDir(projectUUID))
    }

    /// Decrypt + decode a held manifest. nil when not held (or quarantined on failed verify);
    /// throws `.keyMissing` when the blob is held but this member has no project key.
    public func manifest(id: String, projectUUID: UUID) throws -> HydrangeaManifest? {
        guard let blob = verifiedRead(id: id, in: manifestsDir(projectUUID)) else { return nil }
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        return try HydrangeaManifest.open(blob, with: HydrangeaCrypto(projectKey: key))
    }

    /// Shard IDs referenced by `manifest` that this store does not hold — what a mirror
    /// fetches before it may advance its head (the honest-head rule, spec §8.2 step 3).
    public func missingShards(for manifest: HydrangeaManifest) -> [String] {
        let dir = objectsDir(manifest.project.uuid)
        return manifest.shards.map(\.id).filter {
            !FileManager.default.fileExists(atPath: blobURL($0, in: dir).path)
        }
    }

    // MARK: - Heads

    public func heads(projectUUID: UUID) -> [HydrangeaStreamKey: HydrangeaHead] {
        loadHeads(projectUUID)
    }

    /// Advance a stream head, enforcing the §10 fencing rule with no exceptions: a head moves
    /// only to a strictly higher `(ownerGeneration, snapshotSeq)`. A stale-generation manifest
    /// may be *stored* (as a chain ancestor) but can never become a head.
    public func advanceHead(_ head: HydrangeaHead) throws {
        // Mutations always start from the durable map. A convenience-read cache entry must never
        // authorize replacing a heads file that is currently unreadable or malformed.
        var heads = try loadHeadsStrict(head.key.projectUUID)
        let previous = heads[head.key]
        if let current = previous {
            let advances =
                head.ownerGeneration > current.ownerGeneration
                || (head.ownerGeneration == current.ownerGeneration
                    && head.snapshotSeq > current.snapshotSeq)
            guard advances else {
                throw HydrangeaStoreError.staleHead(current: current, attempted: head)
            }
        }
        heads[head.key] = head
        // Stage 2a: fold the advance into the retention shadow ledger in the same transaction,
        // so a retention-bearing head can never be durable while the roots it names are not. A
        // recognised assertion into a ledger-less store must propagate an adoption failure: no
        // head is safer than a durable claim with no ledger. Only an already-unreadable ledger is
        // left byte-for-byte alone (GC blocks on it), while a retention-nil legacy head keeps the
        // old best-effort path so replication can never be stalled by ledger trouble.
        let ledger: HydrangeaRetentionLedger?
        if Self.recognisedRetention(head) == nil {
            ledger = try? foldedRetentionLedger(
                advancing: &heads, head: head, previous: previous, checkpoint: false)
        } else {
            switch retentionLedgerState(head.key.projectUUID) {
            case .absent, .present:
                ledger = try foldedRetentionLedger(
                    advancing: &heads, head: head, previous: previous, checkpoint: false)
            case .unreadable:
                ledger = try? foldedRetentionLedger(
                    advancing: &heads, head: head, previous: previous, checkpoint: false)
            }
        }
        try commitRetentionTransaction(
            heads: heads, ledger: ledger, projectUUID: head.key.projectUUID)
    }

    // MARK: - Retention roots (spec §10 — the Stage-2a shadow ledger)

    /// This store's retained-restore-root bookkeeping for a project, or nil when the project has
    /// never had one (a pre-Stage-2a store that has not checkpointed). A convenience read: an
    /// unreadable ledger answers nil here, exactly as ``heads(projectUUID:)`` answers empty.
    /// Successful reads are cached; deletion decisions strict-load instead and block.
    public func retentionLedger(project: UUID) -> HydrangeaRetentionLedger? {
        if let cached = retentionLedgerCache[project] { return cached }
        guard let ledger = try? loadRetentionLedgerStrict(project) else { return nil }
        retentionLedgerCache[project] = ledger
        return ledger
    }

    /// Strict, read-only ledger access for discovery and restore. A genuinely absent file is nil;
    /// every unreadable state throws. This never populates a cache and never reconciles or writes.
    public func readRetentionLedger(project: UUID) throws -> HydrangeaRetentionLedger? {
        try loadRetentionLedgerStrict(project)
    }

    /// Commit a checkpoint's head and the root it pins in one transaction — the Package-3 seam.
    ///
    /// `head` must carry a recognised ``HydrangeaHeadRetention``: this is the write that severs
    /// the previous chain, so the assertion travelling with the head *is* the licence the rest of
    /// the mesh will read. The store validates monotonicity exactly as ``advanceHead`` does,
    /// validates that the assertion is *true* (see
    /// ``validateCheckpointRetention(_:head:previous:page:)``), records every declared root as
    /// ``HydrangeaRetainedRootState/active`` — plus the head this advance displaces, whether or not
    /// the producer remembered to declare it — stamps the stream, and only then writes
    /// `retention-roots.json`, `heads.json`, and the caches, in that order. Once it returns, the
    /// stream's ``HydrangeaRetentionStreamLedger/advertisedRoots`` is exactly the head's declared
    /// set: the head on disk is what gossip sends, so the two cannot be allowed to disagree.
    ///
    /// Unlike ``advanceHead`` this throws rather than proceeding when the ledger cannot be read or
    /// created: a checkpoint whose retention never reached disk is precisely the state that would
    /// let a later pass delete the root it severed.
    @discardableResult
    public func advanceHeadWithRetention(
        _ head: HydrangeaHead
    ) throws -> HydrangeaRetentionStreamLedger {
        guard let declared = Self.recognisedRetention(head) else {
            throw HydrangeaStoreError.retentionRequired(key: head.key)
        }
        var heads = try loadHeadsStrict(head.key.projectUUID)
        let previous = heads[head.key]
        if let current = previous {
            let advances =
                head.ownerGeneration > current.ownerGeneration
                || (head.ownerGeneration == current.ownerGeneration
                    && head.snapshotSeq > current.snapshotSeq)
            guard advances else {
                throw HydrangeaStoreError.staleHead(current: current, attempted: head)
            }
        }
        // Validated against the ledger *as it stands*: the fold below inserts the declared roots,
        // so checking after it would check its own output.
        let page: HydrangeaRetentionStreamLedger?
        switch retentionLedgerState(head.key.projectUUID) {
        case .present(let existing): page = existing[head.key]
        case .absent: page = nil
        case .unreadable(let error): throw error
        }
        try Self.validateCheckpointRetention(
            declared, head: head, previous: previous, page: page)
        heads[head.key] = head
        guard let ledger = try foldedRetentionLedger(
            advancing: &heads, head: head, previous: previous, checkpoint: true)
        else { throw HydrangeaStoreError.retentionLedgerUnavailable(head.key.projectUUID) }
        try commitRetentionTransaction(
            heads: heads, ledger: ledger, projectUUID: head.key.projectUUID)
        return ledger.streams.first { $0.key == head.key }
            ?? HydrangeaRetentionStreamLedger(key: head.key)
    }

    /// Create the ledger for a project that has none, adopting whatever a pre-Stage-2a store
    /// already holds (see ``adoptedRetentionLedger(project:heads:additionalClosureRoots:)``).
    /// Idempotent: an existing ledger is returned untouched. Throws when the audit cannot be
    /// completed, in which case no ledger is written — an incomplete ledger would under-retain,
    /// and no ledger at all only over-retains.
    @discardableResult
    public func ensureRetentionLedger(project: UUID) throws -> HydrangeaRetentionLedger {
        switch retentionLedgerState(project) {
        case .present(let ledger):
            retentionLedgerCache[project] = ledger
            return ledger
        case .unreadable(let error):
            throw error
        case .absent:
            let heads = try loadHeadsStrict(project)
            let ledger = try adoptedRetentionLedger(project: project, heads: heads)
            try commitRetentionTransaction(heads: heads, ledger: ledger, projectUUID: project)
            return ledger
        }
    }

    /// Re-derive the ledger's agreement with `heads.json` without advancing anything, persisting
    /// the result when it changed. This is where the old-writer gap rule runs for heads that were
    /// written by some other path: a bare head whose stamp still matches the ledger's has merely
    /// lost the field in a round-trip and is rehydrated from what we recorded, while a bare head
    /// *newer* than the stamp raises the stream's sticky ``HydrangeaRetentionStreamLedger/legacyWriterGap``.
    /// An absent ledger is left absent — adoption is never triggered from here.
    @discardableResult
    public func reconcileRetentionLedger(project: UUID) throws -> HydrangeaRetentionLedger? {
        let existing: HydrangeaRetentionLedger
        switch retentionLedgerState(project) {
        case .absent: return nil
        case .unreadable(let error): throw error
        case .present(let ledger): existing = ledger
        }
        var heads = try loadHeadsStrict(project)
        var ledger = existing
        let originalHeads = heads
        for head in heads.values.sorted(by: {
            ($0.key.stream.rawValue, $0.key.sessionID ?? "")
                < ($1.key.stream.rawValue, $1.key.sessionID ?? "")
        }) {
            heads[head.key] = Self.fold(
                head: head, previous: nil, checkpoint: false, into: &ledger)
        }
        let normalized = ledger.normalized()
        guard normalized != existing || heads != originalHeads else {
            retentionLedgerCache[project] = existing
            return existing
        }
        try commitRetentionTransaction(heads: heads, ledger: normalized, projectUUID: project)
        return normalized
    }

    // MARK: - GC (spec §7.3 — mirror-autonomous, pure local rules, no delete verbs anywhere)

    /// Hold a counted activity lease across a complete operation that may make several store calls.
    /// GC observes the count synchronously on this actor and skips rather than racing a partial write.
    public func withProjectActivity<Result: Sendable>(
        project: UUID,
        operation: @escaping @Sendable () async throws -> Result
    ) async rethrows -> Result {
        projectActivityCounts[project, default: 0] += 1
        defer {
            let remaining = projectActivityCounts[project, default: 1] - 1
            projectActivityCounts[project] = remaining == 0 ? nil : remaining
        }
        return try await operation()
    }

    /// - Parameter fullModePolicy: The capability-gated Stage-2b input. `reportOnly` and
    ///   `orphanOnly` ignore it entirely — their candidate sets are Stage 2a's, byte for byte —
    ///   and `.full` refuses to plan without it, so a caller that cannot vouch for the fleet
    ///   snapshot simply passes nil and gets the unauthorized outcome it had before.
    public func collectGarbage(
        project: UUID,
        policy: HydrangeaRetention = HydrangeaRetention(),
        mode: HydrangeaGCMode = .reportOnly,
        now: Date = Date(),
        fullModePolicy: HydrangeaGCFullModePolicy? = nil
    ) -> HydrangeaGCProjectReport {
        var report = HydrangeaGCProjectReport(
            projectUUID: project, mode: mode, outcome: mode == .reportOnly ? .reportOnly : .completed,
            startedAt: now, completedAt: now)

        if projectActivityCounts[project, default: 0] > 0 {
            report.outcome = .skippedBusy
            return report
        }
        // Full mode's admission gate, decided before a single byte of the store is read so that
        // every refusal below is provably zero-deletion. A nil policy keeps the pre-Stage-2b
        // outcome exactly: the capability is what authorizes planning, and its absence is not a
        // metadata defect but simply an unauthorized caller.
        var fullModeDetail: HydrangeaGCFullModeDetail?
        if mode == .full {
            guard let fullModePolicy else {
                report.outcome = .blockedRetentionCapability
                report.blockedReason = .init(code: .retentionCapabilityUnavailable)
                report.fullMode = HydrangeaGCFullModeDetail(status: .blockedFleetCapability)
                return report
            }
            if let refusal = Self.fullModeRefusal(
                fullModePolicy, retention: policy, now: now)
            {
                report.outcome = .blockedRetentionMetadata
                report.blockedReason = .init(code: refusal.code)
                report.fullMode = refusal.detail
                return report
            }
            fullModeDetail = HydrangeaGCFullModeDetail(
                status: .ready,
                formatVersion: fullModePolicy.retainedRootFormatVersion,
                fleetSnapshotAt: fullModePolicy.fleetSnapshotAt,
                rosterDigest: fullModePolicy.rosterDigest)
        }
        guard let key = keyProvider(project) else {
            report.outcome = .skippedKeyMissing
            report.blockedReason = .init(code: .keyMissing)
            return report
        }

        let crypto = HydrangeaCrypto(projectKey: key)
        let manifestURLs: [URL]
        let shardURLs: [URL]
        let quarantineURLs: [URL]
        do {
            manifestURLs = try garbageCollectionBlobFiles(in: manifestsDir(project))
                .sorted { $0.path < $1.path }
            shardURLs = try garbageCollectionBlobFiles(in: objectsDir(project))
                .sorted { $0.path < $1.path }
            quarantineURLs = try (
                garbageCollectionQuarantineFiles(in: manifestsDir(project))
                    + garbageCollectionQuarantineFiles(in: objectsDir(project))
            ).sorted { $0.path < $1.path }
        } catch {
            report.outcome = .blockedStoreUnreadable
            report.blockedReason = .init(code: .storeUnreadable)
            return report
        }
        var manifests: [String: (url: URL, manifest: HydrangeaManifest)] = [:]
        for url in manifestURLs {
            let id = url.lastPathComponent
            guard let blob = try? Data(contentsOf: url),
                  HydrangeaCrypto.blobID(blob) == id,
                  let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                  manifest.project.uuid == project
            else {
                report.outcome = .blockedUnreadableManifest
                report.blockedReason = .init(code: .unreadableManifest, manifestID: id)
                return report
            }
            manifests[id] = (url, manifest)
        }

        guard let heads = garbageCollectionHeads(project) else {
            report.outcome = .blockedHeadsUnreadable
            report.blockedReason = .init(code: .headsUnreadable)
            return report
        }

        // The shadow ledger is a *root set*, so an unreadable one can only be read as "unknown",
        // never as "no roots". Every deleting mode stops here rather than plan against a root set
        // it cannot see; a genuinely absent ledger is the pre-Stage-2a store, whose candidate set
        // stays byte-for-byte the Stage-1 one.
        let retentionLedger: HydrangeaRetentionLedger?
        switch retentionLedgerState(project) {
        case .absent:
            guard !heads.values.contains(where: { Self.recognisedRetention($0) != nil }) else {
                // Correct transactions make this impossible. Treat a durable retention claim
                // without its shadow ledger as unknown roots, never as a Stage-1 deletion licence.
                report.outcome = .blockedRetentionLedgerMissing
                report.blockedReason = .init(code: .retentionLedgerMissing)
                return report
            }
            retentionLedger = nil
        case .present(let ledger):
            retentionLedger = ledger
        case .unreadable:
            report.outcome = .blockedRetentionLedgerUnreadable
            report.blockedReason = .init(code: .retentionLedgerUnreadable)
            return report
        }

        // Stage 1 had exactly one root set: every current local head. Stage 2a adds the ledger's
        // still-pinned roots — only a `retired` root stops being a root — and walks every
        // parentManifest transitively from both. Session lifecycle never weakens this rule, and
        // a ledger can only ever *add* roots, so it can only ever shrink the candidate set.
        var reachedManifestIDs = Set<String>()
        var reachedShardIDs = Set<String>()
        /// Marks one root set, returning the id whose closure this store cannot complete.
        func mark(roots: [String]) -> String? {
            var pending = roots.sorted(by: >)
            while let id = pending.popLast() {
                guard let entry = manifests[id] else { return id }
                guard reachedManifestIDs.insert(id).inserted else { continue }
                for shard in entry.manifest.shards {
                    let shardURL = blobURL(shard.id, in: objectsDir(project))
                    guard let values = try? shardURL.resourceValues(
                              forKeys: [.isRegularFileKey]),
                          values.isRegularFile == true,
                          let blob = try? Data(contentsOf: shardURL),
                          HydrangeaCrypto.blobID(blob) == shard.id
                    else { return id }
                    reachedShardIDs.insert(shard.id)
                }
                if let parent = entry.manifest.parentManifest { pending.append(parent) }
            }
            return nil
        }
        if let incomplete = mark(roots: heads.values.map(\.manifestID)) {
            report.outcome = .blockedIncompleteHead
            report.blockedReason = .init(code: .incompleteHead, manifestID: incomplete)
            return report
        }
        if let incomplete = mark(roots: retentionLedger?.markedRootManifestIDs ?? []) {
            // A root this store declared it retains, whose graph it can no longer complete. That
            // is exactly the shape of the loss Stage 2a exists to prevent, so the pass stops
            // rather than reclaim the rest of that root's segment around the hole.
            report.outcome = .blockedIncompleteRetainedRoot
            report.blockedReason = .init(code: .incompleteRetainedRoot, manifestID: incomplete)
            return report
        }

        // Stage 2b, full mode only. Everything above is the unconditional reachability floor:
        // nothing reachable from a current head or a non-retired ledger root is a candidate in
        // *any* mode. The only thing that lowers that floor is a root transitioning to `retired`,
        // and the transition below is derived structurally, committed durably, and only then
        // allowed to change what the mark phase reaches.
        var preRetirementManifestIDs = Set<String>()
        var preRetirementShardIDs = Set<String>()
        if mode == .full, let fullModePolicy {
            preRetirementManifestIDs = reachedManifestIDs
            preRetirementShardIDs = reachedShardIDs
            let plan = Self.structuralRetirementPlan(
                ledger: retentionLedger, heads: heads, manifests: manifests, policy: fullModePolicy)
            var detail = fullModeDetail ?? HydrangeaGCFullModeDetail(status: .ready)
            detail.status = plan.status
            detail.currentHeadRoots = heads.count
            detail.retainedRestoreRoots = plan.markedRoots
            detail.permanentRoots = plan.permanentRoots
            detail.checkpointSegments = plan.segments
            detail.kProtectedManifests = plan.kProtected
            fullModeDetail = detail

            if let retiredLedger = plan.ledger, let retiredHeads = plan.heads {
                // Retirement is the inverse of an additive checkpoint transaction: withdraw the
                // head assertion first, then retire the ledger records. A tear therefore leaves
                // an already-withdrawn head over-pinned by the old ledger, never an advertised
                // root that the ledger has stopped marking.
                do {
                    try commitRetentionTransaction(
                        heads: retiredHeads, ledger: retiredLedger, projectUUID: project,
                        direction: .retirement)
                } catch {
                    detail.status = .blockedRetentionLedger
                    report.outcome = .blockedRetentionMetadata
                    report.blockedReason = .init(code: .retentionTransitionFailed)
                    report.fullMode = detail
                    return report
                }
                reachedManifestIDs.removeAll()
                reachedShardIDs.removeAll()
                // The post-transaction roots are a strict subset of the head + ledger roots whose
                // complete closures were verified above, so re-verification cannot discover a new
                // gap. Rebuild only the reachability sets used to select candidates.
                func remarkPreviouslyVerified(_ roots: [String]) {
                    var pending = roots
                    while let id = pending.popLast(),
                          let entry = manifests[id]
                    {
                        guard reachedManifestIDs.insert(id).inserted else { continue }
                        reachedShardIDs.formUnion(entry.manifest.shards.map(\.id))
                        if let parent = entry.manifest.parentManifest { pending.append(parent) }
                    }
                }
                remarkPreviouslyVerified(retiredHeads.values.map(\.manifestID))
                remarkPreviouslyVerified(retiredLedger.markedRootManifestIDs)
            }
        }

        struct Candidate {
            let url: URL
            let id: String
            let bytes: UInt64
        }
        func agedCandidate(_ url: URL, cutoff: Date) -> Candidate? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let mtime = attributes[.modificationDate] as? Date,
                  mtime < cutoff
            else { return nil }
            let bytes = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            return Candidate(url: url, id: url.lastPathComponent, bytes: bytes)
        }

        let sweepCutoff = now.addingTimeInterval(-policy.sweepMinAge)
        let manifestCandidates = manifestURLs.compactMap { url -> Candidate? in
            guard !reachedManifestIDs.contains(url.lastPathComponent) else { return nil }
            return agedCandidate(url, cutoff: sweepCutoff)
        }
        let manifestCandidateIDs = Set(manifestCandidates.map(\.id))

        // A manifest that remains after this pass must retain every shard it references. This
        // includes young orphans and, below, any eligible orphan whose deletion fails.
        var protectedShardIDs = reachedShardIDs
        for (id, entry) in manifests where !manifestCandidateIDs.contains(id) {
            for shard in entry.manifest.shards { protectedShardIDs.insert(shard.id) }
        }

        report.manifestFilesEligible = manifestCandidates.count
        report.manifestBytesEligible = manifestCandidates.reduce(0) { $0 + $1.bytes }

        // What full mode released that orphan mode could not: the candidates that *were* reachable
        // before this pass retired their roots. The rest of the eligible set is the same
        // unreachable-past-the-age-floor content `orphanOnly` would have found.
        if fullModeDetail != nil {
            let released = manifestCandidates.filter { preRetirementManifestIDs.contains($0.id) }
            fullModeDetail?.fullManifestFilesEligible = released.count
            fullModeDetail?.fullManifestBytesEligible = released.reduce(0) { $0 + $1.bytes }
        }

        let shardCandidates = shardURLs.compactMap { url -> Candidate? in
            guard !protectedShardIDs.contains(url.lastPathComponent) else { return nil }
            return agedCandidate(url, cutoff: sweepCutoff)
        }
        let quarantineCutoff = now.addingTimeInterval(-policy.quarantineMinAge)
        let quarantineCandidates = quarantineURLs.compactMap {
            agedCandidate($0, cutoff: quarantineCutoff)
        }

        if mode == .reportOnly {
            report.shardFilesEligible = shardCandidates.count
            report.shardBytesEligible = shardCandidates.reduce(0) { $0 + $1.bytes }
            report.quarantineFilesEligible = quarantineCandidates.count
            report.quarantineBytesEligible = quarantineCandidates.reduce(0) { $0 + $1.bytes }
            return report
        }

        var deletedAnything = false
        func recordFailure(_ candidate: Candidate, kind: HydrangeaGCDeletionFailure.Kind, _ error: Error) {
            report.deletionFailures += 1
            guard report.deletionFailureSamples.count < HydrangeaGCProjectReport.maximumFailureSamples
            else { return }
            report.deletionFailureSamples.append(.init(
                kind: kind, fileID: candidate.id, message: String(describing: error)))
        }

        // Manifests first: interruption can leave harmless orphan shards, never a manifest whose
        // payload this pass already removed. A failed manifest delete dynamically protects shards.
        for candidate in manifestCandidates {
            do {
                try removeItem(candidate.url)
                deletedAnything = true
                report.manifestFilesRemoved += 1
                report.manifestBytesRemoved += candidate.bytes
            } catch {
                recordFailure(candidate, kind: .manifest, error)
                if let manifest = manifests[candidate.id]?.manifest {
                    for shard in manifest.shards { protectedShardIDs.insert(shard.id) }
                }
            }
        }

        let actionableShardCandidates = shardCandidates.filter {
            !protectedShardIDs.contains($0.id)
        }
        report.shardFilesEligible = actionableShardCandidates.count
        report.shardBytesEligible = actionableShardCandidates.reduce(0) { $0 + $1.bytes }
        if fullModeDetail != nil {
            let released = actionableShardCandidates.filter { preRetirementShardIDs.contains($0.id) }
            fullModeDetail?.fullShardFilesEligible = released.count
            fullModeDetail?.fullShardBytesEligible = released.reduce(0) { $0 + $1.bytes }
        }
        for candidate in actionableShardCandidates {
            do {
                try removeItem(candidate.url)
                deletedAnything = true
                report.shardFilesRemoved += 1
                report.shardBytesRemoved += candidate.bytes
            } catch {
                recordFailure(candidate, kind: .shard, error)
            }
        }

        report.quarantineFilesEligible = quarantineCandidates.count
        report.quarantineBytesEligible = quarantineCandidates.reduce(0) { $0 + $1.bytes }
        for candidate in quarantineCandidates {
            do {
                try removeItem(candidate.url)
                deletedAnything = true
                report.quarantineFilesRemoved += 1
                report.quarantineBytesRemoved += candidate.bytes
            } catch {
                recordFailure(candidate, kind: .quarantine, error)
            }
        }
        if deletedAnything { usageCache[project] = nil }
        report.fullMode = fullModeDetail
        return report
    }

    // MARK: - Full-mode planner (spec §7.3 rule 1, Stage 2b — capability-gated, ships dark)

    /// The admission gate's metadata half. Every answer here is a zero-deletion refusal decided
    /// before the store is opened, because a policy this build cannot fully understand is not a
    /// weaker licence to delete — it is no licence at all.
    private static func fullModeRefusal(
        _ policy: HydrangeaGCFullModePolicy,
        retention: HydrangeaRetention,
        now: Date
    ) -> (code: HydrangeaGCBlockedReason.Code, detail: HydrangeaGCFullModeDetail)? {
        func refuse(
            _ code: HydrangeaGCBlockedReason.Code, _ status: HydrangeaGCFullModeDetail.Status
        ) -> (HydrangeaGCBlockedReason.Code, HydrangeaGCFullModeDetail) {
            (code, HydrangeaGCFullModeDetail(
                status: status,
                formatVersion: policy.retainedRootFormatVersion,
                fleetSnapshotAt: policy.fleetSnapshotAt,
                rosterDigest: policy.rosterDigest))
        }
        // The roots this planner reasons about are written in one vocabulary. A policy quoting a
        // different one is describing roots whose states this build cannot read as it means them.
        guard policy.retainedRootFormatVersion == HydrangeaHeadRetention.version else {
            return refuse(.retentionFormatVersionUnsupported, .blockedHeadVocabulary)
        }
        // K is the coverage the pass must leave standing. K < 1 asks for a chain with no restore
        // point at all, which no policy may express by arithmetic accident.
        guard policy.snapshotManifestsPerChain >= 1 else {
            return refuse(.retentionCoverageUnsatisfiable, .blockedCheckpointCoverage)
        }
        // An empty roster is a vacuous gate: it would authorize a pass on behalf of nobody, which
        // reads identically to authorizing it on behalf of everybody.
        guard !policy.applicableDeviceIDs.isEmpty else {
            return refuse(.retentionFleetScopeEmpty, .blockedFleetCapability)
        }
        // F7 validates the policy content the store can prove for itself. The node remains the
        // fleet authority — only it can say which devices are applicable and attested — but a
        // carried or internally inconsistent capability is no licence to delete.
        guard policy.rosterDigest
                == HydrangeaGCFullModePolicy.rosterDigest(for: policy.applicableDeviceIDs)
        else {
            return refuse(.retentionFleetRosterDigestMismatch, .blockedFleetCapability)
        }
        guard now.timeIntervalSince(policy.fleetSnapshotAt)
                <= HydrangeaGCFullModePolicy.fullModePolicyMaxAge
        else {
            return refuse(.retentionFleetSnapshotStale, .blockedFleetCapability)
        }
        // Archived and unknown are both refusals, and deliberately by the same code: an archived
        // project's chains are exactly what §7.3 preserves indefinitely, and an unknown one is a
        // batch this caller could not complete. Neither is a project to reclaim bytes from.
        guard policy.projectLifecycle == .active else {
            return refuse(.retentionProjectLifecycleUnknown, .blockedLifecycle)
        }
        // The ex-replica rule stays blocked pending authoritative replica-set membership. The
        // caller is asserting a fact no source in this build can confirm, so the pass declines
        // rather than quietly demote the assertion to an ordinary full pass.
        guard !retention.projectUnretained else {
            return refuse(.retentionReplicaStateUnavailable, .blockedReplicaState)
        }
        return nil
    }

    /// What one pass may retire, and what it must leave standing.
    private struct RetirementPlan {
        /// Non-nil only when at least one root actually transitions, so a pass that changes
        /// nothing writes nothing.
        var ledger: HydrangeaRetentionLedger?
        /// The heads committed with `ledger`. Retirement withdraws the same roots from the
        /// current head's wire assertion in the transaction that makes them collectable.
        var heads: [HydrangeaStreamKey: HydrangeaHead]?
        var status: HydrangeaGCFullModeDetail.Status
        var markedRoots = 0
        var permanentRoots = 0
        var segments = 0
        var kProtected = 0
    }

    /// Re-derives retirement *structurally*, from checkpoint-segment coverage of K, rather than
    /// trusting the recorded `retirementEligible` state. A root omitted from a head's assertion
    /// because of staleness or a generation handover is indistinguishable from one deliberately
    /// withdrawn, and reading that under-claim as consent would collect precisely what a member
    /// promised to keep. Recognition of what a head retains is the *store's* rule
    /// (`recognisedRetention`) everywhere, never the coordinator's prefetch predicate, which
    /// deliberately answers nil for an explicit known-empty claim — a licence, not an absence.
    private static func structuralRetirementPlan(
        ledger: HydrangeaRetentionLedger?,
        heads: [HydrangeaStreamKey: HydrangeaHead],
        manifests: [String: (url: URL, manifest: HydrangeaManifest)],
        policy: HydrangeaGCFullModePolicy
    ) -> RetirementPlan {
        // No ledger at all is the pre-Stage-2a store: no root can be retired because none was
        // ever recorded. The unconditional orphan floor still runs; only retirement is off.
        guard let ledger else {
            return RetirementPlan(
                ledger: nil, heads: nil, status: .blockedRetentionLedger)
        }
        var plan = RetirementPlan(ledger: nil, heads: nil, status: .ready)
        var updated = ledger
        var updatedHeads = heads
        var changed = false
        var sawGap = false
        var sawUnrecognisedHead = false
        var sawInactiveLifecycle = false
        let k = policy.snapshotManifestsPerChain

        for page in ledger.streams {
            var stream = page
            let head = heads[page.key]
            let live = stream.ledger.filter { $0.state != .retired }
            plan.markedRoots += live.count

            // Permanent by rule, and therefore never counted against K either: `legacyPreserved`
            // (nothing here can establish whether it was severed or lost), and any root from an
            // owner generation the current head has left behind — that is another device's
            // history, which this member's local bound has no standing to shorten. A page with no
            // current head has neither a generation to compare nor a segment to measure, so all
            // of its roots are permanent for this pass.
            let inherentlyPermanent = live.filter { record in
                record.state == .legacyPreserved
                    || head.map { $0.ownerGeneration != record.root.ownerGeneration } ?? true
            }.count
            plan.permanentRoots += inherentlyPermanent

            guard page.key.stream == .worktreeSnapshot, let head else {
                // Full-mode retirement is defined only for a current worktree stream. Everything
                // else on a legacy page stays permanent, including same-generation records that
                // were not counted by the generation rule above.
                plan.permanentRoots += live.count - inherentlyPermanent
                continue
            }
            // Only the manifest author may shorten its assertion. Rewriting a peer-folded head at
            // the same tuple would create permanently divergent head bytes across the fleet.
            guard manifests[head.manifestID]?.manifest.ownerDeviceID == policy.localDeviceID else {
                plan.permanentRoots += live.count - inherentlyPermanent
                continue
            }
            // Archived and unknown sessions' reachable chains are never collected. The lifecycle
            // comes from the policy's complete batch — it is never inferred from what happens to
            // be live locally, because absence from a live-only view is not evidence of archival.
            guard policy.lifecycle(ofSession: page.key.sessionID) == .active else {
                sawInactiveLifecycle = true
                plan.permanentRoots += live.count - inherentlyPermanent
                continue
            }
            // Sticky and one-way: a writer that cannot speak retention has moved this stream, so
            // this member can no longer establish what that writer keeps. The stream retires
            // nothing this pass; the project's other streams are unaffected.
            if stream.legacyWriterGap {
                sawGap = true
                plan.permanentRoots += live.count - inherentlyPermanent
                continue
            }
            // Use the store's recognition rule, including its explicit-known-empty reading. The
            // ledger is durable evidence of roots, but only a recognised current assertion can be
            // rewritten transactionally to withdraw the roots structural coverage releases.
            guard let recognised = recognisedRetention(head) else {
                sawUnrecognisedHead = true
                plan.permanentRoots += live.count - inherentlyPermanent
                continue
            }

            plan.segments += 1
            // Coverage, newest-to-oldest. The live segment's own manifests are restore points —
            // §7.3 rule 1 bounds *manifests per chain*, not checkpoints — so a segment already
            // holding K needs no prior boundary root at all. Otherwise boundary segments are
            // taken newest-first until K is covered.
            var visitedManifestIDs = Set<String>()
            let covered = segmentManifestCount(
                from: head.manifestID, manifests: manifests, cap: k,
                visitedManifestIDs: &visitedManifestIDs)
            var needed = max(0, k - covered)
            plan.kProtected += min(covered, k)

            // The boundary roots that may compete for the remaining K slots, newest first. The
            // current head is not one of them, and neither is anything permanent.
            let boundaries = stream.ledger.indices.filter { index in
                let record = stream.ledger[index]
                return (record.state == .active || record.state == .retirementEligible)
                    && record.root.ownerGeneration == head.ownerGeneration
                    && record.root.manifestID != head.manifestID
            }.sorted { lhs, rhs in
                let left = stream.ledger[lhs].root
                let right = stream.ledger[rhs].root
                return (right.snapshotSeq, right.manifestID) < (left.snapshotSeq, left.manifestID)
            }
            var retiredIDs = Set<String>()
            for index in boundaries {
                if needed > 0 {
                    // A retained boundary is the tip of a parent-linked checkpoint segment. Keep
                    // the whole newest segment when any of it is needed, and count its manifests
                    // toward K; treating the root itself as one manifest over-retains whenever a
                    // segment contains more than one snapshot.
                    plan.segments += 1
                    let coverage = segmentManifestCount(
                        from: stream.ledger[index].root.manifestID,
                        manifests: manifests,
                        cap: needed,
                        visitedManifestIDs: &visitedManifestIDs)
                    needed -= coverage
                    plan.kProtected += coverage
                    continue
                }
                stream.ledger[index].state = .retired
                retiredIDs.insert(stream.ledger[index].root.manifestID)
                changed = true
            }
            if !retiredIDs.isEmpty {
                // Keep the wire assertion and shadow ledger truthful in the same heads-first
                // retirement transaction. Leaving a retired id advertised would make the next
                // producer (or an old-writer rehydration) re-activate a root whose bytes this pass
                // just freed.
                let advertised = recognised.retainedRestoreRoots.filter {
                    !retiredIDs.contains($0.manifestID)
                }
                stream.advertisedRoots = advertised.map(\.manifestID)
                updatedHeads[page.key] = HydrangeaHead(
                    key: head.key, manifestID: head.manifestID,
                    ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                    keyMissing: head.keyMissing,
                    retention: HydrangeaHeadRetention(
                        v: recognised.v, retainedRestoreRoots: advertised))
            }
            updated.upsert(stream)
        }

        if changed {
            plan.ledger = updated.normalized()
            plan.heads = updatedHeads
        }
        if plan.segments > 0 && (sawGap || sawUnrecognisedHead || sawInactiveLifecycle) {
            plan.status = .partiallyBlocked
        } else if sawGap {
            plan.status = .blockedLegacyWriterGap
        } else if sawUnrecognisedHead {
            plan.status = .blockedHeadVocabulary
        } else if sawInactiveLifecycle {
            plan.status = .blockedLifecycle
        }
        return plan
    }

    /// How many manifests one checkpoint segment holds — its tip, then back along
    /// `parentManifest` to the parentless checkpoint that opened it. Capped at `cap` because the
    /// only question K asks is how much of the remaining coverage this segment supplies, which
    /// keeps every walk bounded by K rather than by the age of the chain.
    private static func segmentManifestCount(
        from headID: String,
        manifests: [String: (url: URL, manifest: HydrangeaManifest)],
        cap: Int,
        visitedManifestIDs: inout Set<String>
    ) -> Int {
        var cursor: String? = headID
        var count = 0
        var walkedManifestIDs = Set<String>()
        while let id = cursor, count < cap {
            guard let entry = manifests[id] else { return count }
            guard walkedManifestIDs.insert(id).inserted else { return count }
            if visitedManifestIDs.insert(id).inserted { count += 1 }
            cursor = entry.manifest.parentManifest
        }
        return count
    }

    // MARK: - Usage (spec §12 — what the Hydrangea Viewer reports)

    /// How long a computed usage tally is served before the directories are walked again.
    /// The viewer polls faster than this on purpose: heads and peer lag stay live, while the
    /// blob counts — which move slowly and cost a full directory walk on a store holding tens
    /// of thousands of blobs — refresh on their own, slower cadence.
    static let usageCacheTTL: TimeInterval = 10

    /// Blob counts + bytes on disk for one project. A directory walk, never a decrypt: this
    /// needs no project key, so a keyless mirror can still report honestly what it is holding.
    ///
    /// Recomputed from the filesystem at most every ``usageCacheTTL``, so a viewer polling on a
    /// short cadence can't starve the producer of this actor — and because each refresh is a
    /// fresh walk rather than a running total, the figures can never drift from what's on disk.
    public func usage(project: UUID, now: Date = Date()) -> HydrangeaStoreUsage {
        if let cached = usageCache[project],
            now.timeIntervalSince(cached.computedAt) < Self.usageCacheTTL
        {
            return cached.usage
        }
        let objects = tally(objectsDir(project))
        let manifests = tally(manifestsDir(project))
        let usage = HydrangeaStoreUsage(
            shardCount: objects.live,
            manifestCount: manifests.live,
            quarantinedCount: objects.quarantined + manifests.quarantined,
            bytes: objects.bytes + manifests.bytes)
        usageCache[project] = (usage, now)
        return usage
    }

    /// Recursive count/size of a fan-out directory, splitting `quarantine/` out from the live
    /// blobs — quarantined bytes are still on disk, but this holder has stopped claiming them
    /// (§7.2), so they must not inflate the "held" counts.
    private func tally(_ dir: URL) -> (live: Int, quarantined: Int, bytes: UInt64) {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return (0, 0, 0) }
        var live = 0
        var quarantined = 0
        var bytes: UInt64 = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                values.isRegularFile == true,
                !url.lastPathComponent.hasPrefix(".tmp-")
            else { continue }
            bytes += UInt64(values.fileSize ?? 0)
            if url.deletingLastPathComponent().lastPathComponent == "quarantine" {
                quarantined += 1
            } else {
                live += 1
            }
        }
        return (live, quarantined, bytes)
    }

    /// Every project this store holds anything for (its top-level directories) — how a
    /// serve-all-heads request enumerates without a separate registry.
    public func knownProjects() -> [UUID] {
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return dirs.compactMap { UUID(uuidString: $0.lastPathComponent) }
    }

    /// Drop everything held for a project — a directory drop (spec §7.1).
    public func evict(project: UUID) throws {
        headsCache[project] = nil
        retentionLedgerCache[project] = nil
        usageCache[project] = nil  // the directory is about to go; never serve its old tally
        let dir = projectDir(project)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Verified blob IO

    private func put(_ ciphertext: Data, expectedID: String, in dir: URL) throws {
        let actual = HydrangeaCrypto.blobID(ciphertext)
        guard actual == expectedID else {
            throw HydrangeaStoreError.idMismatch(expected: expectedID, actual: actual)
        }
        let dst = blobURL(expectedID, in: dir)
        if FileManager.default.fileExists(atPath: dst.path) { return }  // idempotent
        try Self.atomicWrite(ciphertext, to: dst)
    }

    private func verifiedRead(id: String, in dir: URL) -> Data? {
        let url = blobURL(id, in: dir)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard HydrangeaCrypto.blobID(data) == id else {
            quarantine(url, in: dir)
            return nil
        }
        return data
    }

    private func quarantine(_ url: URL, in dir: URL) {
        let qDir = dir.appendingPathComponent("quarantine", isDirectory: true)
        try? FileManager.default.createDirectory(at: qDir, withIntermediateDirectories: true)
        let dst = qDir.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dst)
        try? FileManager.default.moveItem(at: url, to: dst)
    }

    /// Temp-in-destination-directory + fsync + `rename(2)`: a crash leaves either the old
    /// state or the new file, never a partial blob under its content address.
    private static func atomicWrite(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        try data.write(to: tmp)
        #if os(Windows)
        // Windows cannot use the POSIX recipe: there is no `fsync` (durability rides
        // `MOVEFILE_WRITE_THROUGH`), and the CRT's `rename` **fails** when the destination exists
        // rather than replacing it — which for a content-addressed store would turn every
        // idempotent re-write of an already-present blob into an error. `MoveFileExW` with
        // REPLACE_EXISTING is the atomic-replace primitive, and `Data.write` has already flushed
        // the file's own contents.
        do {
            try WindowsAtomicMove.replace(from: tmp.path, to: url.path)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw HydrangeaStoreError.io("\(error)")
        }
        #else
        let fd = open(tmp.path, O_RDONLY)
        if fd >= 0 {
            fsync(fd)
            close(fd)
        }
        guard rename(tmp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            throw HydrangeaStoreError.io(String(cString: strerror(errno)))
        }
        #endif
    }

    // MARK: - Layout

    private func projectDir(_ uuid: UUID) -> URL {
        root.appendingPathComponent(uuid.uuidString, isDirectory: true)
    }

    private func objectsDir(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("objects", isDirectory: true)
    }

    private func manifestsDir(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("manifests", isDirectory: true)
    }

    private func blobURL(_ id: String, in dir: URL) -> URL {
        dir.appendingPathComponent(String(id.prefix(2)), isDirectory: true)
            .appendingPathComponent(id)
    }

    /// Strictly enumerate a live fan-out for GC. A genuinely absent directory is an empty store;
    /// every other root or child enumeration failure aborts the project before planning begins.
    private func garbageCollectionBlobFiles(in dir: URL) throws -> [URL] {
        do {
            let values = try dir.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                throw HydrangeaStoreError.io("GC fan-out root is not a directory: \(dir.path)")
            }
        } catch {
            guard isMissingFileError(error) else { throw error }
            return []
        }
        // After the root has been observed, even ENOENT is an enumeration race and blocks.
        let fanouts = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var files: [URL] = []
        for sub in fanouts where sub.lastPathComponent != "quarantine" {
            let values = try sub.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                throw HydrangeaStoreError.io("GC fan-out is not a directory: \(sub.path)")
            }
            files += try FileManager.default.contentsOfDirectory(
                at: sub, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        }
        return files.filter { !$0.lastPathComponent.hasPrefix(".tmp-") }
    }

    private func garbageCollectionQuarantineFiles(in dir: URL) throws -> [URL] {
        let quarantine = dir.appendingPathComponent("quarantine", isDirectory: true)
        do {
            let values = try quarantine.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                throw HydrangeaStoreError.io(
                    "GC quarantine root is not a directory: \(quarantine.path)")
            }
        } catch {
            guard isMissingFileError(error) else { throw error }
            return []
        }
        // After the root has been observed, even ENOENT is an enumeration race and blocks.
        return try FileManager.default.contentsOfDirectory(
            at: quarantine, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { !$0.lastPathComponent.hasPrefix(".tmp-") }
    }

    // MARK: - Heads persistence

    private func headsURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("heads.json")
    }

    private func loadHeads(_ uuid: UUID) -> [HydrangeaStreamKey: HydrangeaHead] {
        if let cached = headsCache[uuid] { return cached }
        do {
            let map = try loadHeadsStrict(uuid)
            headsCache[uuid] = map
            return map
        } catch {
            // Preserve the convenience API's historic empty result. Strict loading already turns
            // genuine absence into a cacheable empty map; errors reach here and are never cached.
            return [:]
        }
    }

    /// Durable source of truth for GC and every head mutation. An absent file is a valid empty
    /// root set; read, decode, project-validation, and duplicate-key failures all throw.
    private func loadHeadsStrict(
        _ uuid: UUID
    ) throws -> [HydrangeaStreamKey: HydrangeaHead] {
        do {
            let data = try Data(contentsOf: headsURL(uuid))
            let list = try JSONDecoder().decode([HydrangeaHead].self, from: data)
            var map: [HydrangeaStreamKey: HydrangeaHead] = [:]
            for head in list {
                guard head.key.projectUUID == uuid else {
                    throw HydrangeaStoreError.io("heads.json contains another project")
                }
                guard map[head.key] == nil else {
                    throw HydrangeaStoreError.io("heads.json contains a duplicate stream key")
                }
                map[head.key] = head
            }
            return map
        } catch {
            if isMissingFileError(error) { return [:] }
            throw error
        }
    }

    private func garbageCollectionHeads(
        _ uuid: UUID
    ) -> [HydrangeaStreamKey: HydrangeaHead]? {
        try? loadHeadsStrict(uuid)
    }

    private func isMissingFileError(_ error: Error) -> Bool {
        func isMissing(_ error: NSError) -> Bool {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                return true
            }
            if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return true }
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                return isMissing(underlying)
            }
            return false
        }
        return isMissing(error as NSError)
    }

    private func persistHeads(_ heads: [HydrangeaStreamKey: HydrangeaHead], projectUUID: UUID) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let list = heads.values.sorted {
            ($0.key.stream.rawValue, $0.key.sessionID ?? "")
                < ($1.key.stream.rawValue, $1.key.sessionID ?? "")
        }
        try writeHeads(try encoder.encode(list), headsURL(projectUUID))
    }

    // MARK: - Retention ledger persistence

    private func retentionLedgerURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("retention-roots.json")
    }

    /// The three answers a ledger read can have. Collapsing `unreadable` into `absent` is the one
    /// mistake that would turn a corrupt file into a licence to delete every pinned root, so the
    /// distinction is carried in the type rather than in a comment.
    private enum RetentionLedgerState {
        case absent
        case present(HydrangeaRetentionLedger)
        case unreadable(Error)
    }

    private func retentionLedgerState(_ uuid: UUID) -> RetentionLedgerState {
        do {
            guard let ledger = try loadRetentionLedgerStrict(uuid) else { return .absent }
            return .present(ledger)
        } catch {
            return .unreadable(error)
        }
    }

    /// Durable source of truth for retained restore roots, strict in the same way
    /// ``loadHeadsStrict(_:)`` is. A *genuinely absent* file — Cocoa's no-such-file or a POSIX
    /// ENOENT, exactly as the heads loader tests it — is `nil`: a store that has never
    /// checkpointed legitimately has no ledger. Every other outcome throws: an I/O error, a
    /// decode failure, an unrecognised `v`, a foreign project, a duplicate stream key, a
    /// duplicate or empty root within one stream. Callers turn a throw into "retain everything",
    /// never into "nil".
    private func loadRetentionLedgerStrict(_ uuid: UUID) throws -> HydrangeaRetentionLedger? {
        let data: Data
        do {
            data = try Data(contentsOf: retentionLedgerURL(uuid))
        } catch {
            if isMissingFileError(error) { return nil }
            throw error
        }
        let ledger = try JSONDecoder().decode(HydrangeaRetentionLedger.self, from: data)
        guard ledger.v == HydrangeaRetentionLedger.version else {
            throw HydrangeaStoreError.io(
                "retention-roots.json speaks unknown version \(ledger.v)")
        }
        var seenKeys = Set<HydrangeaStreamKey>()
        for stream in ledger.streams {
            guard stream.key.projectUUID == uuid else {
                throw HydrangeaStoreError.io("retention-roots.json contains another project")
            }
            guard seenKeys.insert(stream.key).inserted else {
                throw HydrangeaStoreError.io(
                    "retention-roots.json contains a duplicate stream key")
            }
            var seenRoots = Set<String>()
            for record in stream.ledger {
                guard !record.root.manifestID.isEmpty else {
                    throw HydrangeaStoreError.io("retention-roots.json contains an empty root")
                }
                guard seenRoots.insert(record.root.manifestID).inserted else {
                    throw HydrangeaStoreError.io(
                        "retention-roots.json contains a duplicate root")
                }
            }
        }
        return ledger
    }

    private enum RetentionTransactionDirection {
        case additive
        case retirement
    }

    /// Direction-aware two-file retention transaction. Additive paths keep Stage 2a's
    /// ledger-first order, so a tear can only over-pin. Retirement reverses the writes: the head
    /// withdraws its assertion before the ledger marks those roots retired, so its tear can also
    /// only over-pin. Caches publish only after both writes and are dropped after every failure.
    private func commitRetentionTransaction(
        heads: [HydrangeaStreamKey: HydrangeaHead],
        ledger: HydrangeaRetentionLedger?,
        projectUUID: UUID,
        direction: RetentionTransactionDirection = .additive
    ) throws {
        let normalizedLedger = ledger?.normalized()
        func persistLedgerIfChanged() throws {
            if let normalizedLedger,
               try loadRetentionLedgerStrict(projectUUID) != normalizedLedger
            {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try Self.atomicWrite(
                    try encoder.encode(normalizedLedger), to: retentionLedgerURL(projectUUID))
            }
        }
        do {
            switch direction {
            case .additive:
                try persistLedgerIfChanged()
                try persistHeads(heads, projectUUID: projectUUID)
            case .retirement:
                try persistHeads(heads, projectUUID: projectUUID)
                try persistLedgerIfChanged()
            }
        } catch {
            headsCache[projectUUID] = nil
            retentionLedgerCache[projectUUID] = nil
            throw error
        }
        // Publish only committed state.
        headsCache[projectUUID] = heads
        if let normalizedLedger { retentionLedgerCache[projectUUID] = normalizedLedger }
    }

    /// A retention assertion this build understands. An unrecognised `v` is *unknown*, which is
    /// what an absent one is too — never empty (spec §10) — so both fall through to the
    /// old-writer rules rather than being read as "this member retains nothing".
    private static func recognisedRetention(_ head: HydrangeaHead) -> HydrangeaHeadRetention? {
        guard let retention = head.retention,
              retention.v == HydrangeaHeadRetention.version
        else { return nil }
        return retention
    }

    /// The two things a checkpoint's assertion must be true about before it is allowed to become
    /// durable. A local record would satisfy neither: the head is what gossip carries, so the
    /// declaration is the only part of this transaction any other member can act on.
    ///
    /// 1. It names the head it displaces, with this checkpoint as that root's successor. A
    ///    checkpoint is a parentless manifest, so its predecessor is severed by construction —
    ///    and an assertion that omits it asks the mesh to keep nothing while this member quietly
    ///    keeps the segment alone. A mirror running orphan-only GC would then reclaim a restore
    ///    point its owner deliberately retains, which is loss on the far side of a sync.
    /// 2. It names nothing this member has never heard of: every declared root is already recorded
    ///    in this stream's page, already advertised by the head being displaced (the page can have
    ///    been deleted under us by a downgrade — the previous head's own assertion is still
    ///    evidence of what we last gossiped), or is that displaced head itself. Anything else is a
    ///    claim with no provenance, and advertising it would promise a closure nobody can serve.
    private static func validateCheckpointRetention(
        _ declared: HydrangeaHeadRetention,
        head: HydrangeaHead,
        previous: HydrangeaHead?,
        page: HydrangeaRetentionStreamLedger?
    ) throws {
        var known = Set(page?.ledger.map(\.root.manifestID) ?? [])
        if let previous {
            guard declared.retainedRestoreRoots.contains(where: {
                $0.manifestID == previous.manifestID
                    && $0.successorCheckpointManifestID == head.manifestID
            }) else {
                throw HydrangeaStoreError.severedRootUndeclared(
                    key: head.key, manifestID: previous.manifestID)
            }
            known.insert(previous.manifestID)
            for root in recognisedRetention(previous)?.retainedRestoreRoots ?? [] {
                known.insert(root.manifestID)
            }
        }
        for root in declared.retainedRestoreRoots where !known.contains(root.manifestID) {
            throw HydrangeaStoreError.retentionRootUnknown(
                key: head.key, manifestID: root.manifestID)
        }
    }

    /// Fold one head advance into the ledger, adopting one first if the project has none and the
    /// head has something to say. Returns nil when the ledger must be left exactly as it is —
    /// there is none and none is needed, or the advance is a bare Stage-1 head into a store that
    /// has never had one. Throws when the ledger exists but cannot be read, or when adoption
    /// cannot complete its audit; `advanceHead` propagates adoption failure for a recognised claim
    /// but preserves the legacy best-effort path, while the checkpoint seam always throws.
    private func foldedRetentionLedger(
        advancing heads: inout [HydrangeaStreamKey: HydrangeaHead],
        head: HydrangeaHead,
        previous: HydrangeaHead?,
        checkpoint: Bool
    ) throws -> HydrangeaRetentionLedger? {
        var ledger: HydrangeaRetentionLedger
        switch retentionLedgerState(head.key.projectUUID) {
        case .present(let existing):
            ledger = existing
        case .unreadable(let error):
            throw error
        case .absent:
            // Nothing to record and nothing recorded: a Stage-1 store keeps behaving like one,
            // which is what keeps its GC candidate set byte-for-byte identical.
            guard checkpoint || Self.recognisedRetention(head) != nil else { return nil }
            // Adopt against the union of the pre- and post-advance root sets *and* whatever this
            // head declares, so nothing the advance can account for is mistaken for legacy debris
            // and pinned permanently. The declared roots matter most on a mirror, which has no
            // previous head to name: the segment arrives severed, and adopting it as debris would
            // freeze it outside the retirement lifecycle the owner drives.
            ledger = try adoptedRetentionLedger(
                project: head.key.projectUUID, heads: heads,
                additionalClosureRoots: (previous.map { [$0.manifestID] } ?? [])
                    + (Self.recognisedRetention(head)?.retainedRestoreRoots.map(\.manifestID)
                        ?? []))
        }
        heads[head.key] = Self.fold(
            head: head, previous: previous, checkpoint: checkpoint, into: &ledger)
        return ledger.normalized()
    }

    /// The whole old-writer/new-writer decision for one stream, in one place. Returns the head to
    /// persist, which differs from the one passed in only when a round-trip dropped a retention
    /// the ledger can rehydrate verbatim.
    private static func fold(
        head: HydrangeaHead,
        previous: HydrangeaHead?,
        checkpoint: Bool,
        into ledger: inout HydrangeaRetentionLedger
    ) -> HydrangeaHead {
        let existing = ledger.streams.first { $0.key == head.key }
        // Stage 2a deliberately pages only worktree snapshots. Existing pages from an earlier
        // Stage-2a build are still folded fail-closed, but a retention-nil non-worktree advance
        // never creates one (native transcript rebases must leave their abandoned segments free).
        guard existing != nil || head.key.stream == .worktreeSnapshot else { return head }
        var stream = existing ?? HydrangeaRetentionStreamLedger(key: head.key)
        var persisted = head

        if let declared = recognisedRetention(head) {
            var seenDeclared = Set<String>()
            let uniqueRoots = declared.retainedRestoreRoots.filter {
                seenDeclared.insert($0.manifestID).inserted
            }
            if uniqueRoots.count != declared.retainedRestoreRoots.count {
                // Never persist a file our own strict reader will reject. A duplicated peer claim
                // is ambiguous, so retain the first copy, expose the gap, and gossip only that
                // readable subset instead of wedging this project permanently.
                stream.legacyWriterGap = true
                persisted = HydrangeaHead(
                    key: head.key, manifestID: head.manifestID,
                    ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                    keyMissing: head.keyMissing,
                    retention: HydrangeaHeadRetention(
                        v: declared.v, retainedRestoreRoots: uniqueRoots))
            }
            // The head is the wire truth: what this stream advertises is exactly what the head on
            // disk says, never a superset assembled here. The checkpoint seam refuses a head that
            // fails to name the root it severs, so the two sets agree by the time we get here.
            stream.advertisedRoots = uniqueRoots.map(\.manifestID)
            var retained = Set(stream.advertisedRoots)
            for root in uniqueRoots { stream.record(root, as: .active) }
            if checkpoint, let previous, !retained.contains(previous.manifestID) {
                // Only reachable for a checkpoint that did not come through
                // `advanceHeadWithRetention` (which rejects exactly this shape): retain more than
                // the producer declared rather than less. Kept locally, but *not* advertised —
                // this member never claims on the wire to have been asked for something no head
                // of ours says.
                stream.record(
                    HydrangeaRetainedRestoreRoot(
                        manifestID: previous.manifestID,
                        ownerGeneration: previous.ownerGeneration,
                        snapshotSeq: previous.snapshotSeq,
                        successorCheckpointManifestID: head.manifestID),
                    as: .active)
                retained.insert(previous.manifestID)
            }
            // Retirement, and the only thing that starts it: a root a *later* retention-bearing
            // head no longer names has had its licence withdrawn by the member entitled to
            // withdraw it. Still marked, still undeletable in Stage 2a — `retirementEligible` is
            // "the policy that pinned it has expired", not "collectable" — but no longer `active`,
            // which is what a later stage's handshake reads. `legacyPreserved` is permanent and
            // `retired` is already past this point, so neither is ever moved by an omission.
            for index in stream.ledger.indices
            where stream.ledger[index].state == .active
                && !retained.contains(stream.ledger[index].root.manifestID)
            {
                stream.ledger[index].state = .retirementEligible
            }
            stream.head = HydrangeaRetentionHeadStamp(head)
        } else if let stamp = stream.head {
            if stamp.matches(head) {
                // Same head, field gone: an old writer round-tripped `heads.json` and dropped a
                // key it does not know. Nothing changed, so what we recorded is still true and
                // may be put back — but never for a stream already known to have a gap, where
                // the ledger is no longer evidence of what that writer actually retains.
                if !stream.legacyWriterGap, let rehydrated = stream.rehydratedRetention() {
                    persisted = HydrangeaHead(
                        key: head.key, manifestID: head.manifestID,
                        ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                        keyMissing: head.keyMissing, retention: rehydrated)
                }
            } else {
                // A head *newer* than anything we stamped, carrying no assertion at all. The one
                // thing this must never become is "and therefore it retains nothing": the writer
                // is simply one that cannot speak the vocabulary, so the stream's roots are
                // frozen — permanently, until a later design says otherwise.
                stream.legacyWriterGap = true
                stream.head = HydrangeaRetentionHeadStamp(head)
            }
        } else {
            stream.head = HydrangeaRetentionHeadStamp(head)
        }

        ledger.upsert(stream)
        return persisted
    }

    /// Build the first ledger for a store that predates the retention vocabulary.
    ///
    /// A strict graph audit, with Stage 1's rules and Stage 1's intolerance: every manifest is
    /// verified against its content address, decrypted, decoded, and checked to belong to this
    /// project, and every head closure must be complete. The maximal tips of whatever the head
    /// closure does *not* reach are the segments an earlier build severed with no way to say so,
    /// and they are pinned ``HydrangeaRetainedRootState/legacyPreserved`` — permanently, because
    /// nothing on this member can ever establish that they became unwanted rather than merely
    /// unreachable.
    ///
    /// Any enumeration, decode, or key failure throws, and the caller writes no ledger at all
    /// this pass. That is the deliberate asymmetry: an incomplete ledger under-retains forever,
    /// while no ledger only means another pass tries again.
    private func adoptedRetentionLedger(
        project: UUID,
        heads: [HydrangeaStreamKey: HydrangeaHead],
        additionalClosureRoots: [String] = []
    ) throws -> HydrangeaRetentionLedger {
        guard let key = keyProvider(project) else {
            throw HydrangeaStoreError.keyMissing(project)
        }
        let crypto = HydrangeaCrypto(projectKey: key)
        let urls = try garbageCollectionBlobFiles(in: manifestsDir(project))
            .sorted { $0.path < $1.path }
        var manifests: [String: HydrangeaManifest] = [:]
        for url in urls {
            let id = url.lastPathComponent
            guard let blob = try? Data(contentsOf: url),
                  HydrangeaCrypto.blobID(blob) == id,
                  let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                  manifest.project.uuid == project
            else {
                throw HydrangeaStoreError.io(
                    "retention adoption cannot audit manifest \(id)")
            }
            manifests[id] = manifest
        }

        var reached = Set<String>()
        var pending = heads.values.map(\.manifestID).sorted(by: >)
        while let id = pending.popLast() {
            guard let manifest = manifests[id] else {
                throw HydrangeaStoreError.io(
                    "retention adoption cannot reach head manifest \(id)")
            }
            guard reached.insert(id).inserted else { continue }
            if let parent = manifest.parentManifest { pending.append(parent) }
        }
        // The extra roots are the advance's own before/after pair. A missing one is not a hole in
        // the audit — there is simply nothing of it here to preserve — so it is skipped, not
        // thrown on, unlike a head this store claims to hold.
        pending = additionalClosureRoots.sorted(by: >)
        while let id = pending.popLast() {
            guard let manifest = manifests[id], reached.insert(id).inserted else { continue }
            if let parent = manifest.parentManifest { pending.append(parent) }
        }

        // Stage 2a is worktree-only: history, native-transcript, and lock severances keep their
        // Stage-1 collectability and do not acquire pages merely because this project was adopted.
        var streams: [HydrangeaStreamKey: HydrangeaRetentionStreamLedger] = [:]
        for head in heads.values where head.key.stream == .worktreeSnapshot {
            var stream = HydrangeaRetentionStreamLedger(key: head.key)
            stream.head = HydrangeaRetentionHeadStamp(head)
            if let declared = Self.recognisedRetention(head) {
                stream.advertisedRoots = declared.retainedRestoreRoots.map(\.manifestID)
                for root in declared.retainedRestoreRoots { stream.record(root, as: .active) }
            }
            streams[head.key] = stream
        }
        let severed = manifests.filter {
            !reached.contains($0.key) && $0.value.stream == .worktreeSnapshot
        }
        let claimedParents = Set(severed.values.compactMap(\.parentManifest))
        for (id, manifest) in severed.sorted(by: { $0.key < $1.key })
        where !claimedParents.contains(id) {
            let streamKey = HydrangeaStreamKey(
                projectUUID: project, stream: manifest.stream, sessionID: manifest.sessionID)
            var stream = streams[streamKey]
                ?? HydrangeaRetentionStreamLedger(key: streamKey)
            // No successor checkpoint is knowable here: the build that severed this segment had
            // no vocabulary to name one. The empty id says exactly that, and never reaches the
            // wire — a legacyPreserved root is not advertised.
            stream.record(
                HydrangeaRetainedRestoreRoot(
                    manifestID: id, ownerGeneration: manifest.ownerGeneration,
                    snapshotSeq: manifest.snapshotSeq, successorCheckpointManifestID: ""),
                as: .legacyPreserved)
            streams[streamKey] = stream
        }
        return HydrangeaRetentionLedger(streams: Array(streams.values)).normalized()
    }
}

/// Stage-1 age floors plus compatibility inputs retained for existing callers and full-mode tests.
/// The reachability planner intentionally ignores the first three fields in every mode: as of
/// Stage 2b, `.full` takes K and lifecycle from `HydrangeaGCFullModePolicy` instead, and reads
/// `projectUnretained` only to refuse.
public struct HydrangeaRetention: Sendable {
    /// The single shipped K used by full-mode policy construction and restore-point discovery.
    public static let defaultSnapshotManifestsPerChain = 8

    /// Ignored by the planner. `.full` takes K from `HydrangeaGCFullModePolicy` so that the bound
    /// arrives with the capability that authorizes applying it, not from an unauthenticated
    /// per-call knob.
    public var snapshotManifestsPerChain: Int
    /// Ignored: session lifecycle comes from the full-mode policy's complete batch, never from a
    /// caller-supplied drop list.
    public var droppedSessionIDs: Set<String>
    /// Ignored by `reportOnly` and `orphanOnly`. Under `.full` it is a refusal, not an input —
    /// the ex-replica rule stays blocked pending authoritative replica-set membership.
    public var projectUnretained: Bool
    /// Never delete a live blob younger than this (protects shards that landed before
    /// their manifest). Default 48 h.
    public var sweepMinAge: TimeInterval
    /// Quarantine is not reachable content, but its residue is retained for diagnosis for 14 days.
    public var quarantineMinAge: TimeInterval

    public init(
        snapshotManifestsPerChain: Int = HydrangeaRetention.defaultSnapshotManifestsPerChain,
        droppedSessionIDs: Set<String> = [],
        projectUnretained: Bool = false, sweepMinAge: TimeInterval = 48 * 3600,
        quarantineMinAge: TimeInterval = 14 * 24 * 3600
    ) {
        self.snapshotManifestsPerChain = snapshotManifestsPerChain
        self.droppedSessionIDs = droppedSessionIDs
        self.projectUnretained = projectUnretained
        self.sweepMinAge = sweepMinAge
        self.quarantineMinAge = quarantineMinAge
    }
}

/// What one project occupies in a member's store (spec §12's read-only view). Counts are of
/// *blobs held*, so a quarantined blob is tallied apart from the live ones even though its
/// bytes are still on disk — `bytes` is the honest disk footprint, `shardCount` the honest claim.
public struct HydrangeaStoreUsage: Codable, Sendable, Equatable {
    public var shardCount: Int
    public var manifestCount: Int
    public var quarantinedCount: Int
    /// Total bytes across shards, manifests, and quarantine (excludes `heads.json`, which is
    /// bookkeeping, not held content).
    public var bytes: UInt64

    public init(
        shardCount: Int = 0, manifestCount: Int = 0, quarantinedCount: Int = 0, bytes: UInt64 = 0
    ) {
        self.shardCount = shardCount
        self.manifestCount = manifestCount
        self.quarantinedCount = quarantinedCount
        self.bytes = bytes
    }

    /// Nothing held at all — the viewer's genuine empty state, as opposed to the hardcoded one
    /// it used to show unconditionally.
    public var isEmpty: Bool { shardCount == 0 && manifestCount == 0 && quarantinedCount == 0 }

    private enum CodingKeys: String, CodingKey {
        case shardCount, manifestCount, quarantinedCount, bytes
    }
}

public enum HydrangeaGCMode: String, Codable, Sendable, Equatable {
    case reportOnly
    case orphanOnly
    case full
}

/// Owner-activated 2026-08-26: `.orphanOnly` reclaims only unreachable content past the 48 h
/// sweep / 14 d quarantine floors; declared/pinned roots and head closures are never candidates.
/// `.full` remains blocked pending fleet attestation.
public enum HydrangeaGarbageCollectionActivation {
    public static let shippingMode: HydrangeaGCMode = .orphanOnly
}

public enum HydrangeaGCOutcome: String, Codable, Sendable, Equatable {
    case unknown
    case completed
    case reportOnly
    case skippedBusy
    case skippedKeyMissing
    case blockedHeadsUnreadable
    case blockedStoreUnreadable
    case blockedUnreadableManifest
    case blockedIncompleteHead
    case blockedRetentionCapability
    /// A recognised retention-bearing head exists but its required shadow ledger is absent.
    case blockedRetentionLedgerMissing
    /// `retention-roots.json` exists but cannot be read as a ledger this build understands, so
    /// the root set is unknown and no mode may delete against it (Stage 2a).
    case blockedRetentionLedgerUnreadable
    /// A root the ledger declares retained has a graph this store can no longer complete —
    /// precisely the loss the ledger exists to prevent, so the pass stops instead of reclaiming
    /// the rest of that segment around the hole.
    case blockedIncompleteRetainedRoot
    /// `.full` was authorized by a policy this build cannot act on as written — an unsupported
    /// retained-root vocabulary, an unsatisfiable K, an empty or internally inconsistent roster,
    /// a stale fleet snapshot, a project whose lifecycle is not known-active, or a replica-set
    /// assertion with no authoritative source.
    /// Always zero deletions, and distinct from `blockedRetentionCapability`, which means only
    /// that no policy was supplied at all (Stage 2b).
    case blockedRetentionMetadata

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }
}

public struct HydrangeaGCBlockedReason: Codable, Sendable, Equatable {
    public enum Code: String, Codable, Sendable, Equatable {
        case unknown
        case keyMissing
        case headsUnreadable
        case storeUnreadable
        case unreadableManifest
        case incompleteHead
        case retentionCapabilityUnavailable
        case retentionLedgerMissing
        case retentionLedgerUnreadable
        case incompleteRetainedRoot
        /// Stage 2b: the policy's `retainedRootFormatVersion` is not the one this build writes.
        case retentionFormatVersionUnsupported
        /// Stage 2b: `snapshotManifestsPerChain` below 1 — a chain with no restore point.
        case retentionCoverageUnsatisfiable
        /// Stage 2b: `applicableDeviceIDs` is empty, so the capability gate names nobody.
        case retentionFleetScopeEmpty
        /// Stage 2b: `rosterDigest` does not name `applicableDeviceIDs` under the shared recipe.
        case retentionFleetRosterDigestMismatch
        /// Stage 2b: the one-pass fleet snapshot was carried beyond its 15-minute validity window.
        case retentionFleetSnapshotStale
        /// Stage 2b: the project's lifecycle is archived or unknown, not known-active.
        case retentionProjectLifecycleUnknown
        /// Stage 2b: `projectUnretained` was asserted, and replica-set membership has no
        /// authoritative source in this build.
        case retentionReplicaStateUnavailable
        /// Stage 2b: the `.retired` transitions could not be committed, so the pass stops before
        /// computing candidates against a licence that never reached disk.
        case retentionTransitionFailed

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .unknown
        }
    }

    public var code: Code
    public var manifestID: String?

    public init(code: Code, manifestID: String? = nil) {
        self.code = code
        self.manifestID = manifestID
    }
}

public struct HydrangeaGCDeletionFailure: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case manifest
        case shard
        case quarantine
    }

    public var kind: Kind
    public var fileID: String
    public var message: String

    public init(kind: Kind, fileID: String, message: String) {
        self.kind = kind
        self.fileID = fileID
        self.message = message
    }
}

public struct HydrangeaGCProjectReport: Codable, Sendable, Equatable {
    public static let maximumFailureSamples = 8

    public var projectUUID: UUID
    public var mode: HydrangeaGCMode
    public var outcome: HydrangeaGCOutcome
    public var startedAt: Date
    public var completedAt: Date
    public var manifestFilesEligible = 0
    public var manifestBytesEligible: UInt64 = 0
    public var manifestFilesRemoved = 0
    public var manifestBytesRemoved: UInt64 = 0
    public var shardFilesEligible = 0
    public var shardBytesEligible: UInt64 = 0
    public var shardFilesRemoved = 0
    public var shardBytesRemoved: UInt64 = 0
    public var quarantineFilesEligible = 0
    public var quarantineBytesEligible: UInt64 = 0
    public var quarantineFilesRemoved = 0
    public var quarantineBytesRemoved: UInt64 = 0
    public var deletionFailures = 0
    public var deletionFailureSamples: [HydrangeaGCDeletionFailure] = []
    public var blockedReason: HydrangeaGCBlockedReason?
    /// Present only for `.full` passes (Stage 2b), and additive: an older report decodes with it
    /// nil, and `reportOnly`/`orphanOnly` never set it.
    public var fullMode: HydrangeaGCFullModeDetail?

    public init(
        projectUUID: UUID,
        mode: HydrangeaGCMode,
        outcome: HydrangeaGCOutcome,
        startedAt: Date,
        completedAt: Date
    ) {
        self.projectUUID = projectUUID
        self.mode = mode
        self.outcome = outcome
        self.startedAt = startedAt
        self.completedAt = completedAt
    }
}

@available(*, deprecated, renamed: "HydrangeaGCProjectReport")
public typealias HydrangeaGCReport = HydrangeaGCProjectReport

// MARK: - Full-mode capability policy (spec §7.3 rule 1, Stage 2b)

/// The capability that authorizes a `.full` pass. It is a *complete* statement, deliberately:
/// the planner never infers a missing input, so a caller that cannot answer every field must
/// not construct one at all and should leave the mode at `HydrangeaGarbageCollectionActivation`'s
/// shipping value. Nothing here is durable state — it is one pass's authorization, snapshotted
/// from a fleet view at `fleetSnapshotAt` and discarded when the pass returns.
public struct HydrangeaGCFullModePolicy: Codable, Sendable, Equatable {
    /// A pass runs moments after construction. Anything older is a carried capability, which the
    /// full-mode design forbids even when its fleet happened not to change.
    package static let fullModePolicyMaxAge: TimeInterval = 15 * 60

    /// Mirrors the durability inventory's lifecycle vocabulary case for case. It is mirrored
    /// rather than shared because the inventory type lives in the node layer, which the store
    /// deliberately cannot see: the store is the same file in the monorepo and in the child
    /// package, and the child's core module has no node dependency to import. Callers holding a
    /// `HydrangeaRetentionProjectInventory.Lifecycle` map it across by raw value.
    public enum Lifecycle: String, Codable, Sendable, Equatable {
        case active
        case archived
        case unknown
    }

    /// One session's lifecycle as of `fleetSnapshotAt`. A session absent from the list is
    /// `unknown`, never `active` — the batch is complete or the pass declines to plan for it.
    public struct SessionLifecycle: Codable, Sendable, Equatable {
        public var sessionID: String
        public var lifecycle: Lifecycle

        public init(sessionID: String, lifecycle: Lifecycle) {
            self.sessionID = sessionID
            self.lifecycle = lifecycle
        }

        private enum CodingKeys: String, CodingKey {
            case sessionID, lifecycle
        }
    }

    /// The retained-root vocabulary this policy was written against. Must be exactly
    /// `HydrangeaHeadRetention.version` (1).
    public var retainedRootFormatVersion: Int
    /// When the fleet view this policy quotes was taken. The store refuses a policy carried beyond
    /// ``fullModePolicyMaxAge``; the node still owns the authoritative fleet read itself.
    public var fleetSnapshotAt: Date
    /// An opaque digest of the roster the caller consulted, carried so a pass can be traced back
    /// to the exact fleet view that authorized it.
    public var rosterDigest: String
    /// The devices this authorization covers. Empty is a vacuous gate and is refused.
    public var applicableDeviceIDs: [String]
    /// The author identity whose worktree heads this member is allowed to shorten.
    public var localDeviceID: String
    /// The project's lifecycle. Anything but `active` refuses the whole pass.
    public var projectLifecycle: Lifecycle
    /// Per-session lifecycles. A stream whose session is not known-active retires nothing.
    public var sessionLifecycles: [SessionLifecycle]
    /// K: the snapshot manifests per chain the pass must leave standing. Must be at least 1.
    public var snapshotManifestsPerChain: Int

    public init(
        retainedRootFormatVersion: Int = HydrangeaHeadRetention.version,
        fleetSnapshotAt: Date,
        rosterDigest: String,
        applicableDeviceIDs: [String],
        localDeviceID: String,
        projectLifecycle: Lifecycle,
        sessionLifecycles: [SessionLifecycle] = [],
        snapshotManifestsPerChain: Int = HydrangeaRetention.defaultSnapshotManifestsPerChain
    ) {
        self.retainedRootFormatVersion = retainedRootFormatVersion
        self.fleetSnapshotAt = fleetSnapshotAt
        self.rosterDigest = rosterDigest
        self.applicableDeviceIDs = applicableDeviceIDs
        self.localDeviceID = localDeviceID
        self.projectLifecycle = projectLifecycle
        self.sessionLifecycles = sessionLifecycles
        self.snapshotManifestsPerChain = snapshotManifestsPerChain
    }

    /// A stream's session lifecycle. Both an unlisted session and a stream with no session id at
    /// all answer `unknown`, which is what keeps every root on such a stream permanent.
    public func lifecycle(ofSession sessionID: String?) -> Lifecycle {
        guard let sessionID,
              let entry = sessionLifecycles.first(where: { $0.sessionID == sessionID })
        else { return .unknown }
        return entry.lifecycle
    }

    /// Stable, order-independent digest of a roster. The helper owns sorting and deduplication so
    /// callers cannot accidentally fork the recipe by satisfying an undocumented precondition.
    package static func rosterDigest(for deviceIDs: [String]) -> String {
        let sorted = Set(deviceIDs).sorted()
        return HydrangeaCrypto.blobID(
            Data(sorted.map { "\($0.utf8.count):\($0)" }.joined().utf8))
    }

    private enum CodingKeys: String, CodingKey {
        case retainedRootFormatVersion, fleetSnapshotAt, rosterDigest, applicableDeviceIDs
        case localDeviceID
        case projectLifecycle, sessionLifecycles, snapshotManifestsPerChain
    }
}

/// What a `.full` pass did with its authorization, and why it stopped where it did. Diagnostic
/// only — nothing reads it back to decide anything — but it is the one place a `.full` pass
/// explains itself, so it distinguishes the refusals that gate the *whole* project from the ones
/// that merely gate part of it.
public struct HydrangeaGCFullModeDetail: Codable, Sendable, Equatable {
    /// The most restrictive condition the pass met.
    ///
    /// `blockedFleetCapability`, `blockedHeadVocabulary`, `blockedCheckpointCoverage`,
    /// `blockedLifecycle` (project) and `blockedReplicaState` are *global* gates: the pass
    /// deletes nothing at all and pairs with a `blocked…` outcome. Per-stream blockers use their
    /// specific status only when they prevent every stream from planning; mixed passes use
    /// `partiallyBlocked`. `blockedRetentionLedger` also becomes a global
    /// `blockedRetentionMetadata` outcome when a retirement transaction fails.
    public enum Status: String, Codable, Sendable, Equatable {
        case unknown
        case ready
        case partiallyBlocked
        case blockedFleetCapability
        case blockedHeadVocabulary
        case blockedRetentionLedger
        case blockedLegacyWriterGap
        case blockedCheckpointCoverage
        case blockedLifecycle
        case blockedReplicaState

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .unknown
        }
    }

    public var status: Status
    public var formatVersion: Int?
    public var fleetSnapshotAt: Date?
    public var rosterDigest: String?
    /// Current heads this pass marked from.
    public var currentHeadRoots = 0
    /// Non-retired ledger records at the start of the pass — the extra roots Stage 2a added.
    public var retainedRestoreRoots = 0
    /// Of those, the ones outside structural retirement for this pass: `legacyPreserved`, other
    /// generations, archived/unknown sessions, and every root without an eligible worktree head.
    public var permanentRoots = 0
    /// Checkpoint segments actually examined: each eligible stream's head segment, plus every
    /// boundary segment walked while filling that stream's remaining K coverage.
    public var checkpointSegments = 0
    /// Manifests the K rule required to stay: live-segment manifests counted toward K, plus the
    /// retained boundary segments taken to make up the difference.
    public var kProtectedManifests = 0
    /// The part of the eligible set attributable to retirement — content that was reachable
    /// before this pass and is not after. The remainder is what `orphanOnly` would also have found.
    public var fullManifestFilesEligible = 0
    public var fullManifestBytesEligible: UInt64 = 0
    public var fullShardFilesEligible = 0
    public var fullShardBytesEligible: UInt64 = 0

    public init(
        status: Status,
        formatVersion: Int? = nil,
        fleetSnapshotAt: Date? = nil,
        rosterDigest: String? = nil
    ) {
        self.status = status
        self.formatVersion = formatVersion
        self.fleetSnapshotAt = fleetSnapshotAt
        self.rosterDigest = rosterDigest
    }

    private enum CodingKeys: String, CodingKey {
        case status, formatVersion, fleetSnapshotAt, rosterDigest
        case currentHeadRoots, retainedRestoreRoots, permanentRoots, checkpointSegments
        case kProtectedManifests
        case fullManifestFilesEligible, fullManifestBytesEligible
        case fullShardFilesEligible, fullShardBytesEligible
    }
}

// MARK: - Retention shadow ledger (spec §10, Stage 2a)

/// Why a root is pinned, and how close it is to being lettable-go. Only `retired` licenses
/// deletion; every other state — including one a future build writes that this one cannot read —
/// must keep the root marked, which is why decoding an unknown raw value is a ledger-level
/// failure rather than a silently dropped record.
public enum HydrangeaRetainedRootState: String, Codable, Sendable, Equatable {
    /// Pinned because a checkpoint severed it and something may still want to restore from it.
    case active
    /// The policy that pinned it has expired, but no member has confirmed it is safe to drop.
    /// Still marked in Stage 2a — the retirement handshake is a later stage's business.
    case retirementEligible
    /// Retirement completed: the only state whose closure is *not* a GC root.
    case retired
    /// Found unreachable by legacy adoption, so nothing on this member can establish whether it
    /// was deliberately severed or lost. Permanent, and never advertised on the wire.
    case legacyPreserved
}

/// One pinned root plus its state. The root itself is the gossiped `HydrangeaRetainedRestoreRoot`
/// verbatim, so what a member advertises and what it durably promises itself cannot drift.
public struct HydrangeaRetainedRootRecord: Codable, Sendable, Equatable {
    public var root: HydrangeaRetainedRestoreRoot
    public var state: HydrangeaRetainedRootState

    public init(root: HydrangeaRetainedRestoreRoot, state: HydrangeaRetainedRootState) {
        self.root = root
        self.state = state
    }
}

/// The head a stream's ledger entry was last written against. Compared, never trusted as a head:
/// its only job is to tell "an old writer round-tripped and dropped the retention field" from "a
/// writer that cannot speak retention has moved this stream forward".
public struct HydrangeaRetentionHeadStamp: Codable, Sendable, Equatable {
    public var manifestID: String
    public var ownerGeneration: UInt64
    public var snapshotSeq: UInt64

    public init(manifestID: String, ownerGeneration: UInt64, snapshotSeq: UInt64) {
        self.manifestID = manifestID
        self.ownerGeneration = ownerGeneration
        self.snapshotSeq = snapshotSeq
    }

    public init(_ head: HydrangeaHead) {
        self.init(
            manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq)
    }

    public func matches(_ head: HydrangeaHead) -> Bool {
        manifestID == head.manifestID && ownerGeneration == head.ownerGeneration
            && snapshotSeq == head.snapshotSeq
    }
}

/// One stream's page of the ledger.
public struct HydrangeaRetentionStreamLedger: Codable, Sendable, Equatable {
    public var key: HydrangeaStreamKey
    /// The head this page was written against, or nil if none has been recorded yet.
    public var head: HydrangeaRetentionHeadStamp?
    /// What the head gossips, in the order it gossips it. A subset of `ledger`: this member can
    /// pin more than it advertises (a displaced head, a legacy tip), never less.
    public var advertisedRoots: [String]
    public var ledger: [HydrangeaRetainedRootRecord]
    /// Sticky, and deliberately one-way in Stage 2a: a writer that cannot speak retention has
    /// advanced this stream, so this member can no longer establish what that writer keeps.
    /// Blocks `.full` retirement for this stream's roots until a later design clears it.
    public var legacyWriterGap: Bool

    public init(
        key: HydrangeaStreamKey,
        head: HydrangeaRetentionHeadStamp? = nil,
        advertisedRoots: [String] = [],
        ledger: [HydrangeaRetainedRootRecord] = [],
        legacyWriterGap: Bool = false
    ) {
        self.key = key
        self.head = head
        self.advertisedRoots = advertisedRoots
        self.ledger = ledger
        self.legacyWriterGap = legacyWriterGap
    }

    private enum CodingKeys: String, CodingKey {
        case key, head, advertisedRoots, ledger, legacyWriterGap
    }

    /// Record a root, or move an existing one — but only ever *towards* retention. A root already
    /// `legacyPreserved` is permanent, and a re-declared `retired` root becomes active again
    /// rather than staying deletable, because the declaration is newer evidence than the
    /// retirement was.
    public mutating func record(
        _ root: HydrangeaRetainedRestoreRoot, as state: HydrangeaRetainedRootState
    ) {
        guard let index = ledger.firstIndex(where: { $0.root.manifestID == root.manifestID })
        else {
            ledger.append(HydrangeaRetainedRootRecord(root: root, state: state))
            return
        }
        if ledger[index].state == .legacyPreserved { return }
        ledger[index] = HydrangeaRetainedRootRecord(root: root, state: state)
    }

    /// The positive assertion this page implies, for putting back a field an old writer dropped.
    /// Empty advertisements and pages missing any advertised id answer nil: rehydration can
    /// restore positive evidence only, never collapse unknown into an explicit known-empty claim.
    public func rehydratedRetention() -> HydrangeaHeadRetention? {
        guard !advertisedRoots.isEmpty else { return nil }
        var roots: [HydrangeaRetainedRestoreRoot] = []
        for id in advertisedRoots {
            guard let record = ledger.first(where: { $0.root.manifestID == id }) else {
                return nil
            }
            roots.append(record.root)
        }
        return HydrangeaHeadRetention(retainedRestoreRoots: roots)
    }
}

/// The durable shadow of every stream's retained roots — `retention-roots.json`, beside
/// `heads.json` and exactly as plaintext: manifest ids and seqs, no content and no secrets.
///
/// It exists because a head is *state*, and state can be replaced by a writer that has never
/// heard of retention. The ledger is this member's own append-mostly memory of what it promised
/// to keep, so a bare head arriving from an old build subtracts nothing.
public struct HydrangeaRetentionLedger: Codable, Sendable, Equatable {
    public static let version = 1

    public var v: Int
    public var streams: [HydrangeaRetentionStreamLedger]

    public init(v: Int = HydrangeaRetentionLedger.version, streams: [HydrangeaRetentionStreamLedger] = []) {
        self.v = v
        self.streams = streams
    }

    private enum CodingKeys: String, CodingKey {
        case v, streams
    }

    public subscript(key: HydrangeaStreamKey) -> HydrangeaRetentionStreamLedger? {
        streams.first { $0.key == key }
    }

    public mutating func upsert(_ stream: HydrangeaRetentionStreamLedger) {
        if let index = streams.firstIndex(where: { $0.key == stream.key }) {
            streams[index] = stream
        } else {
            streams.append(stream)
        }
    }

    /// Every root the mark phase treats as a GC root: everything but `retired`. Deterministically
    /// ordered so two members with the same ledger plan the same pass.
    public var markedRootManifestIDs: [String] {
        var ids: [String] = []
        for stream in streams {
            for record in stream.ledger where record.state != .retired {
                ids.append(record.root.manifestID)
            }
        }
        return Array(Set(ids)).sorted()
    }

    /// Canonical ordering, applied before every write so a ledger's bytes depend on its content
    /// and not on the order records happened to be folded in: streams by (kind, sessionID), roots
    /// by the gossip order `(ownerGeneration, snapshotSeq, manifestID)`.
    public func normalized() -> HydrangeaRetentionLedger {
        var copy = self
        copy.streams = streams.map { stream in
            var stream = stream
            stream.ledger.sort {
                ($0.root.ownerGeneration, $0.root.snapshotSeq, $0.root.manifestID)
                    < ($1.root.ownerGeneration, $1.root.snapshotSeq, $1.root.manifestID)
            }
            return stream
        }
        .sorted {
            ($0.key.stream.rawValue, $0.key.sessionID ?? "")
                < ($1.key.stream.rawValue, $1.key.sessionID ?? "")
        }
        return copy
    }
}

public enum HydrangeaStoreError: Error {
    case idMismatch(expected: String, actual: String)
    case keyMissing(UUID)
    case staleHead(current: HydrangeaHead, attempted: HydrangeaHead)
    case io(String)
    /// `advanceHeadWithRetention` was handed a head with no assertion this build recognises. The
    /// checkpoint seam refuses rather than recording a severance nothing names.
    case retentionRequired(key: HydrangeaStreamKey)
    /// The ledger could not be built or read during a transaction that requires one.
    case retentionLedgerUnavailable(UUID)
    /// A checkpoint's assertion did not name the head it displaces (with this checkpoint as that
    /// root's successor). Advertisement is what makes every *mirror* keep the severed segment too,
    /// so a severance nobody is told about is refused rather than kept only here.
    case severedRootUndeclared(key: HydrangeaStreamKey, manifestID: String)
    /// A checkpoint declared a root that is neither recorded in this stream's ledger, nor
    /// advertised by the head it displaces, nor that head itself: a retention claim with no
    /// provenance, which this member would have gone on to advertise as its own.
    case retentionRootUnknown(key: HydrangeaStreamKey, manifestID: String)
}
