import Foundation
import HydrangeaProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

/// Durable/index key for one locally held head. Only project-scoped content streams have an
/// independent lane per writer; every session-scoped stream and the lock stream remain singular.
public struct HydrangeaStoredHeadKey: Hashable, Codable, Sendable {
    public let streamKey: HydrangeaStreamKey
    public let writerDeviceID: String?

    public init(streamKey: HydrangeaStreamKey, writerDeviceID: String? = nil) {
        self.streamKey = streamKey
        self.writerDeviceID = Self.isWriterDiscriminated(streamKey) ? writerDeviceID : nil
    }

    public init(head: HydrangeaHead) {
        self.init(streamKey: head.key, writerDeviceID: head.ownerDeviceID)
    }

    public static func isWriterDiscriminated(_ streamKey: HydrangeaStreamKey) -> Bool {
        streamKey.sessionID == nil
            && (streamKey.stream == .history || streamKey.stream == .worktreeSnapshot)
    }
}

/// Persisted writer epoch for one `(projectUUID, writerDeviceID)` lane. Records live together in
/// `writer-epochs.json` under the project directory; `updatedAtMs` is a durable mutation marker,
/// never an ordering clock for heads.
public struct HydrangeaWriterEpochRecord: Hashable, Codable, Sendable {
    public static let fileName = "writer-epochs.json"

    public let projectUUID: UUID
    public let writerDeviceID: String
    public let ownerGeneration: UInt64
    public let updatedAtMs: UInt64

    public init(
        projectUUID: UUID, writerDeviceID: String, ownerGeneration: UInt64, updatedAtMs: UInt64
    ) {
        self.projectUUID = projectUUID
        self.writerDeviceID = writerDeviceID
        self.ownerGeneration = ownerGeneration
        self.updatedAtMs = updatedAtMs
    }
}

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
///     <root>/.shard-maintenance/    stale-temp ownership sidecar (lock + owners/), see
///                                   `HydrangeaShardTempMaintenance.swift`; not a project directory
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
    /// The store's root directory, for a caller that must tell a root that does not exist yet (a
    /// known zero) from usage it cannot read.
    public nonisolated var storeRootURL: URL { root }
    private let keyProvider: KeyProvider
    /// Read-through convenience cache for ordinary head queries. GC and head mutations bypass it
    /// so a stale or failed read can never become destructive authority.
    private var headsCache: [UUID: [HydrangeaStoredHeadKey: HydrangeaHead]] = [:]
    /// Read-through convenience cache for the retention shadow ledger, published under exactly
    /// the same rule as ``headsCache``: only after both durable files of a retention transaction
    /// have landed. GC never consults it — it strict-loads, so an unreadable ledger blocks the
    /// pass instead of being papered over by a cached predecessor.
    private var retentionLedgerCache: [UUID: HydrangeaRetentionLedger] = [:]
    /// The last strict head load per project, together with exactly what it was a function of:
    /// the identity of both files it read and the project key it migrated with. Unlike
    /// ``headsCache`` this is never trusted on its own — every hit re-stats both files, so an
    /// edit made behind the store's back (a new inode, size, or mtime) still reloads, and a load
    /// that fails is never remembered. Every mutation this actor makes under a project directory
    /// drops the project's entry (see ``accounted(_:body:)``), because the migration also reads
    /// manifests. Without it, every diagnostic poll re-decoded and re-migrated both files.
    ///
    /// A committed metadata transaction seeds it with the exact heads it wrote and the
    /// fingerprints of the files as they stand right after the rename (``seedStrictMemo``), so the
    /// first strict read after a publish is a hit instead of a decode of both files. Mutation
    /// authority is unchanged: a transaction's own snapshot never consults the memo.
    private var strictHeadsMemo: [UUID: StrictHeadsMemo] = [:]
    /// Why a project's memo entry was last dropped (``memoDropKind(relativePath:newBlob:)``), until
    /// the next miss reports it as `dropped:<kind>`. Written only when an entry was actually
    /// dropped, so a miss with no entry and no record is a plain `noEntry`. Observability only.
    private var strictHeadsMemoDropKind: [UUID: String] = [:]
    /// When each miss reason was last logged: one `.debug` line per reason per 30 s.
    private var strictHeadsMissLastLogged: [String: ContinuousClock.Instant] = [:]
    private static let strictHeadsMemoLog = Logger(subsystem: "com.nucleic", category: "strict-heads")
    /// The fingerprints `loadStrictMetadata` statted before reading the snapshot of the most
    /// recent transaction opened per project — what a commit compares the files against, so a file
    /// it did not rewrite is only trusted if it is still exactly the one the snapshot read.
    /// Consumed (removed) by the commit. nil/absent means "do not seed".
    private var transactionSnapshotFingerprints: [UUID: TransactionSnapshotFingerprints] = [:]
    /// Byte counts of the last `heads.json` / `retention-roots.json` replacement attempted, so a
    /// commit can check the file it finds after the rename is the one it wrote (an external writer
    /// that replaced it in the gap is not ours). Reset at the start of every commit.
    private var lastWrittenHeadsSize: UInt64?
    private var lastWrittenLedgerSize: UInt64?
    /// Per project, bumped by every removal of a file this actor makes under it (GC, quarantine,
    /// eviction, whole-directory drops) and by an eviction's prepare. Additions never bump it.
    /// `HydrangeaValidatedClosureMemo` stamps what it proved with this, so nothing a removal could
    /// have falsified is served afterwards (``contentRemovalGeneration(projectUUID:)``).
    private var contentRemovalGenerations: [UUID: UInt64] = [:]
    /// Manifests ``manifest(id:projectUUID:)`` actually read and decrypted. Test observability for
    /// the closure memo; never consulted by production logic.
    private(set) var manifestDecodeCount = 0
    /// Strict head loads that actually read and decoded `heads.json`. Test observability for
    /// the memo; never consulted by production logic.
    private(set) var strictHeadsDecodeCount = 0
    /// Strict ledger loads that actually read and decoded `retention-roots.json`. Test
    /// observability for the memo and the seeding; never consulted by production logic.
    private(set) var ledgerDecodeCount = 0
    /// Reads, encodes, and bytes of the two metadata files (`HydrangeaShardMetadataStore.swift`).
    /// Test and benchmark observability; never consulted by production logic.
    private(set) var metadataCounters = HydrangeaShardMetadataCounters()
    /// Per project, the encoded bytes of every `heads.json` entry the last heads write produced,
    /// and the order it wrote them in (``encodedHeads(_:projectUUID:)``). A pure function of head
    /// *values* — never of what is on disk — so a failed write or an external edit cannot make it
    /// wrong: an entry is reused only when its head is equal to the one it was encoded from, and
    /// the order only while the key set is exactly the one it was sorted from. Bounded to
    /// ``headsEncodingCacheLimit`` projects, least recently used evicted first (one entry, never
    /// the whole map); anything evicted is simply re-encoded next time.
    private var headsEncodingCache: [UUID: HeadsEncodingCache] = [:]
    /// Sized for every project a host realistically carries (about a dozen on 'octopus') with
    /// room to spare: Canary 1038/1040's limit of 16 cleared the *whole* map on the 17th project,
    /// so a host just past it re-encoded every project from cold on every commit.
    private static let headsEncodingCacheLimit = 64
    /// Exact per-project usage: measured by one directory walk, then kept current by every
    /// mutation this actor makes (see ``accounted(_:body:)``). Absent means "not measured yet" —
    /// the next query walks. Re-measured after ``usageReconcileInterval`` regardless, so an edit
    /// made behind the store's back cannot skew the figures for longer than that.
    private var usageAccounts: [UUID: HydrangeaUsageAccount] = [:]
    /// A project whose strict measurement failed, with when and a lenient legacy tally to show in
    /// its place. Retried only after ``usageMeasurementRetryInterval``: a walk that fails every
    /// time must not become a walk on every query.
    private var usageMeasurementFailures: [UUID: HydrangeaUsageMeasurementFailure] = [:]
    /// Full project walks performed. Test observability for the "measure once, then account"
    /// invariant; never consulted by production logic.
    private(set) var usageMeasurementCount = 0
    /// Accounts trusted at install from `usage-account.json` instead of walked. Test
    /// observability, like ``usageMeasurementCount``.
    private(set) var usageRestoreCount = 0
    /// Why each project's persisted account was or was not restored, as logged
    /// (`usage account: …`). Test observability only.
    private(set) var usageRestoreOutcomes: [UUID: String] = [:]
    /// Projects whose persisted account has been looked at once this process. A project is only
    /// ever restored on its first query: a later absence means the account was dropped on purpose.
    private var usageRestoreAttempted: Set<UUID> = []
    /// The strict re-measure in flight per project, which records every mutation made behind the
    /// walk's back so the result can be brought up to date (see ``verifyRestoredUsage()``).
    private var usageWalks: [UUID: UsageWalk] = [:]
    /// The one task that verifies restored accounts, and the callback it makes when it lands.
    private var usageVerificationTask: Task<Void, Never>?
    private var usageVerificationHandler: (@Sendable () async -> Void)?
    /// How long a restore waits before its strict re-measure starts, so the node it was restored
    /// for is up first. The re-measure yields between directories either way.
    var usageVerificationDelay: Duration = .seconds(20)
    /// Projects restored whose leaving the restored state the handler has not been told about
    /// yet: replaced by a measure, dropped, or forgotten, whichever way it went.
    private var usageRestoredPending: Set<UUID> = []
    /// Whether this store may walk a project inline to measure it (the default, kept for tools and
    /// tests) or never does (production: see ``setUsageMeasurementDeferred(_:)``). Read off the
    /// actor by the factories that switch it, so it is a flag rather than actor state.
    private nonisolated let usageModeFlag = HydrangeaUsageModeFlag()
    /// Projects whose `usage-account.json` was restored from and is deliberately still on disk,
    /// describing a state no mutation has touched yet. The first mutation under such a project
    /// removes the file *before* it happens (``invalidateRestoredAccountFile(for:)``); a measure that
    /// lands rewrites it. A process that restores and changes nothing leaves the file as it found
    /// it, so the next launch restores again.
    private var usageRestoredFileLive: Set<UUID> = []
    /// Projects whose restored file this launch has already logged as removed before a first
    /// mutation, so the line appears once per project per launch.
    private var usageRestoredFileRemovalLogged: Set<UUID> = []
    /// The file count of a persisted account this launch declined (fingerprint mismatch, unverified
    /// chain, …): a hint for ordering the paced walk and for the large-project rule, never a
    /// figure — the project may have changed since, and nothing reads it as usage.
    private var usageFileCountHints: [UUID: Int] = [:]
    /// Projects whose large-project hold has logged its start line, once per project per launch.
    private var usageLargeHoldLogged: Set<UUID> = []
    /// How long the scheduled pass held a large project before its window opened, handed to its
    /// walk so `deferredMs` on the `usage walk` line still includes the hold.
    private var usageHoldCarry: [UUID: Duration] = [:]
    /// Strict measures run inline (one actor turn, ``measureUsage(_:now:)``) and deferred measures
    /// scheduled in their place because no trustworthy account existed or the reconcile fell due.
    /// Test observability: the seam a test asserts through instead of timing.
    private(set) var usageInlineMeasureCount = 0
    private(set) var usageDeferredMeasureCount = 0
    /// Deferred verifications that ended without settling (a walk that failed, or three that
    /// concurrent mutations spoiled) since the last time nothing awaited one. The restored account
    /// stays the answer meanwhile; this only spaces the next attempt out.
    private(set) var usageVerificationFailedRounds = 0
    /// The wait before the first retry after such a round; it doubles per round, up to an hour.
    var usageVerificationBackoffBase: Duration = .seconds(60)
    static let usageVerificationBackoffCap: Duration = .seconds(3600)
    /// Mutations the deferred walks applied on top of their result, and the ones they skipped
    /// because the walk saw them. Test observability.
    private(set) var usageReplayedMutationCount = 0
    private(set) var usageObservedMutationCount = 0
    /// Called after each directory a deferred walk lists, once the store has yielded: the
    /// project and the directory just listed (relative to the project, `""` for its root). Test
    /// seam, so a test can interleave a mutation at an exact point of the walk.
    private var usageWalkStepHook: (@Sendable (UUID, String) async -> Void)?
    /// Projects whose in-memory account has moved since `usage-account.json` was written, and when
    /// that started and last happened. Flushed once the deltas go quiet for
    /// ``usagePersistenceDebounce``, and never later than ``usagePersistenceMaxDelay`` after the
    /// first.
    private var usageDirtyProjects: Set<UUID> = []
    private var usageFirstDirtyAt: ContinuousClock.Instant?
    private var usageLastDeltaAt: ContinuousClock.Instant?
    private var usageFlushTask: Task<Void, Never>?
    var usagePersistenceDebounce: Duration = .seconds(30)
    var usagePersistenceMaxDelay: Duration = .seconds(300)
    /// Counted across complete multi-call operations. The increment/check contain no suspension
    /// point, so either an operation has acquired its lease or GC has begun its synchronous pass.
    private var projectActivityCounts: [UUID: Int] = [:]
    /// Projects whose heads have been durably retracted for a prepared whole-project eviction.
    /// The token ties a commit/cancel request to the journal record that authorized it.
    private var pendingEvictions: [UUID: UUID] = [:]
    /// The compact manifest graph per project, the passes in flight, and the last pass's figures
    /// (`HydrangeaShardStoreGC.swift`). The graph is an accelerator only: every GC pass and every
    /// adoption re-synchronizes it with the listing, without suspending, before reading it.
    var manifestGraphCache = HydrangeaManifestGraphCache()
    /// Bytes promised to admitted downloads but not yet reflected in a fresh disk measurement.
    private var budgetReservations: [UUID: UInt64] = [:]
    private let removeItem: @Sendable (URL) throws -> Void
    private let writeHeads: @Sendable (Data, URL) throws -> Void

    public init(root: URL, keyProvider: @escaping KeyProvider) {
        self.root = root
        self.keyProvider = keyProvider
        self.removeItem = { try FileManager.default.removeItem(at: $0) }
        self.writeHeads = { [root] in try Self.atomicWrite($0, to: $1, root: root) }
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
        self.writeHeads = { [root] in try Self.atomicWrite($0, to: $1, root: root) }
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
        try refuseWhileEvicting(projectUUID)
        try put(ciphertext, expectedID: expectedID, in: objectsDir(projectUUID), kind: .blob)
    }

    /// A verified shard blob, or nil when absent — including when the on-disk copy fails
    /// verification, in which case it is quarantined so this holder honestly stops claiming it.
    public func shard(id: String, projectUUID: UUID) -> Data? {
        guard pendingEvictions[projectUUID] == nil else { return nil }
        return verifiedRead(id: id, in: objectsDir(projectUUID))
    }

    /// Whether a verified-on-write shard blob is present (no read/verify — presence only).
    public func hasShard(id: String, projectUUID: UUID) -> Bool {
        guard pendingEvictions[projectUUID] == nil else { return false }
        return FileManager.default.fileExists(
            atPath: blobURL(id, in: objectsDir(projectUUID)).path)
    }

    // MARK: - Manifests

    public func putManifest(ciphertext: Data, expectedID: String, projectUUID: UUID) throws {
        try refuseWhileEvicting(projectUUID)
        try put(ciphertext, expectedID: expectedID, in: manifestsDir(projectUUID), kind: .metadata)
    }

    /// The verified ciphertext of a manifest (what a mirror serves to a peer — no key needed).
    public func manifestBlob(id: String, projectUUID: UUID) -> Data? {
        guard pendingEvictions[projectUUID] == nil else { return nil }
        return verifiedRead(id: id, in: manifestsDir(projectUUID))
    }

    /// Decrypt + decode a held manifest. nil when not held (or quarantined on failed verify);
    /// throws `.keyMissing` when the blob is held but this member has no project key.
    public func manifest(id: String, projectUUID: UUID) throws -> HydrangeaManifest? {
        guard pendingEvictions[projectUUID] == nil else { return nil }
        guard let blob = verifiedRead(id: id, in: manifestsDir(projectUUID)) else { return nil }
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        manifestDecodeCount += 1
        return try HydrangeaManifest.open(blob, with: HydrangeaCrypto(projectKey: key))
    }

    /// The project's removal generation (see ``contentRemovalGenerations``), or nil while an
    /// eviction is pending — when every manifest read answers nil and nothing may be vouched for.
    public func contentRemovalGeneration(projectUUID: UUID) -> UInt64? {
        guard pendingEvictions[projectUUID] == nil else { return nil }
        return contentRemovalGenerations[projectUUID, default: 0]
    }

    private func noteContentRemoved(_ project: UUID) {
        contentRemovalGenerations[project, default: 0] &+= 1
    }

    private func noteContentRemoved(at url: URL) {
        if let location = usageLocation(of: url) { noteContentRemoved(location.project) }
    }

    /// Shard IDs referenced by `manifest` that this store does not hold — what a mirror
    /// fetches before it may advance its head (the honest-head rule, spec §8.2 step 3).
    public func missingShards(for manifest: HydrangeaManifest) -> [String] {
        guard pendingEvictions[manifest.project.uuid] == nil else {
            return manifest.shards.map(\.id)
        }
        let dir = objectsDir(manifest.project.uuid)
        return manifest.shards.map(\.id).filter {
            !FileManager.default.fileExists(atPath: blobURL($0, in: dir).path)
        }
    }

    // MARK: - Heads

    public func writerHeads(projectUUID: UUID) -> [HydrangeaStoredHeadKey: HydrangeaHead] {
        guard pendingEvictions[projectUUID] == nil else { return [:] }
        return loadHeads(projectUUID)
    }

    public func heads(projectUUID: UUID) -> [HydrangeaStreamKey: HydrangeaHead] {
        guard pendingEvictions[projectUUID] == nil else { return [:] }
        return legacyProjection(loadHeads(projectUUID))
    }

    /// Every `(project, key generation)` that some project-scoped content head (history or
    /// worktree snapshot, any writer lane) needs to be opened — a head with no generation reads
    /// as generation 1. This is all the cockpit's presence card takes from the heads, so it is
    /// answered here, filtered before anything is copied out, rather than by materializing and
    /// sorting every session and lock head on the caller's actor.
    public func projectLaneKeySlots() -> Set<HydrangeaDecryptableProjectKey> {
        var slots: Set<HydrangeaDecryptableProjectKey> = []
        for uuid in knownProjects() {
            for head in writerHeads(projectUUID: uuid).values
            where HydrangeaStoredHeadKey.isWriterDiscriminated(head.key) {
                slots.insert(HydrangeaDecryptableProjectKey(
                    projectUUID: head.key.projectUUID,
                    generation: max(head.keyGeneration ?? 1, 1)))
            }
        }
        return slots
    }

    public func writerEpoch(
        projectUUID: UUID, writerDeviceID: String
    ) throws -> HydrangeaWriterEpochRecord? {
        try validateWriterDeviceID(writerDeviceID)
        return try loadWriterEpochsStrict(projectUUID)[writerDeviceID]
    }

    public func ensureWriterEpoch(
        projectUUID: UUID, writerDeviceID: String, atLeast ownerGeneration: UInt64 = 1,
        updatedAtMs: UInt64
    ) throws -> HydrangeaWriterEpochRecord {
        try refuseWhileEvicting(projectUUID)
        try validateWriterDeviceID(writerDeviceID)
        var records = try loadWriterEpochsStrict(projectUUID)
        let generation = max(1, max(ownerGeneration, records[writerDeviceID]?.ownerGeneration ?? 1))
        let record = HydrangeaWriterEpochRecord(
            projectUUID: projectUUID, writerDeviceID: writerDeviceID,
            ownerGeneration: generation, updatedAtMs: updatedAtMs)
        records[writerDeviceID] = record
        try persistWriterEpochs(records, projectUUID: projectUUID)
        return record
    }

    public func incrementWriterEpoch(
        projectUUID: UUID, writerDeviceID: String, updatedAtMs: UInt64
    ) throws -> HydrangeaWriterEpochRecord {
        try refuseWhileEvicting(projectUUID)
        try validateWriterDeviceID(writerDeviceID)
        var records = try loadWriterEpochsStrict(projectUUID)
        let current = records[writerDeviceID]?.ownerGeneration ?? 0
        let incremented = current.addingReportingOverflow(1)
        guard !incremented.overflow else {
            throw HydrangeaStoreError.io("writer epoch overflow")
        }
        let record = HydrangeaWriterEpochRecord(
            projectUUID: projectUUID, writerDeviceID: writerDeviceID,
            ownerGeneration: incremented.partialValue, updatedAtMs: updatedAtMs)
        records[writerDeviceID] = record
        try persistWriterEpochs(records, projectUUID: projectUUID)
        return record
    }

    /// Advance a stream head, enforcing the §10 fencing rule with no exceptions: a head moves
    /// only to a strictly higher `(ownerGeneration, snapshotSeq)`. A stale-generation manifest
    /// may be *stored* (as a chain ancestor) but can never become a head.
    public func advanceHead(_ head: HydrangeaHead) throws {
        // Backstop: a head carrying only the tail of its retained roots names roots it does not
        // list. Stored, its ledger fold would demote every root beyond the tail and it would
        // re-advertise a count this member cannot serve. The coordinator completes such a head
        // first (`HydrangeaRetentionRoots.completed`/`expanded`); anything else is refused here.
        guard !HydrangeaRetentionRoots.isPartial(head) else {
            throw HydrangeaStoreError.partialRetention(key: head.key, manifestID: head.manifestID)
        }
        try publishOne(.advance(head))
    }

    /// Publish several heads the caller already holds, in order, with the semantics of calling
    /// the matching single-call entry point for each one (see `HydrangeaShardMetadataStore.swift`).
    ///
    /// Consecutive publications to one project share a transaction of at most
    /// ``HydrangeaShardMetadataBatching/maximumPublicationsPerTransaction``: one strict snapshot,
    /// each publication validated against the state the earlier ones produced, and one write per
    /// changed file. A rejected publication changes nothing and does not stop the batch. A failed
    /// commit fails every publication it carried and leaves the rest `.notAttempted`. Every
    /// `.published` result is durable when this returns.
    ///
    /// A project whose metadata still needs the legacy writer-lane migration is published one
    /// publication per transaction, exactly as the single-call entry points would do it.
    public func publishHeads(
        _ publications: [HydrangeaHeadPublication]
    ) -> [HydrangeaHeadPublicationResult] {
        var results = [HydrangeaHeadPublicationResult](
            repeating: .notAttempted, count: publications.count)
        var open: (transaction: HydrangeaShardMetadataTransaction, accepted: [Int])?
        func commitOpen() -> Bool {
            guard let batch = open else { return true }
            open = nil
            do {
                try commitMetadataTransaction(batch.transaction)
                for index in batch.accepted { results[index] = .published }
                // Every accepted publication after the first saved one commit (and its fsync).
                let coalesced = max(0, batch.accepted.count - 1)
                metadataCounters.headsCoalesced += coalesced
                HydrangeaStrictHeadsMemoStats.recordHeads(coalesced: coalesced)
                return true
            } catch {
                for index in batch.accepted { results[index] = .failed(error) }
                return false
            }
        }
        for (index, publication) in publications.enumerated() {
            if let batch = open,
                batch.transaction.projectUUID != publication.projectUUID
                    || batch.transaction.publicationCount
                        >= HydrangeaShardMetadataBatching.maximumPublicationsPerTransaction
            {
                guard commitOpen() else { return results }
            }
            let prepared: PreparedPublication
            do {
                prepared = try preparePublication(publication)
            } catch {
                results[index] = .rejected(error)
                continue
            }
            if open == nil {
                let opened: HydrangeaShardMetadataTransaction?
                do {
                    opened = try openBatchTransaction(
                        publication.projectUUID, prospectiveHead: prepared.prospectiveHead)
                } catch {
                    results[index] = .rejected(error)
                    continue
                }
                guard let opened else {
                    // Legacy metadata: the single-call path migrates (and writes) inside its own
                    // load, which a shared snapshot cannot reproduce. Publish this one alone.
                    results[index] = publishSequentially(prepared)
                    if case .failed = results[index] { return results }
                    continue
                }
                open = (opened, [])
            }
            // Taken out of `open` while it is mutated, so the heads map is never shared (and so
            // never copied) by the write below.
            guard var batch = open else { continue }
            open = nil
            let mark = batch.transaction.mark(touching: prepared.touchedKeys)
            do {
                try revalidateLoad(for: prepared, in: batch.transaction)
                _ = try apply(prepared, to: &batch.transaction)
                batch.accepted.append(index)
            } catch {
                batch.transaction.rollback(to: mark)
                results[index] = .rejected(error)
            }
            let createdLegacyPage = prepared.touchedKeys.contains {
                batch.transaction.touchedLegacyPage($0)
            }
            open = batch
            // A keyless page on a writer-discriminated stream is migrated by the next load. Close
            // here so the next publication's load is a real one, as it would be sequentially.
            if createdLegacyPage { guard commitOpen() else { return results } }
        }
        _ = commitOpen()
        return results
    }

    /// One publication, validated exactly as its public entry point validates it before any
    /// metadata is read: eviction fence, field validation, and lane resolution.
    private enum PreparedPublication {
        case advance(HydrangeaHead)
        case checkpoint(HydrangeaHead, HydrangeaHeadRetention)
        case projectContentPair(history: HydrangeaHead, root: HydrangeaHead)

        /// The head the strict load may migrate against (see ``loadStrictMetadata``).
        var prospectiveHead: HydrangeaHead? {
            switch self {
            case .advance(let head), .checkpoint(let head, _): head
            case .projectContentPair: nil
            }
        }

        var touchedKeys: [HydrangeaStoredHeadKey] {
            switch self {
            case .advance(let head), .checkpoint(let head, _):
                [HydrangeaStoredHeadKey(head: head)]
            case .projectContentPair(let history, let root):
                [HydrangeaStoredHeadKey(head: history), HydrangeaStoredHeadKey(head: root)]
            }
        }
    }

    private func preparePublication(
        _ publication: HydrangeaHeadPublication
    ) throws -> PreparedPublication {
        switch publication {
        case .advance(let head):
            try refuseWhileEvicting(head.key.projectUUID)
            try Self.validateStoredHeadFields(head, allowDuplicateRetentionRoots: true)
            // The lane is decided before the key is taken, never after: see
            // ``laneResolvedHead(_:)``.
            return .advance(try laneResolvedHead(head))
        case .checkpoint(let head):
            try refuseWhileEvicting(head.key.projectUUID)
            try Self.validateStoredHeadFields(head, allowDuplicateRetentionRoots: true)
            guard let declared = Self.recognisedRetention(head) else {
                throw HydrangeaStoreError.retentionRequired(key: head.key)
            }
            // Same lane resolution as ``advanceHead``: a checkpoint that severs a chain must sever
            // it in the writer's own lane, not in a second keyless one beside it.
            return .checkpoint(try laneResolvedHead(head), declared)
        case .projectContentPair(let history, let root):
            try refuseWhileEvicting(history.key.projectUUID)
            try Self.validateProjectContentHeadPair(history: history, root: root)
            try Self.validateStoredHeadFields(history)
            try Self.validateStoredHeadFields(root)
            return .projectContentPair(history: history, root: root)
        }
    }

    /// The single-call path: one snapshot, one publication, one commit.
    ///
    /// Canary 1036: this was 0.53 core on a busy producer — every history advance decoded both
    /// metadata files on open and re-encoded every head on commit. The snapshot is now served
    /// from a verified strict-heads memo entry when the files are exactly the ones it stands for
    /// (``publicationSnapshotFromMemo(_:prospectiveHead:)``), and the commit re-encodes only the
    /// entries that changed (``encodedHeads(_:projectUUID:)``). The commit itself — one durable
    /// rename, `fsync` included, before this returns — is unchanged.
    @discardableResult
    private func publishOne(
        _ publication: HydrangeaHeadPublication
    ) throws -> HydrangeaRetentionStreamLedger? {
        let prepared = try preparePublication(publication)
        // Mutations always start from the durable map. A convenience-read cache entry must never
        // authorize replacing a heads file that is currently unreadable or malformed — and the
        // memo is only used when the files on disk are still the very ones it was proven against.
        var transaction = try openMetadataTransaction(
            publication.projectUUID, prospectiveHead: prepared.prospectiveHead,
            publication: true)
        let page = try apply(prepared, to: &transaction)
        try commitMetadataTransaction(transaction)
        return page
    }

    /// ``publishOne(_:)`` for an already-prepared publication, classified for a batch result.
    private func publishSequentially(
        _ prepared: PreparedPublication
    ) -> HydrangeaHeadPublicationResult {
        var transaction: HydrangeaShardMetadataTransaction
        do {
            transaction = try openMetadataTransaction(
                prepared.touchedKeys[0].streamKey.projectUUID,
                prospectiveHead: prepared.prospectiveHead)
            _ = try apply(prepared, to: &transaction)
        } catch {
            return .rejected(error)
        }
        do {
            try commitMetadataTransaction(transaction)
            return .published
        } catch {
            return .failed(error)
        }
    }

    private func apply(
        _ prepared: PreparedPublication, to transaction: inout HydrangeaShardMetadataTransaction
    ) throws -> HydrangeaRetentionStreamLedger? {
        switch prepared {
        case .advance(let head):
            try applyAdvance(head, to: &transaction)
            return nil
        case .checkpoint(let head, let declared):
            return try applyCheckpoint(head, declared: declared, to: &transaction)
        case .projectContentPair(let history, let root):
            try applyProjectContentPair(history: history, root: root, to: &transaction)
            return nil
        }
    }

    /// Whether `candidate` is the head `current` already is, at the same position, with the full
    /// list where `current` holds only its 64-root no-count tail (what a member adopted from an
    /// older build that was sent the bounded form). The one same-position replacement the store
    /// accepts: its retention is a strict superset, so nothing the stored head claims is lost.
    private static func upgradesRetention(
        _ candidate: HydrangeaHead, over current: HydrangeaHead?
    ) -> Bool {
        guard let current, candidate.ownerGeneration == current.ownerGeneration,
            candidate.snapshotSeq == current.snapshotSeq, candidate.manifestID == current.manifestID,
            (candidate.keyGeneration ?? 1) == (current.keyGeneration ?? 1),
            let stored = current.retention, let offered = candidate.retention,
            !HydrangeaRetentionRoots.isPartial(candidate)
        else { return false }
        return HydrangeaRetentionRoots.isTail(stored, of: offered)
    }

    private func applyAdvance(
        _ head: HydrangeaHead, to transaction: inout HydrangeaShardMetadataTransaction
    ) throws {
        try Self.refuseUnprovableUnknownLane(head, in: transaction.heads)
        let storedKey = HydrangeaStoredHeadKey(head: head)
        let previous = transaction.heads[storedKey]
        if !Self.upgradesRetention(head, over: previous) {
            try Self.validateMonotonicAdvance(head, over: previous)
        }
        transaction.setHead(head, for: storedKey)
        // Stage 2a: fold the advance into the retention shadow ledger in the same transaction,
        // so a retention-bearing head can never be durable while the roots it names are not. A
        // recognised assertion into a ledger-less store must propagate an adoption failure: no
        // head is safer than a durable claim with no ledger. Only an already-unreadable ledger is
        // left byte-for-byte alone (GC blocks on it), while a retention-nil legacy head keeps the
        // old best-effort path so replication can never be stalled by ledger trouble.
        let state = transaction.ledger
        let ledger: HydrangeaRetentionLedger?
        if Self.recognisedRetention(head) == nil {
            ledger = try? foldedRetentionLedger(
                advancing: &transaction.heads, head: head, previous: previous, checkpoint: false,
                ledgerState: state)
        } else {
            switch state {
            case .absent, .present:
                ledger = try foldedRetentionLedger(
                    advancing: &transaction.heads, head: head, previous: previous,
                    checkpoint: false, ledgerState: state)
            case .unreadable:
                ledger = try? foldedRetentionLedger(
                    advancing: &transaction.heads, head: head, previous: previous,
                    checkpoint: false, ledgerState: state)
            }
        }
        if let ledger { transaction.ledger = .present(ledger) }
    }

    public func advanceProjectContentHeads(
        history: HydrangeaHead,
        root: HydrangeaHead
    ) throws {
        try publishOne(.projectContentPair(history: history, root: root))
    }

    private func applyProjectContentPair(
        history: HydrangeaHead, root: HydrangeaHead,
        to transaction: inout HydrangeaShardMetadataTransaction
    ) throws {
        let projectUUID = history.key.projectUUID
        // Both durable sources come from the transaction's one snapshot, read before either
        // candidate is installed. Nothing below may re-load and reinterpret one of them after a
        // write has made the other newer.
        let oldHeads = transaction.heads
        let oldLedger: HydrangeaRetentionLedger?
        switch transaction.ledger {
        case .absent: oldLedger = nil
        case .present(let ledger): oldLedger = ledger
        case .unreadable(let error): throw error
        }
        let historyKey = HydrangeaStoredHeadKey(head: history)
        let rootKey = HydrangeaStoredHeadKey(head: root)
        let oldHistory = oldHeads[historyKey]
        let oldRoot = oldHeads[rootKey]
        try Self.validateMonotonicAdvance(history, over: oldHistory)
        try Self.validateMonotonicAdvance(root, over: oldRoot)

        let historyManifest = try projectContentCandidateManifest(history)
        let rootManifest = try projectContentCandidateManifest(root)
        let historyClosure = try projectHistoryClosure(
            from: (history.manifestID, historyManifest), matching: history)
        guard rootManifest.stream == .worktreeSnapshot, rootManifest.sessionID == nil else {
            throw HydrangeaStoreError.io("project root candidate is not a nil-session root checkout")
        }

        let historySeversOldLane = oldHistory.map {
            !historyClosure.ids.contains($0.manifestID)
        } ?? true
        let newEpoch = (oldHistory.map { history.ownerGeneration > $0.ownerGeneration } ?? true)
            || (oldRoot.map { root.ownerGeneration > $0.ownerGeneration } ?? true)
        if historySeversOldLane || newEpoch {
            guard historyClosure.first.manifest.parentManifest == nil,
                historyClosure.first.manifest.historySegment?.coverage == .full,
                historyClosure.first.manifest.historySegment?.index == 0,
                rootManifest.parentManifest == nil,
                let declared = Self.recognisedRetention(root)
            else {
                throw HydrangeaStoreError.io(
                    "project-content reseed candidates are not paired parentless checkpoints")
            }
            try Self.validateCheckpointRetention(
                declared, head: root, previous: oldRoot, page: oldLedger?[rootKey])
        } else if rootManifest.parentManifest == nil {
            guard let declared = Self.recognisedRetention(root) else {
                throw HydrangeaStoreError.retentionRequired(key: root.key)
            }
            try Self.validateCheckpointRetention(
                declared, head: root, previous: oldRoot, page: oldLedger?[rootKey])
        }

        // Adoption audits the pre-advance map, so it runs before either candidate is installed.
        // The ledger is left unnormalized here: the commit normalizes it only if it changed.
        var newLedger = oldLedger
        var persistedRoot = root
        if Self.recognisedRetention(root) != nil || newLedger != nil {
            if newLedger == nil {
                newLedger = try adoptedRetentionLedger(
                    project: projectUUID, heads: oldHeads,
                    additionalClosureRoots: [history.manifestID, root.manifestID])
            }
            guard var ledger = newLedger else {
                throw HydrangeaStoreError.retentionLedgerUnavailable(projectUUID)
            }
            persistedRoot = Self.fold(
                head: root, previous: oldRoot, checkpoint: rootManifest.parentManifest == nil,
                into: &ledger)
            newLedger = ledger
        }
        // Exactly one encoded map and one atomic replacement publishes both candidates.
        transaction.setHead(history, for: historyKey)
        transaction.setHead(persistedRoot, for: rootKey)
        if let newLedger { transaction.ledger = .present(newLedger) }
    }

    private static func validateProjectContentHeadPair(
        history: HydrangeaHead, root: HydrangeaHead
    ) throws {
        guard history.key.projectUUID == root.key.projectUUID,
            history.key.stream == .history, history.key.sessionID == nil,
            root.key.stream == .worktreeSnapshot, root.key.sessionID == nil,
            let writer = history.ownerDeviceID, !writer.isEmpty,
            root.ownerDeviceID == writer,
            history.ownerGeneration == root.ownerGeneration,
            (history.keyGeneration ?? 1) == (root.keyGeneration ?? 1)
        else {
            throw HydrangeaStoreError.io("project-content head pair has mismatched lane fields")
        }
    }

    private static func validateMonotonicAdvance(
        _ candidate: HydrangeaHead, over current: HydrangeaHead?
    ) throws {
        guard let current else { return }
        let advances = candidate.ownerGeneration > current.ownerGeneration
            || (candidate.ownerGeneration == current.ownerGeneration
                && candidate.snapshotSeq > current.snapshotSeq)
        guard advances else {
            throw HydrangeaStoreError.staleHead(current: current, attempted: candidate)
        }
    }

    private func projectContentCandidateManifest(
        _ head: HydrangeaHead
    ) throws -> HydrangeaManifest {
        guard let key = keyProvider(head.key.projectUUID) else {
            throw HydrangeaStoreError.keyMissing(head.key.projectUUID)
        }
        let url = blobURL(head.manifestID, in: manifestsDir(head.key.projectUUID))
        let blob = try Data(contentsOf: url)
        guard HydrangeaCrypto.blobID(blob) == head.manifestID else {
            throw HydrangeaStoreError.io("project-content candidate manifest is corrupt")
        }
        let manifest = try HydrangeaManifest.open(blob, with: HydrangeaCrypto(projectKey: key))
        guard manifest.project.uuid == head.key.projectUUID,
            manifest.stream == head.key.stream, manifest.sessionID == head.key.sessionID,
            manifest.ownerDeviceID == head.ownerDeviceID,
            manifest.ownerGeneration == head.ownerGeneration,
            manifest.snapshotSeq == head.snapshotSeq,
            (manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1)
        else {
            throw HydrangeaStoreError.io("project-content candidate head does not match its manifest")
        }
        return manifest
    }

    private func projectHistoryClosure(
        from head: (id: String, manifest: HydrangeaManifest), matching storedHead: HydrangeaHead
    ) throws -> (first: (id: String, manifest: HydrangeaManifest), ids: Set<String>) {
        var newestFirst: [(id: String, manifest: HydrangeaManifest)] = []
        var seen = Set<String>()
        var cursor: (id: String, manifest: HydrangeaManifest)? = head
        while let entry = cursor {
            guard seen.insert(entry.id).inserted,
                entry.manifest.project.uuid == storedHead.key.projectUUID,
                entry.manifest.stream == .history, entry.manifest.sessionID == nil,
                entry.manifest.ownerDeviceID == storedHead.ownerDeviceID,
                entry.manifest.ownerGeneration == storedHead.ownerGeneration,
                (entry.manifest.keyGeneration ?? 1) == (storedHead.keyGeneration ?? 1),
                entry.manifest.payloadKind == .gitPack,
                let segment = entry.manifest.historySegment,
                segment.count >= 1, segment.index < segment.count
            else {
                throw HydrangeaStoreError.io("project history candidate has an invalid closure")
            }
            newestFirst.append(entry)
            guard let parentID = entry.manifest.parentManifest else { break }
            guard let parent = try manifest(
                id: parentID, projectUUID: storedHead.key.projectUUID)
            else {
                throw HydrangeaStoreError.io("project history candidate closure is incomplete")
            }
            guard parent.snapshotSeq < entry.manifest.snapshotSeq else {
                throw HydrangeaStoreError.io("project history candidate sequence is not monotonic")
            }
            cursor = (parentID, parent)
        }
        guard let first = newestFirst.last,
            first.manifest.parentManifest == nil,
            first.manifest.historySegment?.coverage == .full,
            first.manifest.historySegment?.index == 0
        else {
            throw HydrangeaStoreError.io("project history candidate has no parentless full base")
        }
        let oldestFirst = Array(newestFirst.reversed())
        var offset = 0
        while offset < oldestFirst.count {
            let anchor = oldestFirst[offset]
            guard let marker = anchor.manifest.historySegment, marker.index == 0,
                Int(marker.count) <= oldestFirst.count - offset,
                marker.coverage
                    == (offset == 0
                        ? HydrangeaHistoryCoverage.full : HydrangeaHistoryCoverage.selfContainedDelta)
            else {
                throw HydrangeaStoreError.io("project history candidate has an invalid group anchor")
            }
            for index in 0..<Int(marker.count) {
                let entry = oldestFirst[offset + index]
                let expectedSequence = anchor.manifest.snapshotSeq.addingReportingOverflow(
                    UInt64(index))
                guard let segment = entry.manifest.historySegment,
                    !expectedSequence.overflow,
                    segment.captureID == marker.captureID,
                    segment.index == UInt32(index), segment.count == marker.count,
                    segment.coverage == marker.coverage,
                    entry.manifest.branch == anchor.manifest.branch,
                    entry.manifest.branchTipSHA == anchor.manifest.branchTipSHA,
                    entry.manifest.snapshotSeq == expectedSequence.partialValue
                else {
                    throw HydrangeaStoreError.io(
                        "project history candidate has inconsistent group segments")
                }
            }
            offset += Int(marker.count)
        }
        return (first, seen)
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
        let storedKey = HydrangeaStoredHeadKey(head: head)
        return try publishOne(.checkpoint(head))
            ?? HydrangeaRetentionStreamLedger(
                key: head.key, writerDeviceID: storedKey.writerDeviceID)
    }

    private func applyCheckpoint(
        _ head: HydrangeaHead, declared: HydrangeaHeadRetention,
        to transaction: inout HydrangeaShardMetadataTransaction
    ) throws -> HydrangeaRetentionStreamLedger {
        try Self.refuseUnprovableUnknownLane(head, in: transaction.heads)
        let storedKey = HydrangeaStoredHeadKey(head: head)
        let previous = transaction.heads[storedKey]
        try Self.validateMonotonicAdvance(head, over: previous)
        // Validated against the ledger *as it stands*: the fold below inserts the declared roots,
        // so checking after it would check its own output.
        let state = transaction.ledger
        let page: HydrangeaRetentionStreamLedger?
        switch state {
        case .present(let existing): page = existing[storedKey]
        case .absent: page = nil
        case .unreadable(let error): throw error
        }
        try Self.validateCheckpointRetention(
            declared, head: head, previous: previous, page: page)
        transaction.setHead(head, for: storedKey)
        guard let ledger = try foldedRetentionLedger(
            advancing: &transaction.heads, head: head, previous: previous, checkpoint: true,
            ledgerState: state)
        else { throw HydrangeaStoreError.retentionLedgerUnavailable(head.key.projectUUID) }
        transaction.ledger = .present(ledger)
        // The page in canonical order — what the normalized ledger the commit writes holds —
        // without normalizing every other stream to find it.
        let folded = ledger[storedKey]
            ?? HydrangeaRetentionStreamLedger(
                key: head.key, writerDeviceID: storedKey.writerDeviceID)
        return HydrangeaRetentionLedger(v: ledger.v, streams: [folded]).normalized().streams[0]
    }

    /// Create the ledger for a project that has none, adopting whatever a pre-Stage-2a store
    /// already holds (see ``adoptedRetentionLedger(project:heads:additionalClosureRoots:)``).
    /// Idempotent: an existing ledger is returned untouched. Throws when the audit cannot be
    /// completed, in which case no ledger is written — an incomplete ledger would under-retain,
    /// and no ledger at all only over-retains.
    ///
    /// The present case is read-only, so it is served from the strict-heads memo when the memo
    /// holds the ledger and `retention-roots.json` is still exactly the file the memo recorded
    /// (every publish seeds it, ``seedStrictMemo(after:plan:snapshot:)``): the snapshotter calls
    /// this once per capture, and each call used to decode the whole ledger (19 MB on the 1034
    /// host) straight after the publish that had just written it. A miss decodes and records the
    /// result for the next call. The absent case, which writes, is unchanged.
    @discardableResult
    public func ensureRetentionLedger(project: UUID) throws -> HydrangeaRetentionLedger {
        // Statted before any read, so a file that changes mid-call leaves a fingerprint that no
        // longer matches rather than one that vouches for newer bytes.
        let ledgerFile = fileFingerprint(retentionLedgerURL(project))
        if case .file? = ledgerFile, let memo = strictHeadsMemo[project],
            let held = memo.ledger, memo.ledgerFile == ledgerFile
        {
            retentionLedgerCache[project] = held
            return held
        }
        switch retentionLedgerState(project) {
        case .present(let ledger):
            retentionLedgerCache[project] = ledger
            if let ledgerFile, strictHeadsMemo[project]?.ledgerFile == ledgerFile {
                strictHeadsMemo[project]?.ledger = ledger
            }
            return ledger
        case .unreadable(let error):
            throw error
        case .absent:
            // The absence just read *is* the snapshot's ledger; the heads are read once more,
            // strictly. Adoption leaves the heads unchanged, so only the ledger is written.
            var transaction = try openMetadataTransaction(project, knownLedger: .absent)
            let ledger = try adoptedRetentionLedger(project: project, heads: transaction.heads)
            transaction.ledger = .present(ledger)
            try commitMetadataTransaction(transaction)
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
        var transaction = try openMetadataTransaction(project, knownLedger: .present(existing))
        var ledger = existing
        let originalHeads = transaction.heads
        for (storedKey, head) in originalHeads.sorted(by: Self.headEntrySort) {
            transaction.setHead(
                Self.fold(head: head, previous: nil, checkpoint: false, into: &ledger),
                for: storedKey)
        }
        let normalized = ledger.normalized()
        guard normalized != existing || transaction.heads != originalHeads else {
            retentionLedgerCache[project] = existing
            return existing
        }
        // Only the file that actually changed is written (see the write plan).
        transaction.ledger = .present(normalized)
        try commitMetadataTransaction(transaction)
        return normalized
    }

    // MARK: - GC (spec §7.3 — mirror-autonomous, pure local rules, no delete verbs anywhere)

    /// Hold a counted activity lease across a complete operation that may make several store calls.
    /// GC observes the count synchronously on this actor, once, where its pass stops suspending,
    /// and skips rather than racing a partial write; its warm phase only reads manifests into the
    /// graph cache, so it runs under a lease. A lease acquired while eviction is pending sees the
    /// project as empty through the serving APIs; eviction commit rechecks this count and will not
    /// remove a directory under a live lease.
    ///
    /// `holder` names the caller (`<file>:<line>`, taken from the call site by default) so a GC
    /// pass turned away by the lease can say who held it and for how long.
    public func withProjectActivity<Result: Sendable>(
        project: UUID,
        holder: String = #fileID,
        line: UInt = #line,
        operation: @escaping @Sendable () async throws -> Result
    ) async rethrows -> Result {
        projectActivityCounts[project, default: 0] += 1
        nextActivityLeaseID &+= 1
        let leaseID = nextActivityLeaseID
        projectActivityLeases[project, default: []].append(
            ProjectActivityLease(
                id: leaseID, holder: "\(holder):\(line)", since: ContinuousClock.now))
        defer {
            let remaining = projectActivityCounts[project, default: 1] - 1
            projectActivityCounts[project] = remaining == 0 ? nil : remaining
            projectActivityLeases[project]?.removeAll { $0.id == leaseID }
            if projectActivityLeases[project]?.isEmpty == true { projectActivityLeases[project] = nil }
        }
        return try await operation()
    }

    /// One open ``withProjectActivity(project:holder:line:operation:)`` lease, for the GC pass line.
    private struct ProjectActivityLease {
        let id: UInt64
        let holder: String
        let since: ContinuousClock.Instant
    }

    /// The open leases per project, in the order they were taken (so `first` is the oldest).
    /// Mirrors ``projectActivityCounts``; only the GC pass line reads it.
    private var projectActivityLeases: [UUID: [ProjectActivityLease]] = [:]
    private var nextActivityLeaseID: UInt64 = 0

    /// The oldest open activity lease on `project` and how long it has been open: what a pass
    /// turned away by the lease reports (`leaseHolder=` / `leaseAgeMs=`), so the owner can judge
    /// whether the lease is a long read or a stuck one. Nil when no lease is open.
    func oldestActivityLease(project: UUID) -> (holder: String, ageMs: Int)? {
        guard let lease = projectActivityLeases[project]?.first else { return nil }
        let age = lease.since.duration(to: ContinuousClock.now).components
        let ms = age.seconds * 1000 + age.attoseconds / 1_000_000_000_000_000
        return (lease.holder, Int(max(0, ms)))
    }

    /// Retired (1040). The warm phase used to give up on its pass once a lease had been open this
    /// long; on 1039 that ended every attempt over atlas's 275k-manifest project two seconds
    /// after the standby's converge-follow lease opened. The warm phase only reads, and what it
    /// reads is kept, so a lease no longer stops it: the pass waits for the leases at the door of
    /// its exclusive tail instead (`setGCTailLeaseWait`). Kept so old callers compile; no effect.
    func setGCWarmLeaseGrace(_ grace: Duration) {}

    // MARK: GC tail wait (1040)

    /// How long the exclusive tail of the pass waits, by default, for the project's activity
    /// leases to close before it ends `skippedBusy abortedAt=tail`. The node's producer sets it:
    /// on 1039 the standby's converge-follow lease opened every ~2.5 min for 0.4-2 s, so 90 s
    /// sees several gaps, and a chain sync reaching its boundary meanwhile yields to the pass.
    public static let defaultGCTailLeaseWait: Duration = .seconds(90)

    /// Zero on a store nobody configured (the trace root's, tests): its pass is turned away at the
    /// tail's door at once, as the post-warm check did. A caller of such a store may hold the
    /// project's lease around the pass; the producer that sets a wait never does.
    private var gcTailLeaseWait: Duration = .zero
    /// The lease count is one dictionary read on this actor, so polling it is cheap.
    private var gcTailPollInterval: Duration = .milliseconds(100)
    /// Projects whose pass is waiting at the tail's door right now: a chain-sync boundary yields
    /// to it (`gcWindowWanted`), whatever the cooldown says.
    private var gcTailWaitingProjects: Set<UUID> = []

    public func setGCTailLeaseWait(_ wait: Duration, poll: Duration = .milliseconds(100)) {
        gcTailLeaseWait = max(.zero, wait)
        gcTailPollInterval = max(.milliseconds(1), poll)
    }

    /// Whether a pass over `project` is waiting for its leases to close at the tail's door.
    public func gcTailWaiting(project: UUID) -> Bool { gcTailWaitingProjects.contains(project) }

    /// The gap the tail waits for, in whole seconds, for the `could not get … s` notice.
    private var gcTailLeaseWaitSeconds: Int {
        Int((Double(HydrangeaGCPassStats.milliseconds(gcTailLeaseWait)) / 1000).rounded())
    }

    // MARK: GC window (1036)
    //
    // Canary 1034, atlas: one project skipped by GC 12 of 12 times in three hours, because chain
    // syncs of 1-2 minutes ran back to back under activity leases and every probe landed inside
    // one. GC still never runs under a lease; the sync coordinator instead yields between two
    // chain syncs (`HydrangeaSyncCoordinator.yieldToGarbageCollection`) while a pass is wanted,
    // and this is the rendezvous it yields into.

    private static let gcWindowLog = Logger(subsystem: "com.nucleic", category: "gc")

    /// Projects whose last pass was turned away by an activity lease (or that a caller marked), and
    /// that no pass has since got through for. Set and cleared only where a pass ends.
    private var gcWantedProjects: Set<UUID> = []
    /// Passes ended per project: the window waits for it to move, which is how it knows a pass ran
    /// without the store having to hand the pass's result to the waiter.
    private var gcPassSequence: [UUID: UInt64] = [:]
    /// Asked to run the pass a window is waiting for. The producer owns when and how a pass runs
    /// (full-mode authorization, diagnostics, the trace root), so the store only asks.
    private var gcWindowHandler: (@Sendable (UUID) -> Void)?
    /// Polling rather than continuations: a window lasts seconds to minutes and 100 ms is noise
    /// beside a pass, and there is no waiter bookkeeping to leak on cancellation.
    private var gcWindowPollInterval: Duration = .milliseconds(100)
    /// The `gc window:` lines this store logged, newest last. Test observability.
    private(set) var gcWindowLines: [String] = []

    /// How one GC window ended.
    public struct GCWindowResult: Sendable, Equatable {
        public enum Ended: Sendable, Equatable {
            /// A pass for the project ended with this outcome (`skippedBusy` when a lease turned
            /// it away on every attempt before the deadline).
            case pass(HydrangeaGCOutcome)
            case timedOut
            case cancelled
        }

        public var yieldedMs: Int
        public var ended: Ended
        /// The lease holder that turned a pass away during the window, when one did.
        public var leaseHolder: String?

        /// A pass got through the lease: the project no longer wants a window.
        public var passRan: Bool {
            if case .pass(let outcome) = ended { return outcome != .skippedBusy }
            return false
        }

        var outcomeName: String {
            switch ended {
            case .pass(let outcome): return outcome.rawValue
            case .timedOut: return "timedOut"
            case .cancelled: return "cancelled"
            }
        }

        func line(project: UUID) -> String {
            "gc window: project=\(project.uuidString.prefix(8)) yielded \(yieldedMs) ms,"
                + " pass outcome=\(outcomeName)"
                + (leaseHolder.map { " leaseHolder=\($0)" } ?? "")
        }
    }

    /// Whether a pass over `project` is due and was last turned away by a lease.
    public func gcWanted(project: UUID) -> Bool { gcWantedProjects.contains(project) }

    /// Whether a chain-sync boundary should yield to a pass over `project`: it is wanted *and* a
    /// producer is installed to run one. A store nobody asks for passes (the trace root's) would
    /// otherwise hold its syncs for the whole bound, to no end. A pass waiting at its tail's door
    /// (1040) wants the boundary too: the gap it waits for is exactly what the yield gives it.
    public func gcWindowWanted(project: UUID) -> Bool {
        gcWindowHandler != nil
            && (gcWantedProjects.contains(project) || gcTailWaitingProjects.contains(project))
    }

    /// Ask for a window on `project`: the next chain-sync boundary yields to a pass.
    public func markGCWanted(project: UUID) { gcWantedProjects.insert(project) }

    public func setGCWindowHandler(_ handler: (@Sendable (UUID) -> Void)?) {
        gcWindowHandler = handler
    }

    func setGCWindowPollInterval(_ interval: Duration) { gcWindowPollInterval = interval }

    /// Hold a window open on `project` for up to `maxWait`: let the leases already open on it
    /// close (nothing is interrupted), ask the producer to run the pass, and wait for a pass to end.
    /// A pass turned away again by a lease some other caller took in the gap is asked for again
    /// while time remains. Takes no lease itself, and logs exactly one
    /// `gc window: project=<id> yielded <n> ms, pass outcome=<…>` line when it ends.
    ///
    /// 1040: a pass no longer stops in its warm phase for a lease; it waits for the leases at
    /// its exclusive tail. So the window joins a pass already in flight instead of asking for
    /// another, `maxWait` never cuts a pass while it waits at its tail's door, and a pass that
    /// waited that wait out ends the window (`pass outcome=skippedBusy`) rather than being asked
    /// for again until `maxWait` — on 1039 four windows each yielded 300 s and timed out.
    public func runGCWindow(project: UUID, maxWait: Duration) async -> GCWindowResult {
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start + maxWait
        var skippedHolder: String?

        func finish(_ ended: GCWindowResult.Ended) -> GCWindowResult {
            let elapsed = start.duration(to: clock.now).components
            let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            let result = GCWindowResult(
                yieldedMs: Int(max(0, ms)), ended: ended, leaseHolder: skippedHolder)
            let line = result.line(project: project)
            gcWindowLines.append(line)
            if gcWindowLines.count > 16 { gcWindowLines.removeFirst(gcWindowLines.count - 16) }
            Self.gcWindowLog.notice("\(line, privacy: .public)")
            return result
        }
        func pause() async {
            // Past the deadline only while a pass waits at its tail's door: the usual interval.
            let remaining = clock.now.duration(to: deadline)
            try? await Task.sleep(
                for: remaining > .zero ? min(gcWindowPollInterval, remaining) : gcWindowPollInterval)
        }
        func passEnded() -> GCWindowResult.Ended {
            .pass(manifestGraphCache.lastPass[project]?.outcome ?? .unknown)
        }

        while true {
            let requested: UInt64
            if manifestGraphCache.collecting.contains(project) {
                // A pass already in flight — the producer's own, or one asked for earlier — is
                // waited for, not asked for again (1040): past its warm phase, its own tail wait
                // bounds it, and this window is the gap that wait is looking for.
                requested = gcPassSequence[project, default: 0]
            } else {
                // The leases of syncs already in flight close on their own; this window never
                // cuts one.
                while projectActivityCounts[project, default: 0] > 0 {
                    if !gcWantedProjects.contains(project) { return finish(passEnded()) }
                    if Task.isCancelled { return finish(.cancelled) }
                    if clock.now >= deadline { return finish(.timedOut) }
                    await pause()
                }
                // The producer's own pass got through meanwhile: nothing left to wait for.
                if !gcWantedProjects.contains(project) { return finish(passEnded()) }
                requested = gcPassSequence[project, default: 0]
                gcWindowHandler?(project)
            }
            while gcPassSequence[project, default: 0] == requested {
                if Task.isCancelled { return finish(.cancelled) }
                // The deadline never cuts a pass waiting at its tail's door (1040): that wait has
                // its own bound, and timing out here would only re-open the gap it waits for.
                if clock.now >= deadline && !gcTailWaitingProjects.contains(project) {
                    return finish(.timedOut)
                }
                await pause()
            }
            guard let stats = manifestGraphCache.lastPass[project], stats.outcome == .skippedBusy
            else { return finish(passEnded()) }
            if let holder = stats.leaseHolder { skippedHolder = holder }
            // A pass that waited its tail wait out is not asked for again inside this window: the
            // producer's busy backoff retries it, and starts at the tail.
            if stats.abortedAt == "tail" || clock.now >= deadline {
                return finish(.pass(.skippedBusy))
            }
        }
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
    ) async -> HydrangeaGCProjectReport {
        let sequenceBefore = gcPassSequence[project, default: 0]
        var report = await collectGarbagePass(
            project: project, policy: policy, mode: mode, now: now, fullModePolicy: fullModePolicy)
        // The pass's `defer` hands its figures to `lastPass` after the report is returned, so the
        // two figures the node's adaptive schedule reads are copied here. A pass turned away at
        // the door (eviction pending, another pass in flight) never reaches that `defer`: the
        // sequence has not moved, `lastPass` is an older pass's, and the fields stay nil.
        if gcPassSequence[project, default: 0] != sequenceBefore,
           let stats = manifestGraphCache.lastPass[project]
        {
            report.manifestCount = stats.manifests > 0 ? stats.manifests : nil
            report.peakFootprintDeltaBytes = stats.peakFootprintDeltaBytes
        }
        return report
    }

    private func collectGarbagePass(
        project: UUID,
        policy: HydrangeaRetention,
        mode: HydrangeaGCMode,
        now: Date,
        fullModePolicy: HydrangeaGCFullModePolicy?
    ) async -> HydrangeaGCProjectReport {
        var report = HydrangeaGCProjectReport(
            projectUUID: project, mode: mode, outcome: mode == .reportOnly ? .reportOnly : .completed,
            startedAt: now, completedAt: now)

        /// What makes the project busy right now, if anything. The two are not alike. A pending
        /// eviction has retracted the project's heads and is about to remove its directory, so
        /// nothing in it is worth warming: it turns a pass away at the door and stops a warm phase
        /// under way. An activity lease is a complete multi-call operation, often a read — the
        /// lock fold behind the app's ~20 s lock snapshot holds one — and is checked once, where
        /// the pass stops suspending. On 1027 that lease aborted every warm phase of a
        /// 246,725-manifest project, which then re-listed and re-sorted itself on every producer
        /// pass, 14-20 s each. A lease already open when the pass is called turns it away before
        /// the warm phase (1033: 11 such passes in 2 h cost 8-69 s each; the caller may be the
        /// lease's own holder, so the pass must not wait for it); one that opens during the warm
        /// phase is waited for, bounded, at the door of the exclusive tail (1040).
        func busyReason() -> HydrangeaGCBusyReason? {
            if pendingEvictions[project] != nil { return .evictionPending }
            if projectActivityCounts[project, default: 0] > 0 { return .activityLease }
            return nil
        }
        if pendingEvictions[project] != nil {
            report.outcome = .skippedBusy
            manifestGraphCache.noteEntrySkip(project, reason: .evictionPending)
            return report
        }
        // The warm phase below suspends, so a second pass over the same project could interleave
        // with this one. It is the same pass a moment later; the producer simply retries it.
        guard manifestGraphCache.collecting.insert(project).inserted else {
            report.outcome = .skippedBusy
            manifestGraphCache.noteEntrySkip(project, reason: .passInFlight)
            return report
        }
        manifestGraphCache.entrySkips[project] = nil
        // Memory attribution (footprint-peak line): name the pass as the active task while it
        // runs, hand the freed heap back to the system after it, and log one `gc pass` line.
        let gcLabel = "project=\(project.uuidString.prefix(8))"
        let gcTask = HydrangeaActiveTasks.shared.begin("gc \(gcLabel)")
        let passClock = ContinuousClock()
        let passStart = passClock.now
        let readFootprint = manifestGraphCache.footprint
        let startFootprint = readFootprint()
        var peakFootprint = startFootprint
        /// What `peakFootprintDeltaBytes` is measured from: the footprint at entry, until a pass
        /// that seeds its graph from the persisted cache takes the footprint right after the seed
        /// (1043). The seed is reported on its own (`seedDeltaBytes=`) and is not the pass's.
        var baselineFootprint = startFootprint
        /// The graph's size when the highest sample was taken (`graphBytesAtPeak=`).
        var peakGraphBytes = 0
        /// The phase the pass is in, and the one its highest footprint sample was taken in
        /// (`peakPhase=` on the line, 1041).
        var gcPhase = "entry"
        var peakPhase = "entry"
        func samplePeakFootprint() {
            guard let sample = readFootprint() else { return }
            if sample > (peakFootprint ?? 0) || peakFootprint == nil {
                peakFootprint = sample
                peakPhase = gcPhase
                peakGraphBytes = manifestGraphCache.graphs[project]?.approximateBytes ?? 0
            }
        }
        var stats = HydrangeaGCPassStats(projectUUID: project, outcome: report.outcome)
        /// The warm phase began (its state is this pass's to hand on) / the pass got through the
        /// tail's door. A pass that warmed and then ended short of its tail leaves the warm state
        /// marked for the next pass to resume.
        var warmBegan = false
        var reachedTail = false
        /// The persisted graph cache (1042): the key the pass seeded under (nil until it did) and
        /// the graph's held-manifest count right after, so the end of the pass can tell whether
        /// the graph moved and whether this pass may save it.
        var graphCacheKey: HydrangeaCrypto.ProjectKey?
        var graphPresentAtStart = -1
        /// The tail's own clock (1043): when the pass got through its door, when its sweep began,
        /// and the time each part of the tail took (see `HydrangeaGCPassStats.tailMs`). Read once,
        /// in the `defer`; nothing here touches the file system. `sweepListTime` is the part of
        /// the listing time that falls inside the sweep, taken out of the sweep's.
        var tailStart: ContinuousClock.Instant?
        var sweepStart: ContinuousClock.Instant?
        var tailStatTime = Duration.zero
        var tailListTime = Duration.zero
        var tailDecodeTime = Duration.zero
        var tailMarkTime = Duration.zero
        var sweepListTime = Duration.zero
        defer {
            if let tailStart {
                let tailEnd = passClock.now
                stats.tailMs = HydrangeaGCPassStats.milliseconds(tailStart.duration(to: tailEnd))
                stats.tailStatMs = HydrangeaGCPassStats.milliseconds(tailStatTime)
                stats.tailListMs = HydrangeaGCPassStats.milliseconds(tailListTime)
                stats.tailDecodeMs = HydrangeaGCPassStats.milliseconds(tailDecodeTime)
                stats.tailMarkMs = HydrangeaGCPassStats.milliseconds(tailMarkTime)
                if let sweepStart {
                    stats.tailSweepMs = HydrangeaGCPassStats.milliseconds(
                        sweepStart.duration(to: tailEnd) - sweepListTime)
                }
            }
            manifestGraphCache.collecting.remove(project)
            gcTailWaitingProjects.remove(project)
            if warmBegan { manifestGraphCache.warmStates[project]?.pendingResume = !reachedTail }
            samplePeakFootprint()
            stats.outcome = report.outcome
            stats.peakPhase = peakPhase
            stats.graphNodes = manifestGraphCache.graphs[project]?.nodes.count ?? 0
            stats.cacheSeeded = manifestGraphCache.graphCacheSeeded[project] ?? 0
            // Saved only after a pass that got through its tail and completed (or reported);
            // never after one that stopped in or right after its warm phase.
            if warmBegan, let graphCacheKey {
                let presentNow = manifestGraphCache.graphs[project]?.presentCount ?? -1
                noteManifestGraphPassEnded(
                    project: project, key: graphCacheKey, storeRoot: root,
                    changed: stats.manifestsDecoded > 0 || presentNow != graphPresentAtStart,
                    completed: reachedTail
                        && (report.outcome == .completed || report.outcome == .reportOnly))
            }
            stats.bytesFreed = report.manifestBytesRemoved + report.shardBytesRemoved
                + report.quarantineBytesRemoved
            if let start = baselineFootprint, let peak = peakFootprint {
                stats.peakFootprintDeltaBytes = peak > start ? peak - start : 0
            }
            stats.graphBytesAtPeak = peakGraphBytes
            let elapsed = passStart.duration(to: passClock.now).components
            stats.elapsedSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            manifestGraphCache.lastPass[project] = stats
            // The GC window's signal (1036): a lease turned the pass away, so a window is wanted;
            // any pass that got through, whatever it found, ends the want. A pass stopped for an
            // eviction or a cancelled caller says nothing about leases and leaves it as it was.
            gcPassSequence[project, default: 0] &+= 1
            if report.outcome == .skippedBusy {
                if stats.busy == .activityLease { gcWantedProjects.insert(project) }
            } else {
                gcWantedProjects.remove(project)
            }
            stats.emit()
            if report.shardFilesRemoved + report.manifestFilesRemoved
                + report.quarantineFilesRemoved > 0
            {
                persistUsageAfterRemoval(project)
            }
            HydrangeaActiveTasks.shared.end(gcTask)
            // A pass that listed or decoded manifests leaves freed heap worth handing back,
            // whatever its outcome. The pass that frees the most is the first after launch: it
            // warms every manifest and is then skipped busy at the lease check where it stops
            // suspending. One that read the cache alone still built a URL and a sort key per
            // listed manifest, 246,725 of them on 1027's largest project. One that listed and
            // decoded nothing — refused at the gate, key missing, a project the store holds
            // nothing of — allocated nothing: on 1027 the trace root's pass over a project it
            // holds nothing of was followed by a relief that reclaimed 0 bytes, every time. Off
            // the store actor, so the relief never holds up the next call into the store.
            // A `skippedUnchanged` pass repeats the completing pass's figures on its line but
            // allocated nothing.
            if (stats.manifestsDecoded > 0 || stats.manifests > 0)
                && report.outcome != .skippedUnchanged
            {
                let relieve = manifestGraphCache.pressureRelief
                Task.detached(priority: .utility) { relieve("gc \(gcLabel)") }
            }
        }
        // Full mode's admission gate, decided before a single byte of the store is read so that
        // every refusal below is provably zero-deletion. A nil policy keeps the pre-Stage-2b
        // outcome exactly: the capability is what authorizes planning, and its absence is not a
        // metadata defect but simply an unauthorized caller.
        let passWallStart = manifestGraphCache.clock()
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

        // Unchanged since the last completed pass (1038): canary 1037 ran GC over project 39E59D6F
        // every 1-2 h, 90-99 s and a 530 MB footprint delta each, rebuilding a 389k-ref graph that
        // the memo had already saved from decoding (`decoded=1`) to free under 300 KB in 4 h.
        // When the project's fan-outs, heads.json, retention ledger, key, mode and age floors all
        // match what the last completed pass saw, and no blob that pass found too young has aged
        // in since, the answer is the same one: finish here, before the lease check (a project
        // nothing has touched needs no window and must not hold a sync for one) and before the
        // warm phase. `.full` never skips: its retirement plan also depends on the fleet policy.
        // A mismatch drops the old mark; only a clean completion below records a new one.
        var unchangedCapture: UnchangedCapture?
        if mode != .full {
            unchangedCapture = unchangedFingerprint(project: project, key: key, mode: mode, policy: policy)
            if let capture = unchangedCapture,
               let mark = manifestGraphCache.unchangedMarks[project],
               mark.fingerprint == capture.fingerprint,
               mark.validUntil.map({ now <= $0 }) ?? true
            {
                manifestGraphCache.unchangedSkips += 1
                stats.abortedAt = "entry"
                stats.manifests = mark.manifests
                stats.shards = mark.shards
                stats.shardRefs = mark.shardRefs
                stats.graphBytes = mark.graphBytes
                report.outcome = .skippedUnchanged
                return report
            }
            manifestGraphCache.unchangedMarks[project] = nil
        }

        // An open activity lease turns the pass away here, before anything is listed, decoded or
        // sorted (1033: a late skip cost 8-69 s and a 340-507 MB footprint delta, 11 times in
        // 2 h). The caller may itself hold that lease, so this check never waits; the GC window
        // gives the retry its gap. A lease that opens once the pass is under way is waited for,
        // bounded, at the tail's door (1040). The line says who holds the lease and for how long
        // (when GC may run is unchanged: never under a lease).
        if let busy = busyReason() {
            stats.busy = busy
            stats.abortedAt = "entry"
            if busy == .activityLease, let lease = oldestActivityLease(project: project) {
                stats.leaseHolder = lease.holder
                stats.leaseAgeMs = lease.ageMs
            }
            if busy == .activityLease, gcTailLeaseWait > .zero {
                _ = manifestGraphCache.noteGapMissed(
                    project, tailExhausted: false, waitedSeconds: gcTailLeaseWaitSeconds,
                    holder: stats.leaseHolder, now: manifestGraphCache.clock())
            }
            report.outcome = .skippedBusy
            return report
        }

        // Warm phase (1040: one fan-out directory at a time, resumable, never stopped by a lease):
        // bring the project's compact graph up to date, yielding the store actor between decodes.
        // It only reads manifests into the cache, so it runs under activity leases and stops — as
        // `skippedBusy`, which the producer retries — only for a pending eviction or a cancelled
        // caller. It is purely an accelerator: the exclusive tail below re-lists and
        // re-synchronizes without suspending, so what this pass plans against is exactly the store
        // as it stands at that point, the same atomic snapshot the dictionary pass read. A
        // manifest that fails verification here just ends the warm phase; the tail reports it in
        // listing order. Whatever it recorded stays cached, whatever the pass's outcome, and a
        // fan-out it walked to the end is skipped by the next pass until its directory changes:
        // a pass that ended at the tail's door (or for an eviction) is resumed, not started over.
        // Each batch is one fan-out's listing (~1/256 of the project), released with the batch;
        // on 1039 the whole-project listing was the 270-537 MB peak of every first attempt.
        //
        // Persisted graph cache (1042): the first pass over a project in a process first seeds its
        // graph from `<root>/.gc-graph-cache/<project>.gc-graph-cache-v1.bin` when the file's
        // version, project, key digest, store identity and checksum all hold (read off the actor;
        // a later pass does not suspend here). A seeded node is exactly a node an earlier pass of
        // this process would have left: the warm phase still stats every listed manifest and
        // decodes any whose stamp differs, and lists every fan-out (no directory stamp is
        // persisted); the tail still forgets any node whose manifest is gone. See
        // `HydrangeaShardStoreGCGraphCache.swift`.
        //
        // The seed is accounted apart from the pass (1043): the graph it builds from the file is
        // resident whatever the pass does next (on 1042 the first pass over a 296,523-node cache
        // reported a 296 MB peak that was counted from before the seed, with
        // `graphBytes=93470408` of graph in it). A pass that seeded takes the footprint right
        // after the seed:
        // `seedDeltaBytes` is that minus the footprint at entry, and `peakFootprintDeltaBytes`
        // is measured from it. A pass that did not seed reads nothing extra and is as before.
        let seededBefore = manifestGraphCache.graphCacheSeeded[project]
        await seedManifestGraphFromPersistedCache(project: project, key: key, storeRoot: root)
        if seededBefore == nil, manifestGraphCache.graphCacheSeeded[project] != nil,
           let afterSeed = readFootprint()
        {
            if let entry = startFootprint, afterSeed > entry {
                stats.seedDeltaBytes = afterSeed - entry
            }
            baselineFootprint = afterSeed
            peakFootprint = afterSeed
            peakPhase = gcPhase
            peakGraphBytes = manifestGraphCache.graphs[project]?.approximateBytes ?? 0
        }
        graphCacheKey = key
        graphPresentAtStart = manifestGraphCache.graphs[project]?.presentCount ?? -1
        let warmStart = passClock.now
        var warmListed = 0
        if manifestGraphCache.graphs[project]?.key != key
            || manifestGraphCache.warmStates[project]?.key != key
        {
            manifestGraphCache.warmStates[project] = HydrangeaGCWarmState(key: key)
        }
        warmBegan = true
        gcPhase = "warm"
        stats.resumed = manifestGraphCache.warmStates[project]?.pendingResume ?? false
        if let fanouts = HydrangeaGCWarmState.fanouts(in: manifestsDir(project)) {
            let crypto = HydrangeaCrypto(projectKey: key)
            manifestGraphCache.graphs[project, default: HydrangeaManifestGraph(key: key)]
                .adopt(key: key)
            var sinceYield = 0
            var yields = 0
            var warmStopped = false
            var listedFanouts = Set<String>()
            for fanout in fanouts {
                let name = fanout.lastPathComponent
                listedFanouts.insert(name)
                let trust = manifestGraphCache.graphs[project]?.stampTrust
                    ?? HydrangeaManifestStampTrust()
                // Read before the stat, as for a manifest's stamp: a later change is later than it.
                let observedAtNs = trust.nowNs()
                guard let directoryStamp = HydrangeaGCDirectoryStamp(path: fanout.path) else {
                    continue
                }
                if let walked = manifestGraphCache.warmStates[project]?.walked[name],
                   walked.stamp == directoryStamp
                {
                    warmListed += walked.manifests
                    continue
                }
                guard let batch = HydrangeaGCWarmState.batch(in: fanout) else { continue }
                warmListed += batch.count
                // The fan-out each manifest was found in, so the tail can name an unchanged
                // fan-out's manifests from the graph instead of listing it (1041). `refresh`
                // renders the URL's name and path inside a pool and reads nothing outside one:
                // nothing per manifest is left to the cooperative thread's pool across the yield.
                let tag = HydrangeaGCWarmState.fanoutTag(name)
                for url in batch {
                    let outcome = manifestGraphCache.graphs[
                        project, default: HydrangeaManifestGraph(key: key)
                    ].refresh(url, project: project, crypto: crypto, fanoutTag: tag).outcome
                    if outcome == .unreadable {
                        warmStopped = true
                        break
                    }
                    if outcome == .decoded { stats.manifestsDecoded += 1 }
                    sinceYield += 1
                    guard outcome == .decoded || sinceYield >= manifestGraphCache.warmYieldEvery
                    else { continue }
                    sinceYield = 0
                    yields += 1
                    if yields % 64 == 0 { samplePeakFootprint() }
                    await Task.yield()
                    if let hook = manifestGraphCache.warmYieldHook {
                        await hook(project, stats.manifestsDecoded)
                    }
                    if pendingEvictions[project] != nil {
                        stats.abortedBusy = true
                        stats.abortedAt = "warm"
                        stats.busy = .evictionPending
                        stats.manifests = warmListed
                        stats.warmMs = HydrangeaGCPassStats.milliseconds(
                            warmStart.duration(to: passClock.now))
                        report.outcome = .skippedBusy
                        return report
                    }
                    // A lease opening here no longer stops the warm phase (1040): it only reads.
                    // The lease is waited for, bounded, at the tail's door below.
                    //
                    // Cancelled: the producer is stopping and waits for this pass, so stop here,
                    // as `skippedBusy`, which a later pass retries. Safe at any yield — the warm
                    // phase only fills the cache, and what it recorded stays.
                    if Task.isCancelled {
                        stats.manifests = warmListed
                        stats.warmMs = HydrangeaGCPassStats.milliseconds(
                            warmStart.duration(to: passClock.now))
                        report.outcome = .skippedBusy
                        return report
                    }
                    // Another adopter may have re-keyed the shared graph while this one yielded;
                    // what was walked under the old key then vouches for nothing.
                    if manifestGraphCache.graphs[project]?.key != key {
                        manifestGraphCache.warmStates[project] = HydrangeaGCWarmState(key: key)
                    }
                    manifestGraphCache.graphs[project, default: HydrangeaManifestGraph(key: key)]
                        .adopt(key: key)
                }
                if warmStopped { break }
                // Walked to the end: a settled directory stamp vouches for the fan-out until an
                // entry is created, removed or renamed in it.
                if directoryStamp.changedNs <= observedAtNs &- trust.settleNs {
                    manifestGraphCache.warmStates[project]?.walked[name] = HydrangeaGCWarmState
                        .Walked(stamp: directoryStamp, manifests: batch.count)
                }
                samplePeakFootprint()
            }
            if !warmStopped, let walked = manifestGraphCache.warmStates[project]?.walked {
                for name in walked.keys where !listedFanouts.contains(name) {
                    manifestGraphCache.warmStates[project]?.walked[name] = nil
                }
            }
        }
        samplePeakFootprint()
        stats.warmMs = HydrangeaGCPassStats.milliseconds(warmStart.duration(to: passClock.now))

        // The door of the exclusive tail (1040). From the moment it is passed to the pass's end
        // nothing suspends, so it is passed only with no activity lease open and no eviction
        // pending — the same check, at the same place, as the post-warm check it replaces, which
        // turned the pass away at the first look. It now waits for open leases to close, bounded
        // by `gcTailLeaseWait`, re-reading the count on this actor every `gcTailPollInterval`;
        // while it waits, a chain sync reaching its boundary yields to it (`gcWindowWanted`).
        // The loop's last read of the count and the tail's first statement share one turn of
        // the actor, so no lease, and no call of a publication outside one, can start between
        // them or anywhere in the tail; a publication that begins meanwhile runs after the pass.
        // If the bound passes, the pass ends `skippedBusy abortedAt=tail` with the warm phase's
        // work kept, so the next pass (the producer's busy backoff) starts at the tail.
        if pendingEvictions[project] == nil, projectActivityCounts[project, default: 0] > 0 {
            let waitStart = passClock.now
            let waitDeadline = waitStart + gcTailLeaseWait
            var holder = oldestActivityLease(project: project)
            gcTailWaitingProjects.insert(project)
            while projectActivityCounts[project, default: 0] > 0,
                  pendingEvictions[project] == nil, !Task.isCancelled,
                  passClock.now < waitDeadline
            {
                if let current = oldestActivityLease(project: project) { holder = current }
                try? await Task.sleep(
                    for: min(gcTailPollInterval, passClock.now.duration(to: waitDeadline)))
            }
            gcTailWaitingProjects.remove(project)
            stats.tailWaitMs = HydrangeaGCPassStats.milliseconds(
                waitStart.duration(to: passClock.now))
            if pendingEvictions[project] == nil, projectActivityCounts[project, default: 0] > 0 {
                let lease = oldestActivityLease(project: project) ?? holder
                stats.busy = .activityLease
                stats.abortedAt = "tail"
                stats.manifests = warmListed
                stats.leaseHolder = lease?.holder
                stats.leaseAgeMs = lease?.ageMs
                if gcTailLeaseWait > .zero, !Task.isCancelled {
                    _ = manifestGraphCache.noteGapMissed(
                        project, tailExhausted: true,
                        waitedSeconds: gcTailLeaseWaitSeconds, holder: lease?.holder,
                        now: manifestGraphCache.clock())
                }
                report.outcome = .skippedBusy
                return report
            }
        }
        if pendingEvictions[project] != nil {
            stats.busy = .evictionPending
            stats.abortedAt = "tail"
            stats.manifests = warmListed
            report.outcome = .skippedBusy
            return report
        }
        reachedTail = true
        gcPhase = "tail"
        tailStart = passClock.now
        manifestGraphCache.noteTailReached(project)

        // The warm phase yields, so the fleet snapshot the admission gate accepted can have aged
        // out since. Full mode deletes on the strength of that snapshot, so it is judged again at
        // the moment the pass stops suspending, against the time this pass has really run for.
        if mode == .full, let fullModePolicy {
            let elapsed = max(0, manifestGraphCache.clock().timeIntervalSince(passWallStart))
            if let refusal = Self.fullModeRefusal(
                fullModePolicy, retention: policy, now: now.addingTimeInterval(elapsed))
            {
                report.outcome = .blockedRetentionMetadata
                report.blockedReason = .init(code: refusal.code)
                report.fullMode = refusal.detail
                return report
            }
        }

        // The streamed tail (1041). From here to the end of the pass nothing suspends — the same
        // single actor turn as before, so the snapshot argument is unchanged: no lease, no
        // publication and no other call into the store can run until the pass returns, and every
        // file the tail reads one fan-out at a time is exactly the file a whole-project listing
        // taken at this instant would have named. Streaming changes only what is held: one
        // fan-out's names at a time instead of every manifest and shard as a URL (1040's tail
        // peaked 1.33 GB on 292k manifests), path strings and `lstat` instead of `NSURL`s and
        // resource values, and each fan-out's listing freed with its own autorelease pool.
        //
        // Structure first, as the whole-project listing checked it before anything was read:
        // both roots readable, every fan-out a directory, the quarantines listed. Any failure is
        // `blockedStoreUnreadable` before a manifest is verified.
        let manifestsRoot = manifestsDir(project)
        let objectsRoot = objectsDir(project)
        let manifestsPath = manifestsRoot.path
        let objectsPath = objectsRoot.path
        guard let manifestFanouts = HydrangeaGCWarmState.fanoutNames(in: manifestsPath),
              HydrangeaGCWarmState.allDirectories(manifestFanouts, in: manifestsPath),
              let objectFanouts = HydrangeaGCWarmState.fanoutNames(in: objectsPath),
              HydrangeaGCWarmState.allDirectories(objectFanouts, in: objectsPath),
              // Two roots, so the names alone do not order them; and a quarantine is small.
              let quarantineURLs = try? (
                  garbageCollectionQuarantineFiles(in: manifestsRoot)
                      + garbageCollectionQuarantineFiles(in: objectsRoot)
              ).sorted(by: { $0.path < $1.path })
        else {
            report.outcome = .blockedStoreUnreadable
            report.blockedReason = .init(code: .storeUnreadable)
            return report
        }
        // Every listed manifest is verified (or vouched for by an unchanged stamp of an entry
        // verified earlier under this key), and the graph is made to hold exactly the listing —
        // the dictionary pass's `manifests`. A fan-out the warm phase walked and that has not
        // changed since is named from the graph, not listed (see `synchronize(fanouts:)`).
        let walkedFanouts: [String: HydrangeaGCWarmState.Walked] =
            manifestGraphCache.warmStates[project]?.key == key
            ? (manifestGraphCache.warmStates[project]?.walked ?? [:]) : [:]
        let synchronized = manifestGraphCache.graphs[
            project, default: HydrangeaManifestGraph(key: key)
        ].synchronize(
            fanouts: manifestFanouts, in: manifestsPath, project: project, key: key,
            walked: walkedFanouts)
        stats.manifestsDecoded += synchronized.decoded
        stats.manifests = synchronized.listed
        stats.tailFanoutsListed = synchronized.listedFanouts
        stats.tailFanoutsReused = synchronized.reusedFanouts
        tailStatTime += synchronized.statTime
        tailListTime += synchronized.listTime
        tailDecodeTime += synchronized.decodeTime
        if synchronized.storeUnreadable {
            report.outcome = .blockedStoreUnreadable
            report.blockedReason = .init(code: .storeUnreadable)
            return report
        }
        if let unreadable = synchronized.unreadable {
            report.outcome = .blockedUnreadableManifest
            report.blockedReason = .init(code: .unreadableManifest, manifestID: unreadable)
            return report
        }
        // A copy that shares the cache's storage: nothing below mutates the cache.
        let graph = manifestGraphCache.graphs[project] ?? HydrangeaManifestGraph(key: key)
        stats.shards = graph.shardCount
        stats.shardRefs = graph.liveRefCount
        stats.graphBytes = graph.approximateBytes
        samplePeakFootprint()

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
        // Reachability as bitsets over the graph's node indices and shard ordinals: the
        // dictionary pass's `reachedManifestIDs` / `reachedShardIDs` sets, by index.
        var reachedManifests = [Bool](repeating: false, count: graph.nodes.count)
        var reachedShards = [Bool](repeating: false, count: graph.shardCount)
        /// A walk's pending entry: a node, or a root id the graph has never heard of.
        enum Pending {
            case node(Int32)
            case unknown(String)
        }
        func pendingRoots(_ roots: [String]) -> [Pending] {
            roots.sorted(by: >).map { id in graph.presentNode(id).map(Pending.node) ?? .unknown(id) }
        }
        /// Marks one root set, returning the id whose closure this store cannot complete.
        ///
        /// A shard counts as present when it is a regular file of exactly the size its manifest
        /// declares — metadata only, never its bytes. The mark used to read and re-hash every
        /// reachable shard, so each pass re-read the project's entire object store: on a 117 GB
        /// replica that was 117 GB of physical reads an hour, per project, forever. Content is
        /// already proven where it can change: shards are content-addressed and immutable, `put`
        /// verifies before the atomic rename, and every read re-verifies and quarantines a
        /// mismatch — after which the file is gone and this mark refuses on the next pass. What
        /// a size check cannot see is same-size bit rot nobody has read yet, and GC is the wrong
        /// place to scrub for it: refusing to reclaim *unreachable* blobs does not repair it.
        ///
        /// The check is an `lstat` of `objects/<prefix>/<id>` as a plain path string (1041): the
        /// `resourceValues` it replaces built an `NSURL` and a resource cache per reachable shard
        /// (284k on 39E59D6F), none of them freed before the tail's turn ended.
        func mark(roots: [String]) -> String? {
            var pending = pendingRoots(roots)
            while let next = pending.popLast() {
                let node: Int32
                switch next {
                case .unknown(let id): return id
                case .node(let known): node = known
                }
                // A placeholder is a parent some manifest names but this store does not hold.
                guard graph.nodes[Int(node)].present else { return graph.idString(node) }
                guard !reachedManifests[Int(node)] else { continue }
                reachedManifests[Int(node)] = true
                for position in graph.refRange(node) {
                    let shard = graph.shardRefs[Int(graph.refs[position])]
                    guard !reachedShards[Int(shard.shard)] else { continue }
                    let shardID = graph.shardIDString(shard.shard)
                    guard HydrangeaGCWarmState.isRegularFile(
                              atPath: objectsPath + "/" + String(shardID.prefix(2)) + "/" + shardID,
                              byteCount: shard.byteCount)
                    else { return graph.idString(node) }
                    reachedShards[Int(shard.shard)] = true
                }
                if let parent = graph.parentNode(node) { pending.append(.node(parent)) }
            }
            return nil
        }
        /// `mark`, with its time added to the tail's mark figure (`tailMarkMs=`, 1043).
        func timedMark(roots: [String]) -> String? {
            let started = passClock.now
            defer { tailMarkTime += started.duration(to: passClock.now) }
            return mark(roots: roots)
        }
        if let incomplete = timedMark(roots: heads.values.map(\.manifestID)) {
            report.outcome = .blockedIncompleteHead
            report.blockedReason = .init(code: .incompleteHead, manifestID: incomplete)
            return report
        }
        if let incomplete = timedMark(roots: retentionLedger?.markedRootManifestIDs ?? []) {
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
        var preRetirementManifests: [Bool] = []
        var preRetirementShards: [Bool] = []
        if mode == .full, let fullModePolicy {
            preRetirementManifests = reachedManifests
            preRetirementShards = reachedShards
            let plan = Self.structuralRetirementPlan(
                ledger: retentionLedger, heads: heads, graph: graph, policy: fullModePolicy)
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
                reachedManifests = [Bool](repeating: false, count: graph.nodes.count)
                reachedShards = [Bool](repeating: false, count: graph.shardCount)
                // The post-transaction roots are a strict subset of the head + ledger roots whose
                // complete closures were verified above, so re-verification cannot discover a new
                // gap. Rebuild only the reachability sets used to select candidates.
                func remarkPreviouslyVerified(_ roots: [String]) {
                    var pending: [Int32?] = roots.map { graph.presentNode($0) }
                    // As before, a root or parent this store does not hold ends the walk.
                    while let next = pending.popLast(), let node = next,
                          graph.nodes[Int(node)].present
                    {
                        guard !reachedManifests[Int(node)] else { continue }
                        reachedManifests[Int(node)] = true
                        for position in graph.refRange(node) {
                            reachedShards[Int(graph.shardRefs[Int(graph.refs[position])].shard)] = true
                        }
                        if let parent = graph.parentNode(node) { pending.append(parent) }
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
            /// The graph node of a manifest candidate.
            var node: Int32?
        }
        /// When the first blob this pass found unreachable but too young comes of age: the
        /// unchanged mark expires then, because the same listing answers differently after it.
        /// `agedCandidate` is pure — it captures no mutable state — and the loops below fold the
        /// `tooYoung` dates into a plain local, because a mutable capture shared by several
        /// closures trips Darwin's region isolation.
        enum Aged {
            case candidate(Candidate)
            case tooYoung(comesOfAge: Date)
            case unreadable
        }
        func agedCandidate(_ url: URL, cutoff: Date) -> Aged {
            // One `lstat` (1043), as the lane capture's walk reads a type: `attributesOfItem`
            // also lists and reads every extended attribute of the file, and a CPU sample of
            // 1042's pass had 1,372 of 1,380 samples here, 316 of them in `listxattr`/`getxattr`.
            // The mtime and the size are all this needs; a failed `lstat` is `.unreadable`, as a
            // throwing `attributesOfItem` was.
            guard let facts = HydrangeaGCWarmState.lstatFacts(atPath: url.path)
            else { return .unreadable }
            guard facts.modified < cutoff else {
                return .tooYoung(
                    comesOfAge: facts.modified.addingTimeInterval(now.timeIntervalSince(cutoff)))
            }
            return .candidate(Candidate(url: url, id: url.lastPathComponent, bytes: facts.size))
        }
        var earliestComingOfAge: Date?

        // The sweep (1043): choosing the candidates and removing them, to the end of the pass.
        sweepStart = passClock.now
        let sweepCutoff = now.addingTimeInterval(-policy.sweepMinAge)
        // Every listed manifest is a held node and every held node was listed: the graph was
        // synchronized with the fan-outs, and each node knows the one it was found in. The
        // unreached ones, in listing order (fan-out, then name; a second file for the same id
        // in a later fan-out is its own candidate, as the listing named it twice).
        var unreached: [(fanout: UInt16, id: String, node: Int32)] = []
        for index in graph.nodes.indices
        where graph.nodes[index].present && !reachedManifests[index]
            && graph.nodes[index].listedIn != .max
        {
            unreached.append((graph.nodes[index].listedIn, graph.idString(Int32(index)), Int32(index)))
        }
        for duplicate in synchronized.duplicates {
            guard let node = graph.presentNode(duplicate.id), !reachedManifests[Int(node)]
            else { continue }
            unreached.append((duplicate.fanout, duplicate.id, node))
        }
        unreached.sort { ($0.fanout, $0.id) < ($1.fanout, $1.id) }
        var manifestCandidates: [Candidate] = []
        for entry in unreached {
            let fanoutName = manifestFanouts[Int(entry.fanout)]
            let aged = HydrangeaGCWarmState.autoreleasing {
                agedCandidate(
                    manifestsRoot.appendingPathComponent(fanoutName, isDirectory: true)
                        .appendingPathComponent(entry.id),
                    cutoff: sweepCutoff)
            }
            let node = entry.node
            switch aged {
            case .candidate(var candidate):
                candidate.node = node
                manifestCandidates.append(candidate)
            case .tooYoung(let comesOfAge):
                earliestComingOfAge = min(earliestComingOfAge ?? comesOfAge, comesOfAge)
            case .unreadable:
                break
            }
        }
        var candidateManifests = [Bool](repeating: false, count: graph.nodes.count)
        for candidate in manifestCandidates {
            if let node = candidate.node { candidateManifests[Int(node)] = true }
        }

        // A manifest that remains after this pass must retain every shard it references. This
        // includes young orphans and, below, any eligible orphan whose deletion fails.
        var protectedShards = reachedShards
        func protectShards(of node: Int32, in protected: inout [Bool]) {
            for position in graph.refRange(node) {
                protected[Int(graph.shardRefs[Int(graph.refs[position])].shard)] = true
            }
        }
        for index in graph.nodes.indices
        where graph.nodes[index].present && !candidateManifests[index] {
            protectShards(of: Int32(index), in: &protectedShards)
        }
        func isProtectedShard(_ id: String, in protected: [Bool]) -> Bool {
            if let ordinal = graph.shardOrdinal(id) {
                return protected[Int(ordinal)]
            }
            return false
        }

        report.manifestFilesEligible = manifestCandidates.count
        report.manifestBytesEligible = manifestCandidates.reduce(0) { $0 + $1.bytes }

        // What full mode released that orphan mode could not: the candidates that *were* reachable
        // before this pass retired their roots. The rest of the eligible set is the same
        // unreachable-past-the-age-floor content `orphanOnly` would have found.
        if fullModeDetail != nil {
            let released = manifestCandidates.filter { candidate in
                candidate.node.map { preRetirementManifests[Int($0)] } ?? false
            }
            fullModeDetail?.fullManifestFilesEligible = released.count
            fullModeDetail?.fullManifestBytesEligible = released.reduce(0) { $0 + $1.bytes }
        }

        // The objects fan-outs, streamed (1041): one fan-out's names at a time, in the listing's
        // order (fan-out, then name), and only an unprotected shard costs a URL and an
        // attributes read. Still before any deletion, so a fan-out that cannot be listed here
        // stops the pass with nothing removed.
        var shardCandidates: [Candidate] = []
        var shardScanFailed = false
        for fanoutName in objectFanouts {
            let listStart = passClock.now
            let listedNames = HydrangeaGCWarmState.blobNames(
                inFanout: objectsPath + "/" + fanoutName)
            let listElapsed = listStart.duration(to: passClock.now)
            tailListTime += listElapsed
            sweepListTime += listElapsed
            guard var names = listedNames else {
                shardScanFailed = true
                break
            }
            names.sort()
            for name in names where !isProtectedShard(name, in: protectedShards) {
                let aged = HydrangeaGCWarmState.autoreleasing {
                    agedCandidate(
                        objectsRoot.appendingPathComponent(fanoutName, isDirectory: true)
                            .appendingPathComponent(name),
                        cutoff: sweepCutoff)
                }
                switch aged {
                case .candidate(let candidate):
                    shardCandidates.append(candidate)
                case .tooYoung(let comesOfAge):
                    earliestComingOfAge = min(earliestComingOfAge ?? comesOfAge, comesOfAge)
                case .unreadable:
                    break
                }
            }
        }
        samplePeakFootprint()
        if shardScanFailed {
            report.outcome = .blockedStoreUnreadable
            report.blockedReason = .init(code: .storeUnreadable)
            report.manifestFilesEligible = 0
            report.manifestBytesEligible = 0
            report.fullMode = fullModeDetail
            return report
        }
        let quarantineCutoff = now.addingTimeInterval(-policy.quarantineMinAge)
        var quarantineCandidates: [Candidate] = []
        for url in quarantineURLs {
            switch agedCandidate(url, cutoff: quarantineCutoff) {
            case .candidate(let candidate):
                quarantineCandidates.append(candidate)
            case .tooYoung(let comesOfAge):
                earliestComingOfAge = min(earliestComingOfAge ?? comesOfAge, comesOfAge)
            case .unreadable:
                break
            }
        }
        let comingOfAgeAt = earliestComingOfAge

        /// Leaves the unchanged mark for the next pass — only when this one found nothing to do:
        /// nothing eligible, nothing removed, no failed deletion, and the fingerprint taken
        /// before the warm phase was recorded far enough from any change to be trusted. A pass
        /// that freed or could not free anything records none, so the next one runs in full.
        func recordUnchangedMark(validUntil: Date?) {
            guard let capture = unchangedCapture, capture.settled,
                  report.manifestFilesEligible + report.shardFilesEligible
                      + report.quarantineFilesEligible == 0,
                  report.manifestFilesRemoved + report.shardFilesRemoved
                      + report.quarantineFilesRemoved == 0,
                  report.deletionFailures == 0
            else { return }
            manifestGraphCache.unchangedMarks[project] = HydrangeaGCUnchangedMark(
                fingerprint: capture.fingerprint, validUntil: validUntil,
                manifests: stats.manifests, shards: stats.shards, shardRefs: stats.shardRefs,
                graphBytes: stats.graphBytes)
        }

        if mode == .reportOnly {
            report.shardFilesEligible = shardCandidates.count
            report.shardBytesEligible = shardCandidates.reduce(0) { $0 + $1.bytes }
            report.quarantineFilesEligible = quarantineCandidates.count
            report.quarantineBytesEligible = quarantineCandidates.reduce(0) { $0 + $1.bytes }
            recordUnchangedMark(validUntil: comingOfAgeAt)
            return report
        }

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
                try accountedRemove(candidate.url)
                report.manifestFilesRemoved += 1
                report.manifestBytesRemoved += candidate.bytes
            } catch {
                recordFailure(candidate, kind: .manifest, error)
                if let node = candidate.node { protectShards(of: node, in: &protectedShards) }
            }
        }

        let actionableShardCandidates = shardCandidates.filter {
            !isProtectedShard($0.id, in: protectedShards)
        }
        report.shardFilesEligible = actionableShardCandidates.count
        report.shardBytesEligible = actionableShardCandidates.reduce(0) { $0 + $1.bytes }
        if fullModeDetail != nil {
            let released = actionableShardCandidates.filter { candidate in
                graph.shardOrdinal(candidate.id).map { preRetirementShards[Int($0)] } ?? false
            }
            fullModeDetail?.fullShardFilesEligible = released.count
            fullModeDetail?.fullShardBytesEligible = released.reduce(0) { $0 + $1.bytes }
        }
        for candidate in actionableShardCandidates {
            do {
                try accountedRemove(candidate.url)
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
                try accountedRemove(candidate.url)
                report.quarantineFilesRemoved += 1
                report.quarantineBytesRemoved += candidate.bytes
            } catch {
                recordFailure(candidate, kind: .quarantine, error)
            }
        }
        report.fullMode = fullModeDetail
        recordUnchangedMark(validUntil: comingOfAgeAt)
        return report
    }

    /// What `unchangedFingerprint` read: the canonical rendering, and whether every timestamp in
    /// it is old enough (against `manifestGraphCache.unchangedSettleSeconds`) to be trusted to
    /// show a later change.
    private struct UnchangedCapture {
        var fingerprint: String
        var settled: Bool
    }

    /// Everything a non-`.full` pass reads, as one comparable string, in a few hundred `stat`s and
    /// two short directory listings (the fan-out roots hold at most 256 prefixes plus
    /// `quarantine`), never a listing of the manifests themselves:
    /// - the mode and both age floors (a report-only mark must not skip a deleting pass);
    /// - the key (a re-keyed project could read differently);
    /// - `heads.json` and `retention-roots.json`: the same file identity the strict-heads memo
    ///   trusts (device, inode, size, mtime — every write is a rename onto the path);
    /// - for `manifests/` and `objects/`: the root and every child directory — the fan-outs and
    ///   their `quarantine` — by name, inode, size and mtime to the nanosecond. A directory's
    ///   mtime moves whenever an entry is created, removed or renamed in it, which is the only
    ///   way a manifest or shard is added or removed (both are written by rename and immutable
    ///   after), on APFS and on ext4 alike. A change inside the timestamp granularity of the last
    ///   look cannot be ruled out, so `settled` is false when anything read was modified within
    ///   `unchangedSettleSeconds` of now; such a pass records no mark.
    /// nil when anything cannot be read: an unreadable store is never called unchanged.
    private func unchangedFingerprint(
        project: UUID, key: HydrangeaCrypto.ProjectKey, mode: HydrangeaGCMode,
        policy: HydrangeaRetention
    ) -> UnchangedCapture? {
        let startedAt = manifestGraphCache.clock()
        var newest = Date.distantPast
        func bits(_ date: Date) -> UInt64 { date.timeIntervalSinceReferenceDate.bitPattern }
        func render(_ fingerprint: FileFingerprint?) -> String? {
            switch fingerprint {
            case nil: return nil
            case .absent?: return "absent"
            case .file(let device, let inode, let size, let modified)?:
                newest = max(newest, modified)
                return "\(device):\(inode):\(size):\(bits(modified))"
            }
        }
        guard let heads = render(fileFingerprint(headsURL(project))),
              let ledger = render(fileFingerprint(retentionLedgerURL(project)))
        else { return nil }

        func stamp(_ url: URL) -> String? {
            // One `lstat` (1043): `attributesOfItem` also reads the extended attributes.
            guard let facts = HydrangeaGCWarmState.lstatFacts(atPath: url.path) else { return nil }
            newest = max(newest, facts.modified)
            return "\(facts.inode):\(facts.size):\(bits(facts.modified))"
        }
        /// nil when the root exists but cannot be read; "absent" when it does not exist.
        func tree(_ root: URL) -> String? {
            guard FileManager.default.fileExists(atPath: root.path) else { return "absent" }
            guard let rootStamp = stamp(root),
                  let children = try? FileManager.default.contentsOfDirectory(
                      at: root, includingPropertiesForKeys: nil, options: [])
            else { return nil }
            var rendered = ["." + rootStamp]
            rendered.reserveCapacity(children.count + 1)
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let childStamp = stamp(child) else { return nil }
                rendered.append(child.lastPathComponent + ":" + childStamp)
            }
            return rendered.joined(separator: ",")
        }
        guard let manifests = tree(manifestsDir(project)),
              let objects = tree(objectsDir(project))
        else { return nil }

        let fingerprint = [
            "v1", mode.rawValue, "\(policy.sweepMinAge.bitPattern)",
            "\(policy.quarantineMinAge.bitPattern)", HydrangeaCrypto.blobID(key.bytes),
            "heads=" + heads, "ledger=" + ledger, "manifests=" + manifests, "objects=" + objects,
        ].joined(separator: "|")
        let settled = startedAt.timeIntervalSince(newest) >= manifestGraphCache.unchangedSettleSeconds
        return UnchangedCapture(fingerprint: fingerprint, settled: settled)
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
        var heads: [HydrangeaStoredHeadKey: HydrangeaHead]?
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
        heads: [HydrangeaStoredHeadKey: HydrangeaHead],
        graph: HydrangeaManifestGraph,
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
        for page in ledger.streams {
            var stream = page
            let storedKey = page.storedHeadKey
            let head = heads[storedKey]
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
            let manifestOwner = graph.presentNode(head.manifestID).flatMap(graph.ownerDeviceID)
            let ownsLane: Bool
            if HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey) {
                ownsLane = storedKey.writerDeviceID != nil
                    && head.ownerDeviceID == storedKey.writerDeviceID
                    && manifestOwner == storedKey.writerDeviceID
                    && storedKey.writerDeviceID == policy.localDeviceID
            } else {
                ownsLane = manifestOwner == policy.localDeviceID
            }
            guard ownsLane else {
                plan.permanentRoots += live.count - inherentlyPermanent
                continue
            }
            // Archived and unknown sessions' reachable chains are never collected. The lifecycle
            // comes from the policy's complete batch — it is never inferred from what happens to
            // be live locally, because absence from a live-only view is not evidence of archival.
            let lifecycle = policy.lifecycle(of: storedKey)
            guard lifecycle == .active || lifecycle == .projectRootSnapshot else {
                sawInactiveLifecycle = true
                plan.permanentRoots += live.count - inherentlyPermanent
                continue
            }
            let k = lifecycle == .projectRootSnapshot
                ? HydrangeaRetention.defaultSnapshotManifestsPerChain
                : policy.snapshotManifestsPerChain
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
                from: head.manifestID, graph: graph, cap: k,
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
                        graph: graph,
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
                updatedHeads[storedKey] = HydrangeaHead(
                    key: head.key, manifestID: head.manifestID,
                    ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                    keyMissing: head.keyMissing,
                    retention: HydrangeaHeadRetention(
                        v: recognised.v, retainedRestoreRoots: advertised),
                    ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)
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
        graph: HydrangeaManifestGraph,
        cap: Int,
        visitedManifestIDs: inout Set<String>
    ) -> Int {
        var cursor: String? = headID
        var count = 0
        var walkedManifestIDs = Set<String>()
        while let id = cursor, count < cap {
            guard let node = graph.presentNode(id) else { return count }
            guard walkedManifestIDs.insert(id).inserted else { return count }
            if visitedManifestIDs.insert(id).inserted { count += 1 }
            cursor = graph.parentID(node)
        }
        return count
    }

    // MARK: - Usage (spec §12 — what the Hydrangea Viewer reports)

    /// How long a measured usage account is trusted before the project is walked again. The
    /// account is exact for every mutation this actor makes, so this only bounds how long an edit
    /// made *behind* the store's back (or a temp file a failed cleanup left) can go unseen.
    ///
    /// It is deliberately hours, not seconds. A walk costs one metadata read per file, and a
    /// replica store holds hundreds of thousands of blobs: re-walking on a seconds cadence read
    /// terabytes of filesystem metadata a day off a mostly idle disk.
    static let usageReconcileInterval: TimeInterval = 6 * 60 * 60

    /// How long a failed strict measurement is reported as failed before it is attempted again.
    static let usageMeasurementRetryInterval: TimeInterval = 5 * 60

    /// Blob counts + bytes on disk for one project. Never a decrypt: this needs no project key,
    /// so a keyless mirror can still report honestly what it is holding.
    ///
    /// Served from the project's usage account, which is measured once and then moved by exactly
    /// what each store mutation changed on disk — so polling it costs nothing, and the figures
    /// match a fresh walk. A project whose strict walk fails reports a lenient tally instead.
    public func usage(project: UUID, now: Date = Date()) -> HydrangeaStoreUsage {
        do {
            let account = try accountedUsage(project, now: now)
            return HydrangeaStoreUsage(
                shardCount: account.shardCount,
                manifestCount: account.manifestCount,
                quarantinedCount: account.quarantinedCount,
                bytes: account.blobBytes)
        } catch {
            return usageMeasurementFailures[project]?.fallback ?? HydrangeaStoreUsage()
        }
    }

    /// Lenient count/size of a fan-out directory, splitting `quarantine/` out from the live
    /// blobs — quarantined bytes are still on disk, but this holder has stopped claiming them
    /// (§7.2), so they must not inflate the "held" counts. Only the fallback for a project whose
    /// strict walk fails; the classification matches ``HydrangeaUsageAccount/Kind``.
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

    /// Strict counterpart to ``knownProjects()``. The store root and every UUID-named entry must
    /// be readable directories; an inventory failure is never reported as an empty store.
    public func strictKnownProjects() throws -> [UUID] {
        let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey])
        guard rootValues.isDirectory == true else {
            throw HydrangeaStoreError.io("store root is not a directory: \(root.path)")
        }
        let entries = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        var projects: [UUID] = []
        for entry in entries {
            guard let project = UUID(uuidString: entry.lastPathComponent) else { continue }
            let values = try entry.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                throw HydrangeaStoreError.io("project inventory entry is not a directory: \(entry.path)")
            }
            projects.append(project)
        }
        return projects.sorted { $0.uuidString < $1.uuidString }
    }

    /// Logical bytes for every regular file below every project directory. This includes
    /// quarantine and all per-project bookkeeping, and fails closed on an incomplete walk.
    ///
    /// The project inventory is listed fresh on every call; each project's bytes come from its
    /// usage account (see ``usage(project:now:)``), so a call costs one directory listing rather
    /// than a walk of every file the store holds.
    ///
    /// In deferred mode (``setUsageMeasurementDeferred(_:)``) a project with no trustworthy
    /// account is not walked here: the call throws ``HydrangeaUsageNotYetMeasured`` (after asking
    /// every other project too) until the paced walk lands. That is the honest unknown a failed
    /// measure already is — never zero.
    public func strictTotalUsage(now: Date = Date()) throws -> HydrangeaStoreTotalUsage {
        let reading = try strictUsageReading(now: now)
        if let first = reading.unmeasured.first { throw HydrangeaUsageNotYetMeasured(project: first) }
        return reading.measured
    }

    /// The partial answer behind ``strictTotalUsage(now:)``: every project whose usage is known,
    /// and — apart from them, never folded into them as zero — the projects whose strict walk is
    /// still deferred. Only a caller that can say which of the unmeasured projects matter to its
    /// decision may act on this (the service's budget does: see
    /// ``HydrangeaService/currentUsage()``); every other reader keeps ``strictTotalUsage(now:)``,
    /// which throws for any unmeasured project. A failed inventory or an overflow still throws.
    ///
    /// There is deliberately no lower bound for an unmeasured project: the figure of a declined
    /// file (``usageFileCountHints``) is a file count for ordering, not a byte count, and the
    /// project may have shrunk or grown since it was written.
    public func strictUsageReading(now: Date = Date()) throws -> HydrangeaStoreUsageReading {
        let projects = try strictKnownProjects()
        let present = Set(projects)
        usageAccounts = usageAccounts.filter { present.contains($0.key) }
        usageMeasurementFailures = usageMeasurementFailures.filter { present.contains($0.key) }
        var bytesByProject: [UUID: UInt64] = [:]
        var bytesTotal: UInt64 = 0
        // A project whose walk is deferred makes the total unknown, but the rest are still
        // asked (so each restores, or schedules its own walk, now rather than one query apart).
        var unmeasured: [UUID] = []
        for project in projects {
            let bytes: UInt64
            do {
                bytes = try accountedUsage(project, now: now).totalBytes
            } catch is HydrangeaUsageNotYetMeasured {
                unmeasured.append(project)
                continue
            }
            bytesByProject[project] = bytes
            let sum = bytesTotal.addingReportingOverflow(bytes)
            guard !sum.overflow else {
                throw HydrangeaStoreError.io("project usage exceeds UInt64")
            }
            bytesTotal = sum.partialValue
        }
        return HydrangeaStoreUsageReading(
            measured: HydrangeaStoreTotalUsage(bytesTotal: bytesTotal, bytesByProject: bytesByProject),
            unmeasured: unmeasured, projectCount: projects.count)
    }

    /// Digest of the strict durable head set, independent of JSON object or stream ordering.
    /// Gated on a pending eviction exactly as ``strictHeads(projectUUID:)`` is: while heads are
    /// retracted the store serves none, and the digest must describe the same head set the rest of
    /// the API answers with.
    public func headsDigest(project: UUID) throws -> String {
        guard pendingEvictions[project] == nil else { return try canonicalWriterHeadsDigest([:]) }
        return try canonicalWriterHeadsDigest(loadHeadsStrict(project))
    }

    public func writerHeadsDigest(
        of heads: [HydrangeaStoredHeadKey: HydrangeaHead]
    ) throws -> String {
        try canonicalWriterHeadsDigest(heads)
    }

    /// The canonical digest of an arbitrary head map, so callers that already hold a head set do
    /// not have to reimplement the store's own tuple ordering and encoding to compare against
    /// ``headsDigest(project:)`` or to pass ``prepareEviction(project:expectedHeadsDigest:)``.
    public func headsDigest(of heads: [HydrangeaStreamKey: HydrangeaHead]) throws -> String {
        try canonicalLegacyHeadsDigest(heads)
    }

    /// Strict durable head-map access for destructive policy decisions. Unlike
    /// ``heads(projectUUID:)``, this never consults or populates the convenience cache and
    /// propagates every decode/read error.
    public func strictHeads(projectUUID: UUID) throws -> [HydrangeaStreamKey: HydrangeaHead] {
        guard pendingEvictions[projectUUID] == nil else { return [:] }
        return legacyProjection(try loadHeadsStrict(projectUUID))
    }

    public func strictWriterHeads(
        projectUUID: UUID
    ) throws -> [HydrangeaStoredHeadKey: HydrangeaHead] {
        guard pendingEvictions[projectUUID] == nil else { return [:] }
        return try loadHeadsStrict(projectUUID)
    }

    public func reserve(
        bytes: UInt64, capBytes: UInt64?, countedBytes: UInt64
    ) -> HydrangeaCapacityAdmission {
        let reservation = HydrangeaBudgetReservation(id: UUID(), bytes: bytes)
        if bytes == 0 || capBytes == nil {
            budgetReservations[reservation.id] = bytes
            return .admitted(reservation)
        }
        let cap = capBytes!
        let outstanding = outstandingReservedBytes()
        let countedAndReserved = countedBytes.addingReportingOverflow(outstanding)
        let committed = countedAndReserved.overflow ? UInt64.max : countedAndReserved.partialValue
        let available = cap > committed ? cap - committed : 0
        guard bytes <= available else {
            return .deferredDiskCap(requiredBytes: bytes, availableBytes: available)
        }
        budgetReservations[reservation.id] = bytes
        return .admitted(reservation)
    }

    public func release(_ reservation: HydrangeaBudgetReservation) {
        budgetReservations[reservation.id] = nil
    }

    public func commit(_ reservation: HydrangeaBudgetReservation) {
        budgetReservations[reservation.id] = nil
    }

    public func outstandingReservedBytes() -> UInt64 {
        budgetReservations.values.reduce(0) { total, bytes in
            let sum = total.addingReportingOverflow(bytes)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
    }

    public func holdingLedger(project: UUID) -> HydrangeaHoldingLedgerState {
        do {
            guard let ledger = try loadHoldingLedgerStrict(project) else { return .absent }
            return .present(ledger)
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    public func writeHoldingLedger(_ ledger: HydrangeaHoldingLedger) throws {
        let validated = try ledger.validated()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try accountedWriteHeads(
            try encoder.encode(validated), to: holdingLedgerURL(validated.projectUUID))
    }

    public func evictionHistory() -> HydrangeaEvictionHistoryState {
        do {
            guard let history = try loadEvictionHistoryStrict() else { return .absent }
            return .present(history)
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    public func locallyEvictedProjects() -> Set<UUID>? {
        let state = evictionHistory()
        guard case .present(let history) = state else {
            if case .absent = state { return [] }
            return nil
        }
        return Set(history.records.compactMap { record in
            record.state == .completed && record.backfilledAt == nil
                ? record.projectUUID : nil
        })
    }

    public func markBackfilled(project: UUID, at: Date) throws {
        guard var history = try loadEvictionHistoryStrict() else {
            throw HydrangeaStoreError.io("no eviction history for \(project.uuidString)")
        }
        let candidates = history.records.indices.filter {
            history.records[$0].projectUUID == project && history.records[$0].state == .completed
        }
        guard let newest = candidates.max(by: {
            let lhs = history.records[$0]
            let rhs = history.records[$1]
            return (lhs.completedAt ?? lhs.preparedAt) < (rhs.completedAt ?? rhs.preparedAt)
        }) else {
            throw HydrangeaStoreError.io("no completed eviction for \(project.uuidString)")
        }
        history.records[newest].backfilledAt = at
        try persistEvictionHistory(history)
    }

    /// Refuse a write while a journaled eviction is pending for the project. Reads already answer
    /// empty behind the same gate; a write that slipped through would either be destroyed by the
    /// commit without the writer ever learning, or survive a cancel as content the restored heads
    /// do not describe.
    private func refuseWhileEvicting(_ projectUUID: UUID) throws {
        guard pendingEvictions[projectUUID] != nil else { return }
        throw HydrangeaStoreError.evictionPending(projectUUID)
    }

    /// Begin a journaled whole-project eviction. Heads are retracted only after the prepared
    /// record is durable. A lease acquired afterward observes an empty project, and commit will
    /// refuse to remove the directory until that lease ends.
    public func prepareEviction(
        project: UUID, expectedHeadsDigest: String
    ) -> HydrangeaEvictionPreparation {
        guard projectActivityCounts[project, default: 0] == 0,
              pendingEvictions[project] == nil
        else { return .busy }
        do {
            guard try projectDirectoryExists(project) else { return .missing }
            var currentHeads = try loadHeadsStrict(project)
            guard try canonicalWriterHeadsDigest(currentHeads) == expectedHeadsDigest else {
                return .changed
            }
            let savedHeadsData: Data
            do {
                let data = try Data(contentsOf: headsURL(project))
                let rereadHeads = try decodeHeads(data, project: project)
                guard try canonicalWriterHeadsDigest(rereadHeads) == expectedHeadsDigest else {
                    return .changed
                }
                currentHeads = rereadHeads
                savedHeadsData = data
            } catch {
                guard isMissingFileError(error), currentHeads.isEmpty else { throw error }
                savedHeadsData = try encodedHeads([:])
            }
            if case .unreadable(let message) = holdingLedger(project: project) {
                return .unreadable(message)
            }
            let bytesBefore = try accountedUsage(project, now: Date()).totalBytes
            var history = try loadEvictionHistoryStrict()
                ?? HydrangeaEvictionHistory(v: HydrangeaEvictionHistory.version, records: [])
            let token = UUID()
            history.records.append(HydrangeaEvictionRecord(
                id: token, projectUUID: project, preparedAt: Date(), completedAt: nil,
                bytesBefore: bytesBefore, bytesFreed: nil, state: .prepared,
                backfilledAt: nil))
            try persistEvictionHistory(history)
            pendingEvictions[project] = token
            noteContentRemoved(project)
            do {
                try accountedWriteHeads(savedHeadsData, to: evictingHeadsURL(project))
                try persistHeads([:], projectUUID: project)
            } catch {
                headsCache[project] = nil
                return .unreadable(String(describing: error))
            }
            headsCache[project] = nil
            return .prepared(HydrangeaPreparedProjectEviction(
                token: token, projectUUID: project,
                headsDigest: expectedHeadsDigest, bytesBefore: bytesBefore))
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    public func commitEviction(
        _ prepared: HydrangeaPreparedProjectEviction
    ) throws -> HydrangeaProjectEvictionResult {
        guard pendingEvictions[prepared.projectUUID] == prepared.token else {
            throw HydrangeaStoreError.invalidEvictionPreparation(prepared.projectUUID)
        }
        guard projectActivityCounts[prepared.projectUUID, default: 0] == 0 else {
            throw HydrangeaStoreError.projectBusy(prepared.projectUUID)
        }
        guard var history = try loadEvictionHistoryStrict(),
              let index = history.records.firstIndex(where: {
                  $0.id == prepared.token && $0.projectUUID == prepared.projectUUID
                      && $0.state == .prepared && $0.bytesBefore == prepared.bytesBefore
              })
        else {
            throw HydrangeaStoreError.invalidEvictionPreparation(prepared.projectUUID)
        }

        let dir = projectDir(prepared.projectUUID)
        if try projectDirectoryExists(prepared.projectUUID) {
            // Synchronous actor-isolated check + removal: no lease can be admitted between them.
            // Forgotten first, so a removal that fails halfway is re-measured, not trusted.
            forgetUsage(prepared.projectUUID)
            try removeItem(dir)
        }
        headsCache[prepared.projectUUID] = nil
        retentionLedgerCache[prepared.projectUUID] = nil
        dropManifestGraph(project: prepared.projectUUID)
        forgetUsage(prepared.projectUUID)

        history.records[index].state = .completed
        history.records[index].completedAt = Date()
        history.records[index].bytesFreed = prepared.bytesBefore
        try persistEvictionHistory(history)
        pendingEvictions[prepared.projectUUID] = nil
        return HydrangeaProjectEvictionResult(
            projectUUID: prepared.projectUUID, bytesFreed: prepared.bytesBefore)
    }

    /// Cancel a preparation this process is still holding.
    ///
    /// Live cancellation is not crash recovery and must not be audited like it. The store is one
    /// actor and `prepareEviction` touches no manifest and no shard, so between the preparation and
    /// this call nothing in this process can have removed the bytes the parked heads name. The
    /// audit exists for the *other* case — a crash during `commitEviction`, where a partially
    /// removed directory really can outlive the sidecar. Running it here destroyed key-less
    /// mirrors: a project whose key this device does not hold fails the audit by construction, so
    /// an eviction that was merely *unconfirmed* finalized as evicted although nothing was deleted.
    ///
    /// The parked bytes are therefore restored exactly, byte for byte. Only a sidecar that is
    /// missing outright — which means something outside this store removed it — falls back to the
    /// audited path, because then there is nothing to restore exactly *from*.
    public func cancelEviction(_ prepared: HydrangeaPreparedProjectEviction) throws {
        guard pendingEvictions[prepared.projectUUID] == prepared.token else {
            throw HydrangeaStoreError.invalidEvictionPreparation(prepared.projectUUID)
        }
        guard var history = try loadEvictionHistoryStrict(),
              let index = history.records.firstIndex(where: {
                  $0.id == prepared.token && $0.projectUUID == prepared.projectUUID
                      && $0.state == .prepared
              })
        else {
            throw HydrangeaStoreError.invalidEvictionPreparation(prepared.projectUUID)
        }
        let project = prepared.projectUUID
        let saved = evictingHeadsURL(project)
        guard let parked = try loadOptionalDataStrict(from: saved) else {
            switch try restoreOrFinalize(record: history.records[index], history: &history) {
            case .restored:
                return
            case .finalized(let reason):
                throw HydrangeaStoreError.evictionRestoreUnsafe(project: project, reason: reason)
            }
        }
        try accountedWriteHeads(parked, to: headsURL(project))
        history.records.remove(at: index)
        try persistEvictionHistory(history)
        pendingEvictions[project] = nil
        headsCache[project] = nil
        // Ordering is load-bearing: the prepared record is gone before the sidecar is. A crash
        // between the two leaves a sidecar with no record, which recovery sweeps as stale residue.
        // The reverse order left a record with no sidecar, and the next recovery read that as
        // "prepare crashed before parking the heads" and finalized an intact project.
        if FileManager.default.fileExists(atPath: saved.path) {
            try accounted(saved) { try FileManager.default.removeItem(at: saved) }
        }
    }

    /// Resolve every prepared record left behind by a crash. Each record is resolved on its own:
    /// one that cannot be resolved keeps its serving gate on and is reported, and the loop moves to
    /// the next rather than abandoning the store to a half-recovered state.
    public func recoverPendingEvictions() throws -> HydrangeaEvictionRecoveryReport {
        var report = HydrangeaEvictionRecoveryReport()
        if var history = try loadEvictionHistoryStrict() {
            let preparedRecords = history.records.filter { $0.state == .prepared }
            for record in preparedRecords {
                pendingEvictions[record.projectUUID] = record.id
            }
            for record in preparedRecords {
                do {
                    guard let index = history.records.firstIndex(where: { $0.id == record.id })
                    else { continue }
                    if try projectDirectoryExists(record.projectUUID) {
                        switch try restoreOrFinalize(
                            record: history.records[index], history: &history)
                        {
                        case .restored: report.restored.append(record.projectUUID)
                        case .finalized: report.finalized.append(record.projectUUID)
                        }
                    } else {
                        history.records[index].state = .completed
                        history.records[index].completedAt = Date()
                        history.records[index].bytesFreed = record.bytesBefore
                        try persistEvictionHistory(history)
                        pendingEvictions[record.projectUUID] = nil
                        headsCache[record.projectUUID] = nil
                        retentionLedgerCache[record.projectUUID] = nil
                        forgetUsage(record.projectUUID)
                        report.finalized.append(record.projectUUID)
                    }
                } catch {
                    // The gate stays on for this project: nothing proved its heads are serveable.
                    report.unresolved.append(.init(
                        projectUUID: record.projectUUID, message: String(describing: error)))
                    history = (try? loadEvictionHistoryStrict()) ?? history
                }
            }
        }
        sweepStaleEvictionSidecars()
        return report
    }

    /// A `heads.evicting.json` with no prepared record behind it is residue, not a pending
    /// eviction: it is what a cancellation that crashed after removing its record and before
    /// removing the file leaves on disk. The heads it parked are already back in `heads.json`, so
    /// the file describes nothing. Sweeping it keeps the sidecar's presence meaningful — every one
    /// that survives recovery belongs to a record that is still prepared.
    ///
    /// Best-effort by construction: an unreadable project list or an undeletable file must not
    /// fail a recovery whose real work already succeeded.
    private func sweepStaleEvictionSidecars() {
        for project in (try? strictKnownProjects()) ?? [] where pendingEvictions[project] == nil {
            let saved = evictingHeadsURL(project)
            guard FileManager.default.fileExists(atPath: saved.path) else { continue }
            accounted(saved) { try? FileManager.default.removeItem(at: saved) }
        }
    }

    private enum EvictionRestoreOutcome {
        case restored
        case finalized(String)
    }

    /// Restore or finalize one prepared record whose project directory is still on disk. This is
    /// the **crash-recovery** path; a live cancel restores exactly and does not come through here
    /// (see ``cancelEviction``).
    ///
    /// The saved heads are audited before they are restored: every head's manifest must be present
    /// and verify, decode for this project, and hold all of its shards. `commitEviction` removes
    /// the directory in one `removeItem`, but a partial removal can leave the directory standing
    /// with blobs already gone while `heads.evicting.json` survives — restoring such a head would
    /// republish a durable claim this store cannot serve.
    ///
    /// When the audit fails, or the sidecar is missing entirely (prepare crashed before writing it,
    /// or something removed it), the record is finalized as `.completed` with empty heads instead:
    /// the project then reads as locally evicted, the producer's capture gate applies, and back-fill
    /// refills it from the mesh. That is the only outcome that is honest about what is on disk.
    private func restoreOrFinalize(
        record: HydrangeaEvictionRecord,
        history: inout HydrangeaEvictionHistory
    ) throws -> EvictionRestoreOutcome {
        let project = record.projectUUID
        guard let index = history.records.firstIndex(where: { $0.id == record.id }) else {
            throw HydrangeaStoreError.invalidEvictionPreparation(project)
        }
        let saved = evictingHeadsURL(project)
        var restorable: Data?
        var unsafeReason = "eviction heads sidecar is missing"
        if let data = try loadOptionalDataStrict(from: saved) {
            let heads = try decodeHeads(data, project: project)
            if savedHeadsAreServeable(heads, project: project) {
                restorable = data
            } else {
                unsafeReason = "saved heads name manifests or shards this store no longer holds"
            }
        }

        if let restorable {
            try accountedWriteHeads(restorable, to: headsURL(project))
            // Same ordering rule as `cancelEviction`: the record is removed before the sidecar, so
            // a crash in between leaves stale residue (swept) rather than a prepared record with
            // nothing parked behind it (which the next recovery would finalize).
            history.records.remove(at: index)
            try persistEvictionHistory(history)
            pendingEvictions[project] = nil
            headsCache[project] = nil
            if FileManager.default.fileExists(atPath: saved.path) {
                try accounted(saved) { try FileManager.default.removeItem(at: saved) }
            }
            return .restored
        }

        try persistHeads([:], projectUUID: project)
        if FileManager.default.fileExists(atPath: saved.path) {
            try accounted(saved) { try FileManager.default.removeItem(at: saved) }
        }
        history.records[index].state = .completed
        history.records[index].completedAt = Date()
        // Nothing was reclaimed: the directory is still on disk, only the dishonest heads are gone.
        history.records[index].bytesFreed = 0
        try persistEvictionHistory(history)
        pendingEvictions[project] = nil
        headsCache[project] = nil
        retentionLedgerCache[project] = nil
        return .finalized(unsafeReason)
    }

    /// The audit's walk bounds, mirroring the coordinator's segment bounds. Every byte the audit
    /// reads counts, manifests and shards alike, so the work one crash recovery can do is capped.
    private static let evictionAuditManifestLimit = 4_096
    private static let evictionAuditCiphertextLimit: UInt64 = 64 * 1024 * 1024

    /// Whether every saved head is still backed by blobs this store actually holds. Deliberately
    /// bypasses the public accessors: the serving gate is on while a preparation is pending, so
    /// `manifestBlob`/`missingShards` would answer nil/everything-missing by design.
    ///
    /// Presence is not the question — *integrity* is. Every blob in the closure is taken through
    /// ``verifiedRead``, which re-derives the content address and quarantines bytes that no longer
    /// match. A half-written or truncated shard is exactly what an interrupted removal leaves
    /// behind, and `fileExists` called that serveable.
    ///
    /// The closure is each head's target manifest **and its ancestors** (`parentManifest`), plus
    /// every retained restore root the head advertises and every root this member's retention
    /// ledger still marks. Those roots are the durable promise a restored head republishes, so a
    /// root whose manifest is gone makes the head just as unservable as a missing shard does.
    ///
    /// Without a project key the manifests cannot be opened and their shard lists cannot be
    /// checked, so a non-empty head set fails: an unverifiable claim is not restored. That is also
    /// why only *crash recovery* audits — a live cancel restores the parked bytes exactly, because
    /// nothing could have removed them (see ``cancelEviction``).
    private func savedHeadsAreServeable(
        _ heads: [HydrangeaStoredHeadKey: HydrangeaHead], project: UUID
    ) -> Bool {
        guard !heads.isEmpty else { return true }
        guard let key = keyProvider(project) else { return false }
        let crypto = HydrangeaCrypto(projectKey: key)
        let manifests = manifestsDir(project)
        let objects = objectsDir(project)

        var pending: [String] = []
        for head in heads.values {
            pending.append(head.manifestID)
            for root in Self.recognisedRetention(head)?.retainedRestoreRoots ?? [] {
                pending.append(root.manifestID)
            }
        }
        pending.append(
            contentsOf: (try? loadRetentionLedgerStrict(project))?.markedRootManifestIDs ?? [])

        var visited = Set<String>()
        var manifestCount = 0
        var bytesRead: UInt64 = 0
        while let id = pending.popLast() {
            guard visited.insert(id).inserted else { continue }
            guard manifestCount < Self.evictionAuditManifestLimit,
                  bytesRead < Self.evictionAuditCiphertextLimit
            else {
                // The bound is a stopping point, not a verdict. A chain deeper or fatter than the
                // walk allows is not evidence of loss, and finalizing an intact project for being
                // large would be the more destructive of the two mistakes.
                return true
            }
            manifestCount += 1
            guard let blob = verifiedRead(id: id, in: manifests),
                  let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                  manifest.project.uuid == project
            else { return false }
            bytesRead = bytesRead.addingReportingOverflow(UInt64(blob.count)).partialValue
            for shard in manifest.shards {
                guard let payload = verifiedRead(id: shard.id, in: objects) else { return false }
                bytesRead = bytesRead.addingReportingOverflow(UInt64(payload.count)).partialValue
            }
            if let parent = manifest.parentManifest { pending.append(parent) }
        }
        return true
    }

    /// Immediate administrative drop. Policy-driven callers must use ``prepareEviction`` and
    /// ``commitEviction(_:)`` so heads retract and the deletion is crash recoverable.
    public func evict(project: UUID) throws {
        guard projectActivityCounts[project, default: 0] == 0 else {
            throw HydrangeaStoreError.projectBusy(project)
        }
        guard pendingEvictions[project] == nil else {
            throw HydrangeaStoreError.evictionPending(project)
        }
        let dir = projectDir(project)
        forgetUsage(project)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
        headsCache[project] = nil
        retentionLedgerCache[project] = nil
        dropManifestGraph(project: project)
        forgetUsage(project)
    }

    // MARK: - Usage accounting

    /// The project's usage account, measured by a strict walk when it is missing or older than
    /// ``usageReconcileInterval``. A failed walk throws, and keeps throwing without re-walking
    /// until ``usageMeasurementRetryInterval`` has passed.
    ///
    /// The first query of a project this process makes may instead be answered from the account
    /// persisted by the last run (see ``restoreUsageAccount(_:)``). That account is served until
    /// ``verifyRestoredUsage()`` replaces it with a strict measure, so a restored project is
    /// never walked on the caller's time; one that cannot be restored is walked here, as before.
    ///
    /// In deferred mode (``setUsageMeasurementDeferred(_:)``, production) this never walks: a
    /// project with no trustworthy account gets the chunked, paced walk scheduled and the call
    /// throws ``HydrangeaUsageNotYetMeasured`` — the "unknown" a failed measure already is — until
    /// it lands; and an account past ``usageReconcileInterval`` keeps being served, as a restored
    /// one is, while the same walk reconciles it. Nothing is ever answered as zero.
    private func accountedUsage(_ project: UUID, now: Date) throws -> HydrangeaUsageAccount {
        let deferred = usageModeFlag.isDeferred
        if let account = usageAccounts[project] {
            if account.unmeasured { throw HydrangeaUsageNotYetMeasured(project: project) }
            if account.restoredUnverified
                || now.timeIntervalSince(account.measuredAt) < Self.usageReconcileInterval
            {
                return account
            }
            if deferred { return deferReconcile(project, of: account) }
        }
        // A store that holds nothing of the project (the trace root's, asked about every project
        // the main store collects) has no account to restore: the attempt is neither spent nor
        // logged, so a `not restored` line only ever names a store that holds the project.
        let restoreAttemptedBefore = usageRestoreAttempted.contains(project)
        if usageAccounts[project] == nil, (try? projectDirectoryExists(project)) != false,
           let restored = restoreUsageAccount(project)
        {
            return restored
        }
        if let failure = usageMeasurementFailures[project],
           abs(now.timeIntervalSince(failure.at)) < Self.usageMeasurementRetryInterval
        {
            throw HydrangeaStoreError.io(failure.message)
        }
        // A project with no directory measures empty without walking anything; every other one
        // is walked by the paced pass, never here.
        if deferred, (try? projectDirectoryExists(project)) != false {
            deferUnmeasured(project, now: now, restoreLogged: !restoreAttemptedBefore)
            throw HydrangeaUsageNotYetMeasured(project: project)
        }
        do {
            let account = try measureUsage(project, now: now)
            usageAccounts[project] = account
            usageMeasurementFailures[project] = nil
            persistUsageAccount(project)
            return account
        } catch {
            recordUsageMeasurementFailure(project, error: error, at: now)
            throw error
        }
    }

    private func recordUsageMeasurementFailure(_ project: UUID, error: Error, at now: Date) {
        usageAccounts[project] = nil
        invalidatePersistedUsage(project)
        let objects = tally(objectsDir(project))
        let manifests = tally(manifestsDir(project))
        usageMeasurementFailures[project] = HydrangeaUsageMeasurementFailure(
            message: String(describing: error), at: now,
            fallback: HydrangeaStoreUsage(
                shardCount: objects.live,
                manifestCount: manifests.live,
                quarantinedCount: objects.quarantined + manifests.quarantined,
                bytes: objects.bytes &+ manifests.bytes))
    }

    private static let usageWalkLog = Logger(subsystem: "com.nucleic", category: "usage")

    /// The file in each project directory that carries its persisted usage account. It is the one
    /// file the strict measure does not count (see ``UsageWalk``): its size would otherwise be part
    /// of the figures it records.
    static let usageAccountFileName = "usage-account.json"

    /// Bumped when the account file's shape or the meaning of its figures changes; a file from
    /// another version is not restored.
    static let usageAccountFormatVersion = 1

    /// A persisted account at this many unverified generations (see
    /// ``HydrangeaUsageAccount/unverifiedGenerations``) or more is declined with
    /// `reason=unverified chain`.
    static let usageUnverifiedGenerationLimit = 2

    /// How many times the deferred re-measure retries a walk that a concurrent mutation made
    /// unusable before it drops the restored account and lets the next query measure afresh.
    static let usageVerificationAttempts = 3

    /// The most entries the fingerprint counts in one directory. A flat directory of hundreds of
    /// thousands of entries (canary 1029) must not turn the "cheap" check into a listing of it;
    /// its modification time carries the rest.
    static let usageFingerprintEntryCap = 4_096

    /// One strict walk of the project directory, as a resumable job: ``step()`` lists one directory
    /// and queues its subdirectories. The launch measure (``measureUsage(_:now:)``) just loops
    /// it, as one synchronous job; the deferred re-measure (``verifyRestoredUsage(project:)``)
    /// yields the store actor between directories, and for that records every mutation the store
    /// makes while the walk is in flight so the result can be brought up to date.
    ///
    /// Every regular file counts toward ``HydrangeaUsageAccount/totalBytes`` — except the project's
    /// own `usage-account.json`; any entry that is neither a directory nor a regular file, an
    /// unreadable directory, or an overflow fails the whole measurement.
    ///
    /// The walk visits every file the project holds (300,000 to 600,000 on a large one). Each
    /// directory is streamed through an enumerator, never listed whole, and drains an autorelease
    /// pool every 2,048 entries: the URLs and resource values Foundation hands back are otherwise
    /// held until the pool drains, ~3-5 KB a file, which on a flat directory of hundreds of
    /// thousands of entries is the whole directory (canary 1029). Hidden entries are listed, as
    /// before. It registers as the `usage-walk project=…` active task and logs one `usage walk`
    /// line.
    private final class UsageWalk {
        /// Where a directory sits, which is all ``HydrangeaUsageAccount/Kind`` reads of a path: the
        /// top-level directory it descends from, whether a component on the way is hidden, and its
        /// own name. `topLevel` is nil for the project directory itself.
        struct Position {
            var topLevel: String?
            var hidden = false
            var name = ""
            /// The components below the project directory.
            var relative: [String] = []
        }

        /// A mutation the store made while the walk was in flight, in the order it happened.
        struct Mutation {
            var kind: HydrangeaUsageAccount.Kind
            var old: AccountedFileState
            var new: AccountedFileState
        }

        /// The directory enumerators — each holding a descriptor — this walk holds open now, and the
        /// most it has held at once. It lists one directory at a time, so the peak is never above
        /// 1, however many directories there are. Test seam; nothing in production reads it.
        private(set) var openHandles = 0
        private(set) var peakOpenHandles = 0

        let project: UUID
        private(set) var account: HydrangeaUsageAccount
        /// Set when the result can no longer be trusted: the account was dropped or forgotten
        /// while the walk ran, or a recorded mutation did not fit the figures.
        var invalidated = false
        /// The deferred walk runs beside the store's own work, so a directory it queued can be
        /// removed before it gets there. That is an empty directory, not a failed walk.
        var toleratesVanishedDirectories = false
        private(set) var directoriesListed = 0
        private var stack: [(url: URL, position: Position)]
        private var tracksMutations = false
        private var listedKeys = Set<String>()
        private var pendingKeys: Set<String> = [""]
        private(set) var mutations: [Mutation] = []
        /// Mutations ``record(relativePath:kind:from:to:)`` left out because the walk sees them.
        private(set) var observedMutations = 0
        /// The directory listed last, relative to the project (`""` for its root).
        private(set) var lastListedKey = ""
        /// The `usage walk` line, once ``finish()`` has built it.
        private(set) var completionLine = ""
        /// What the store's scheduling of this walk reports on the line (1037): the time it was
        /// held back before it began, the time it sat paused between chunks, and the chunks it
        /// took. Zero for a launch measure, which is one uninterrupted job.
        var deferredMs = 0
        var pausedMs = 0
        var chunks = 0
        /// The wall time of the whole walk, pauses included. Set by ``finish()``.
        private(set) var elapsedMs = 0
        /// The directory being listed when a chunk ended before it did. Only a directory with more
        /// entries than one chunk is ever left open between steps.
        private final class DirectoryCursor {
            #if canImport(Darwin)
            typealias Handle = UnsafeMutablePointer<DIR>
            #else
            typealias Handle = OpaquePointer
            #endif
            let position: Position
            let directory: URL
            private let handle: Handle
            var subdirectories: [(url: URL, position: Position)] = []
            init(position: Position, directory: URL, handle: Handle) {
                self.position = position
                self.directory = directory
                self.handle = handle
            }
            // The descriptor closes when the cursor is let go (``UsageWalk/closeCursor()``).
            deinit { closedir(handle) }

            /// One directory entry as `readdir` reports it: its name and `d_type`.
            struct Entry {
                var name: String
                var type: UInt8
            }

            /// The next entry other than `.` and `..`, or nil at the end of the directory. Hidden
            /// entries are returned, as the enumerator returned them.
            func next() throws -> Entry? {
                while true {
                    errno = 0
                    guard let entry = readdir(handle) else {
                        if errno != 0 {
                            throw HydrangeaStoreError.io(
                                "usage directory cannot be listed: \(directory.path)")
                        }
                        return nil
                    }
                    let type = entry.pointee.d_type
                    let name = withUnsafePointer(to: &entry.pointee.d_name) {
                        String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                    }
                    if name == "." || name == ".." { continue }
                    return Entry(name: name, type: type)
                }
            }

            /// `st_mode` and `st_size` of an entry, read relative to the open directory without
            /// following a symlink: what `URLResourceValues` reports for `isDirectory`,
            /// `isRegularFile` and the logical `fileSize`.
            func status(of name: String) throws -> (mode: mode_t, size: Int64) {
                var info = stat()
                guard fstatat(dirfd(handle), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw HydrangeaStoreError.io(
                        "usage entry cannot be read: \(directory.appendingPathComponent(name).path)")
                }
                return (info.st_mode, Int64(info.st_size))
            }
        }
        private var cursor: DirectoryCursor?
        private let activeTask: HydrangeaActiveTasks.Token
        private let readFootprint: @Sendable () -> UInt64?
        private let startFootprint: UInt64?
        private var peakFootprint: UInt64?
        private let clock = ContinuousClock()
        private let clockStart: ContinuousClock.Instant
        private var files = 0
        private var directories = 0
        private var entries = 0
        // Entries pulled from a directory's enumerator per autorelease pool, and between footprint
        // samples inside a directory (directories are sampled every 64 on their own).
        private let poolBatch = 2_048
        private let entrySampleInterval = 65_536

        init(
            project: UUID, directory: URL, now: Date,
            readFootprint: @escaping @Sendable () -> UInt64?
        ) {
            self.project = project
            self.account = HydrangeaUsageAccount(measuredAt: now)
            self.stack = [(directory, Position())]
            self.activeTask = HydrangeaActiveTasks.shared.begin(
                "usage-walk project=\(project.uuidString.prefix(8))")
            self.readFootprint = readFootprint
            self.startFootprint = readFootprint()
            self.peakFootprint = startFootprint
            self.clockStart = clock.now
        }

        /// Starts recording mutations. Only a walk that suspends needs it; the launch measure
        /// cannot be interleaved with anything.
        func trackMutations() { tracksMutations = true }

        /// Deregisters the active task. Exactly once, whether the walk finished or failed.
        func end() {
            closeCursor()
            HydrangeaActiveTasks.shared.end(activeTask)
        }

        /// Lets go of the directory held open across a chunk boundary, and its descriptor.
        private func closeCursor() {
            guard cursor != nil else { return }
            cursor = nil
            openHandles -= 1
        }

        private func samplePeakFootprint() {
            guard let sample = readFootprint() else { return }
            peakFootprint = max(peakFootprint ?? sample, sample)
        }

        /// Lists entries until the directory in hand is done — or, when it holds more than
        /// `entryBudget` of them, until `entryBudget` have been read, leaving it open for the next
        /// call. One call is one chunk: the deferred walk yields the store actor (and may pause)
        /// after each, so a directory of hundreds of thousands of entries no longer holds a
        /// cooperative thread for its whole listing. `false` once nothing is left to list.
        func step(entryBudget: Int = .max) throws -> Bool {
            if cursor == nil {
                guard let next = stack.popLast() else { return false }
                try beginDirectory(next.url, at: next.position)
            }
            if cursor != nil { try advance(entryBudget: max(1, entryBudget)) }
            return cursor != nil || !stack.isEmpty
        }

        /// Whether the walk will see (or has already seen) this path's *current* state, so a
        /// mutation of it must not be applied on top of the result. True while some directory on
        /// the way is queued and not yet listed; false once the first directory met going up has
        /// been listed — including a directory created after its parent was, which no listing will
        /// ever reach.
        private func willObserve(_ parent: [String]) -> Bool {
            var components = parent
            while true {
                let key = components.joined(separator: "/")
                if pendingKeys.contains(key) { return true }
                if listedKeys.contains(key) { return false }
                guard !components.isEmpty else { return false }
                components.removeLast()
            }
        }

        /// A mutation the store just made, for ``mutations`` when the walk will not see it.
        func record(
            relativePath: [String], kind: HydrangeaUsageAccount.Kind,
            from old: AccountedFileState, to new: AccountedFileState
        ) {
            guard tracksMutations else { return }
            // A directory left open between chunks has been listed in part: an entry the store
            // touches there may already have been read, or not yet, and the enumerator does not say
            // which. Neither skipping the mutation nor replaying it is then exact, so the walk is
            // spoiled and the pass takes it again — rare, since only a directory larger than one
            // chunk is ever open across a yield.
            if let cursor, Array(relativePath.dropLast()).starts(with: cursor.position.relative) {
                invalidated = true
                return
            }
            guard !willObserve(Array(relativePath.dropLast())) else {
                observedMutations += 1
                return
            }
            mutations.append(Mutation(kind: kind, old: old, new: new))
        }

        /// Starts listing `directory`: notes it as listed and opens its enumerator into ``cursor``
        /// (left nil for a directory that vanished, which is an empty one).
        private func beginDirectory(_ directory: URL, at position: Position) throws {
            let key = position.relative.joined(separator: "/")
            pendingKeys.remove(key)
            listedKeys.insert(key)
            lastListedKey = key
            if toleratesVanishedDirectories {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                      isDirectory.boolValue
                else { return }
            }
            // Listed with the C directory API (readdir, then fstatat on the open descriptor): no
            // Foundation object holds the descriptor, so it closes with the cursor and not when
            // some enclosing pool drains — a launch walk that never leaves one job (515
            // directories a project) would otherwise hold them all open.
            guard let handle = opendir(directory.path) else {
                if toleratesVanishedDirectories, errno == ENOENT || errno == ENOTDIR { return }
                throw HydrangeaStoreError.io("usage directory cannot be listed: \(directory.path)")
            }
            openHandles += 1
            peakOpenHandles = max(peakOpenHandles, openHandles)
            cursor = DirectoryCursor(position: position, directory: directory, handle: handle)
        }

        /// Reads up to `entryBudget` entries of the open directory. When it ends the directory, its
        /// subdirectories are queued and the enumerator — and its descriptor — closed; otherwise
        /// the directory stays open for the next chunk.
        private func advance(entryBudget: Int) throws {
            guard let current = cursor else { return }
            let position = current.position
            func visit(_ listed: DirectoryCursor.Entry) throws {
                let name = listed.name
                var isDirectory = listed.type == 4  // DT_DIR
                var isRegular = false
                var size: Int64 = -1
                if !isDirectory, listed.type == 8 || listed.type == 0 {  // DT_REG, DT_UNKNOWN
                    let status = try current.status(of: name)
                    isDirectory = status.mode & S_IFMT == S_IFDIR
                    isRegular = status.mode & S_IFMT == S_IFREG
                    size = status.size
                }
                if isDirectory {
                    var child = position
                    if child.topLevel == nil { child.topLevel = name }
                    child.hidden = child.hidden || name.hasPrefix(".")
                    child.name = name
                    child.relative.append(name)
                    current.subdirectories.append(
                        (current.directory.appendingPathComponent(name, isDirectory: true), child))
                } else if isRegular, size >= 0 {
                    // The persisted account is not part of what it describes.
                    if position.relative.isEmpty,
                       name == HydrangeaShardStore.usageAccountFileName
                    { return }
                    // A blob is a non-hidden file below `objects/` or `manifests/` (quarantined
                    // when its parent is `quarantine`); anything else counts toward the total only.
                    var kind = HydrangeaUsageAccount.Kind.other
                    if let topLevel = position.topLevel, !position.hidden,
                       topLevel == "objects" || topLevel == "manifests",
                       !name.hasPrefix(".")
                    {
                        kind = position.name == "quarantine" ? .quarantined
                            : (topLevel == "objects" ? .shard : .manifest)
                    }
                    guard account.add(UInt64(size), kind: kind)
                    else { throw HydrangeaStoreError.io("project usage exceeds UInt64") }
                    files += 1
                } else {
                    throw HydrangeaStoreError.io(
                        "usage entry has unsupported type: "
                            + current.directory.appendingPathComponent(name).path)
                }
            }
            var finished = false
            var consumed = 0
            do {
                while !finished, consumed < entryBudget {
                    // One pool per bounded batch: a flat directory of hundreds of thousands of
                    // entries would otherwise hold every URL and resource-value dictionary until it
                    // ended.
                    try HydrangeaShardStore.autoreleasing {
                        var batch = 0
                        while batch < poolBatch, consumed < entryBudget {
                            guard let entry = try current.next() else {
                                finished = true
                                return
                            }
                            batch += 1
                            consumed += 1
                            entries += 1
                            if entries % entrySampleInterval == 0 { samplePeakFootprint() }
                            try visit(entry)
                        }
                    }
                }
            } catch {
                closeCursor()
                throw error
            }
            guard finished else {
                // The chunk is spent with the directory still open.
                samplePeakFootprint()
                return
            }
            directories += 1
            directoriesListed += 1
            if directories % 64 == 0 { samplePeakFootprint() }
            for subdirectory in current.subdirectories {
                pendingKeys.insert(subdirectory.position.relative.joined(separator: "/"))
            }
            stack.append(contentsOf: current.subdirectories)
            closeCursor()
        }

        /// Closes the measurement and returns its account. The `usage walk` line is not logged
        /// yet: ``logCompleted()`` does that once the result is known to be usable.
        func finish() -> HydrangeaUsageAccount {
            samplePeakFootprint()
            let elapsed = clockStart.duration(to: clock.now).components
            elapsedMs = Int(
                ((Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18) * 1000).rounded())
            let footprintDelta = startFootprint.flatMap { start in
                peakFootprint.map { $0 > start ? $0 - start : 0 }
            }
            completionLine = HydrangeaShardStore.usageWalkLine(
                project: project, files: files, directories: directories,
                bytes: account.totalBytes, elapsedMs: elapsedMs,
                peakFootprintDeltaBytes: footprintDelta,
                deferredMs: deferredMs, pausedMs: pausedMs, chunks: chunks)
            return account
        }

        func logCompleted() {
            HydrangeaShardStore.usageWalkLog.notice("\(self.completionLine, privacy: .public)")
        }
    }

    /// A walk of `project`, or nil when it has no directory (which measures empty).
    private func beginUsageWalk(_ project: UUID, now: Date) throws -> UsageWalk? {
        usageMeasurementCount += 1
        guard try projectDirectoryExists(project) else { return nil }
        return UsageWalk(
            project: project, directory: projectDir(project), now: now,
            readFootprint: manifestGraphCache.footprint)
    }

    /// One strict walk of the project directory, run to the end without suspending: the measure
    /// for a project that has no account to restore. Registers as the `usage-walk project=…`
    /// active task and logs one `usage walk` line (see ``UsageWalk``).
    private func measureUsage(_ project: UUID, now: Date) throws -> HydrangeaUsageAccount {
        guard let walk = try beginUsageWalk(project, now: now) else {
            return HydrangeaUsageAccount(measuredAt: now)
        }
        defer { walk.end() }
        usageInlineMeasureCount += 1
        while try walk.step() {}
        let account = walk.finish()
        walk.logCompleted()
        usageLastWalkMs[project] = walk.elapsedMs
        return account
    }

    /// `usage walk: project=39E59D6F files=… dirs=… bytes=… elapsedMs=… peakFootprintDeltaBytes=…`;
    /// an unreadable footprint (everywhere but Darwin) prints `n/a`.
    ///
    /// The deferred walk appends what its scheduling did (1037): `deferredMs=` held back before it
    /// began (the launch window, and for a large project the T+10 min mark), `pausedMs=` spent
    /// paused between chunks for a durability pass or lane apply, `chunks=` the cooperative
    /// checkpoints it took. A launch measure, one uninterrupted job, passes none of them.
    static func usageWalkLine(
        project: UUID, files: Int, directories: Int, bytes: UInt64, elapsedMs: Int,
        peakFootprintDeltaBytes: UInt64?,
        deferredMs: Int? = nil, pausedMs: Int? = nil, chunks: Int? = nil
    ) -> String {
        var line = "usage walk: project=\(project.uuidString.prefix(8)) files=\(files)"
            + " dirs=\(directories) bytes=\(bytes)"
            + " elapsedMs=\(elapsedMs)"
            + " peakFootprintDeltaBytes=\(peakFootprintDeltaBytes.map { "\($0)" } ?? "n/a")"
        if let deferredMs { line += " deferredMs=\(deferredMs)" }
        if let pausedMs { line += " pausedMs=\(pausedMs)" }
        if let chunks { line += " chunks=\(chunks)" }
        return line
    }

    private static func autoreleasing<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    /// Drop a project's account and any remembered failure: the next query measures afresh.
    /// For whole-directory removals, which no per-file delta can describe — and which take the
    /// files a strict head load was memoised against with them.
    private func forgetUsage(_ project: UUID) {
        usageAccounts[project] = nil
        usageMeasurementFailures[project] = nil
        usageFileCountHints[project] = nil
        if strictHeadsMemo.removeValue(forKey: project) != nil {
            strictHeadsMemoDropKind[project] = "wholeProject"
        }
        noteContentRemoved(project)
        invalidatePersistedUsage(project)
    }

    // MARK: - Persisted usage account

    private func usageAccountURL(_ project: UUID) -> URL {
        projectDir(project).appendingPathComponent(Self.usageAccountFileName)
    }

    /// `usage account: project=39E59D6F restored files=… bytes=… measuredAt=…` — a persisted
    /// account was trusted instead of walked.
    static func usageAccountRestoredLine(
        project: UUID, files: Int, bytes: UInt64, measuredAt: Date
    ) -> String {
        "usage account: project=\(project.uuidString.prefix(8)) restored files=\(files)"
            + " bytes=\(bytes) measuredAt=\(ISO8601DateFormatter().string(from: measuredAt))"
    }

    /// `usage account: project=39E59D6F not restored reason=…` — the measure walks instead. In
    /// deferred mode the walk is the paced one, scheduled and not run here, and the line says so:
    /// `… reason=missing; walk deferred`.
    static func usageAccountNotRestoredLine(
        project: UUID, reason: String, walkDeferred: Bool = false
    ) -> String {
        "usage account: project=\(project.uuidString.prefix(8)) not restored reason=\(reason)"
            + (walkDeferred ? "; walk deferred" : "")
    }

    /// `usage account: project=39E59D6F unmeasured reason=…; walk deferred` — an account that was
    /// there is gone (dropped as inconsistent, forgotten) and the paced walk is scheduled to measure
    /// the project again; until it lands the project's usage is unknown.
    static func usageAccountUnmeasuredLine(project: UUID, reason: String) -> String {
        "usage account: project=\(project.uuidString.prefix(8)) unmeasured reason=\(reason); walk deferred"
    }

    /// `usage account: project=39E59D6F reconcile due reason=age; walk deferred` — the six-hourly
    /// reconcile of a measured account: the account keeps serving, as a restored one does, while
    /// the paced walk re-measures it.
    static func usageAccountReconcileLine(project: UUID, ageSeconds: Int) -> String {
        "usage account: project=\(project.uuidString.prefix(8)) reconcile due reason=age"
            + " ageSeconds=\(ageSeconds); walk deferred"
    }

    /// `usage account: project=39E59D6F measured deferred files=… bytes=…` — what the paced walk
    /// found for a project that had no account to verify.
    static func usageAccountMeasuredDeferredLine(
        project: UUID, files: Int, bytes: UInt64
    ) -> String {
        "usage account: project=\(project.uuidString.prefix(8)) measured deferred"
            + " files=\(files) bytes=\(bytes)"
    }

    /// `usage account: project=39E59D6F verified restoredBytes=… measuredBytes=… …` — what the
    /// deferred strict measure found against the account it replaced.
    static func usageAccountVerifiedLine(
        project: UUID, restoredBytes: UInt64, measuredBytes: UInt64, restoredFiles: Int,
        measuredFiles: Int
    ) -> String {
        "usage account: project=\(project.uuidString.prefix(8)) verified"
            + " restoredBytes=\(restoredBytes) measuredBytes=\(measuredBytes)"
            + " restoredFiles=\(restoredFiles) measuredFiles=\(measuredFiles)"
    }

    /// `usage account: project=39E59D6F verification deferred reason=… retryInSeconds=…` — the
    /// deferred strict measure could not settle the project (a walk that failed, or three spoiled
    /// by concurrent mutations); the restored account keeps serving and another pass follows.
    static func usageAccountVerificationRetryLine(
        project: UUID, reason: String, retryInSeconds: Int
    ) -> String {
        "usage account: project=\(project.uuidString.prefix(8)) verification deferred"
            + " reason=\(reason) retryInSeconds=\(retryInSeconds)"
    }

    private func noteUsageAccount(_ project: UUID, _ line: String) {
        usageRestoreOutcomes[project] = line
        Self.usageWalkLog.notice("\(line, privacy: .public)")
    }

    /// The account the last run persisted for `project`, trusted *because the directories it was
    /// measured against look the same now* — never walked. The answer is `nil`, with the reason
    /// logged, when the file is missing, unreadable, from another format version, or its
    /// fingerprint differs; the caller then measures as it always did.
    ///
    /// Restoring does not consume the file (1041: a launch that restored five accounts and quit
    /// 90 s later, with only one verified, left nothing, and the next launch walked a 546k-file
    /// project for 27.8 s inside install). The file stays, and is removed — before it happens —
    /// by the first change to the project's usage while the account is still only restored
    /// (``invalidateRestoredAccountFile(for:)``, called from ``accounted(_:newBlob:body:)`` ahead of
    /// every mutation and from ``invalidatePersistedUsage(_:)``), and when it is declined here: a
    /// file this launch refused to trust is not left for the next one. A launch that restores,
    /// changes nothing and exits leaves it exactly as found.
    ///
    /// Only the project's first query is eligible. The account comes back marked
    /// ``HydrangeaUsageAccount/restoredUnverified`` and the strict re-measure that settles it is
    /// scheduled here, so it lands even for a store no service drives (the trace root's).
    private func restoreUsageAccount(_ project: UUID) -> HydrangeaUsageAccount? {
        guard usageRestoreAttempted.insert(project).inserted else { return nil }
        func decline(_ reason: String, removeFile: Bool = true) -> HydrangeaUsageAccount? {
            // A file that exists and was refused (corrupt, foreign, inconsistent, or its
            // fingerprint differs) describes nothing this launch will trust: gone, not left to be
            // refused again or, once the directories drift back, believed.
            if removeFile { removePersistedUsageFile(project) }
            noteUsageAccount(project, Self.usageAccountNotRestoredLine(
                project: project, reason: reason, walkDeferred: usageModeFlag.isDeferred))
            return nil
        }
        // Nothing to restore for a project this store holds no directory of. Recorded for the
        // tests, not logged: on 1032 the trace root's first query of each project, right after
        // the main store's GC pass, logged `not restored reason=missing` and read as the main
        // account lost to the pass.
        if (try? projectDirectoryExists(project)) == false {
            usageRestoreOutcomes[project] = Self.usageAccountNotRestoredLine(
                project: project, reason: "no project directory")
            return nil
        }
        let data: Data
        do {
            data = try Data(contentsOf: usageAccountURL(project))
        } catch {
            // Nothing to remove for a missing file; an unreadable one is left, as it may be the
            // permissions, not the content, that refuse.
            return decline(isMissingFileError(error) ? "missing" : "unreadable", removeFile: false)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let persisted = try? decoder.decode(HydrangeaPersistedUsageAccount.self, from: data)
        else { return decline("corrupt") }
        guard persisted.version == Self.usageAccountFormatVersion,
              persisted.fingerprint.formatVersion == Self.usageAccountFormatVersion
        else { return decline("format version \(persisted.version)") }
        guard persisted.project == project else { return decline("project mismatch") }
        guard persisted.files >= 0, persisted.shardCount >= 0, persisted.manifestCount >= 0,
              persisted.quarantinedCount >= 0
        else { return decline("negative figures") }
        let blobFiles = persisted.shardCount.addingReportingOverflow(persisted.manifestCount)
        let allBlobFiles = blobFiles.partialValue.addingReportingOverflow(persisted.quarantinedCount)
        guard !blobFiles.overflow, !allBlobFiles.overflow, allBlobFiles.partialValue <= persisted.files,
              persisted.blobBytes <= persisted.totalBytes
        else { return decline("inconsistent figures") }
        // From here the file is well-formed: whatever it says of the project's size is kept as an
        // ordering hint if it is then declined (never as a figure: see ``usageFileCountHints``).
        usageFileCountHints[project] = persisted.files
        let generations = persisted.unverifiedGenerations ?? 0
        guard generations >= 0 else { return decline("negative figures") }
        // The clean-quit flush writes a restored-unverified account as one generation deeper than
        // the file it came from; a figure that has been carried across two launches without a
        // strict walk is no longer believed, so one relaunch is all an unverified account crosses.
        guard generations < Self.usageUnverifiedGenerationLimit else {
            return decline("unverified chain")
        }
        guard let current = usageFingerprint(project) else { return decline("fingerprint unreadable") }
        if let difference = persisted.fingerprint.firstDifference(from: current) {
            return decline("fingerprint mismatch (\(difference))")
        }
        usageFileCountHints[project] = nil
        var account = HydrangeaUsageAccount(measuredAt: persisted.measuredAt)
        account.unverifiedGenerations = generations
        account.totalBytes = persisted.totalBytes
        account.blobBytes = persisted.blobBytes
        account.fileCount = persisted.files
        account.shardCount = persisted.shardCount
        account.manifestCount = persisted.manifestCount
        account.quarantinedCount = persisted.quarantinedCount
        account.restoredUnverified = true
        usageAccounts[project] = account
        usageRestoredPending.insert(project)
        // The file stays: it describes the project exactly as this launch found it, and a launch
        // that changes nothing should leave it so. A restored account is not written back while
        // the process runs (re-fingerprinting would launder it into a trusted snapshot), so the
        // first mutation below this project removes the file first — `accounted` calls
        // `invalidateRestoredAccountFile(for:)` before it touches the disk — and only a measure
        // that completes, or the clean-quit flush (one `unverifiedGenerations` deeper), writes
        // the next one.
        usageRestoredFileLive.insert(project)
        usageRestoreCount += 1
        noteUsageAccount(project, Self.usageAccountRestoredLine(
            project: project, files: account.fileCount, bytes: account.totalBytes,
            measuredAt: account.measuredAt))
        scheduleUsageVerification()
        return account
    }

    /// What ``restoreUsageAccount(_:)`` compares: the modification time and (capped) entry count
    /// of the directories whose contents decide the figures, the entry count of the project
    /// directory itself, and the format version.
    ///
    /// The project directory's own modification time is deliberately not in it. Every head write
    /// is a rename into that directory, and so is the account file — a fingerprint that included
    /// it could never match the file it is stored in. Its entry count (without the account file
    /// and temps) still catches a file added or removed behind the store's back. `nil` when a
    /// directory cannot be read.
    private func usageFingerprint(_ project: UUID) -> HydrangeaUsageFingerprint? {
        let fileManager = FileManager.default
        let cap = Self.usageFingerprintEntryCap
        // An unreadable directory makes the fingerprint unreadable: the enumerator reports the
        // failure through its handler and ends, which would otherwise count as an empty one.
        final class Unreadable: @unchecked Sendable { var failed = false }
        func entryCount(at url: URL, excludingAccountFile: Bool = false) -> Int? {
            let unreadable = Unreadable()
            guard let walker = fileManager.enumerator(
                at: url, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants],
                errorHandler: { _, _ in
                    unreadable.failed = true
                    return false
                })
            else { return nil }
            let count: Int = Self.autoreleasing {
                var count = 0
                while let entry = walker.nextObject() as? URL {
                    if excludingAccountFile {
                        let name = entry.lastPathComponent
                        if name == Self.usageAccountFileName || name.hasPrefix(".tmp-") { continue }
                    }
                    count += 1
                    if count >= cap { break }
                }
                return count
            }
            return unreadable.failed ? nil : count
        }
        guard let rootEntries = entryCount(at: projectDir(project), excludingAccountFile: true)
        else { return nil }
        var directories: [HydrangeaUsageFingerprint.Directory] = []
        for name in ["manifests", "objects", "quarantine", "manifests/quarantine", "objects/quarantine"] {
            let url = projectDir(project).appendingPathComponent(name, isDirectory: true)
            do {
                let attributes = try fileManager.attributesOfItem(atPath: url.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory,
                      let modified = attributes[.modificationDate] as? Date,
                      let entries = entryCount(at: url)
                else { return nil }
                directories.append(.init(
                    name: name, present: true, mtime: modified.timeIntervalSince1970,
                    entries: entries))
            } catch {
                guard isMissingFileError(error) else { return nil }
                directories.append(.init(name: name, present: false, mtime: 0, entries: 0))
            }
        }
        return HydrangeaUsageFingerprint(
            formatVersion: Self.usageAccountFormatVersion, rootEntries: rootEntries,
            directories: directories)
    }

    /// Writes `usage-account.json` for a measured account: the figures and the fingerprint of the
    /// directories as they are now. Atomic, and best effort — a project without a persisted
    /// account is merely walked at the next launch. An account that is only restored is never
    /// written back (see ``HydrangeaUsageAccount/restoredUnverified``) — except by the clean-quit
    /// flush, which passes `allowUnverified` (see ``flushUsageAccounts(atQuit:)``) and then writes
    /// it one `unverifiedGenerations` deeper than the file it came from. A placeholder
    /// (``HydrangeaUsageAccount/unmeasured``) holds no figures and is never written.
    ///
    /// Returns the `unverifiedGenerations` written (0 for a measured account), or `nil` when
    /// nothing was written.
    @discardableResult
    private func persistUsageAccount(_ project: UUID, allowUnverified: Bool = false) -> Int? {
        usageDirtyProjects.remove(project)
        guard let account = usageAccounts[project], !account.unmeasured,
              !account.restoredUnverified || allowUnverified,
              (try? projectDirectoryExists(project)) == true,
              let fingerprint = usageFingerprint(project)
        else { return nil }
        let generation = account.restoredUnverified ? account.unverifiedGenerations + 1 : 0
        let record = HydrangeaPersistedUsageAccount(
            version: Self.usageAccountFormatVersion, project: project,
            measuredAt: account.measuredAt, files: account.fileCount,
            totalBytes: account.totalBytes, blobBytes: account.blobBytes,
            shardCount: account.shardCount, manifestCount: account.manifestCount,
            quarantinedCount: account.quarantinedCount, fingerprint: fingerprint,
            unverifiedGenerations: generation > 0 ? generation : nil)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try Self.atomicWrite(
                try encoder.encode(record), to: usageAccountURL(project), root: root)
            if account.restoredUnverified {
                // An unverified file is as stale as a restored one the moment anything moves
                // again, so it is treated as one: the next mutation under the project removes it
                // before it happens (``invalidateRestoredAccountFile(for:)``).
                usageRestoredFileLive.insert(project)
            } else {
                // The file now describes the measured account, not the one that was restored.
                usageRestoredFileLive.remove(project)
            }
            return generation
        } catch {
            // A failed write may leave the restored file in place, which the measure that just
            // landed no longer matches: it goes rather than being trusted by the next launch.
            if usageRestoredFileLive.remove(project) != nil { removePersistedUsageFile(project) }
            Self.usageWalkLog.notice(
                "usage account: project=\(project.uuidString.prefix(8), privacy: .public) write failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The persisted account no longer describes the project (it was dropped as inconsistent,
    /// forgotten, or its measure failed), so it must not be trusted at the next launch; and a
    /// strict walk in flight must not be installed.
    private func invalidatePersistedUsage(_ project: UUID) {
        usageWalks[project]?.invalidated = true
        usageDirtyProjects.remove(project)
        usageRestoredFileLive.remove(project)
        removePersistedUsageFile(project)
    }

    /// Removes `usage-account.json` if there is one, and makes the removal durable: the project
    /// directory is synced, so a power loss after the mutation this precedes cannot bring the file
    /// back (the mutation's own writes sync their parent directory, which is usually a
    /// subdirectory of this one). Best effort, like the file itself.
    private func removePersistedUsageFile(_ project: UUID) {
        let url = usageAccountURL(project)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
        let descriptor = open(url.deletingLastPathComponent().path, O_RDONLY)
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        close(descriptor)
    }

    /// The crash-safety rule of the kept file: **the file is removed before the first mutation it
    /// no longer describes**. While an account is only restored, the file on disk is the state this
    /// launch found; the in-memory account moves with every mutation and is never written back, so
    /// a file left in place across one would describe a state older than the disk, and a crash
    /// right after the mutation would have the next launch restore it as if nothing had changed.
    /// `accounted(_:newBlob:body:)` calls this for every project it is about to touch, before
    /// `body` runs, so there is no point in time at which the disk holds the mutation and the file
    /// is still there: a crash between the removal and the mutation leaves no file (the next
    /// launch measures — costly but exact), a crash after the mutation leaves no file either. Only
    /// the first mutation pays (one `fileExists`, one `unlink`, one directory sync); afterwards the
    /// project is no longer in ``usageRestoredFileLive``.
    ///
    /// The file comes back only by the two writers that can state the disk exactly: a landed walk
    /// (a measure, ``persistUsageAccount(_:allowUnverified:)``) and the clean-quit flush
    /// (``flushUsageAccounts(atQuit:)``), which writes the tracked account at a moment nothing is
    /// mid-mutation and — because it puts the project back in ``usageRestoredFileLive`` — has the
    /// next mutation remove it again first. After a crash there is therefore no file, whatever the
    /// session did.
    ///
    /// Logged once per project per launch (1042: nothing said that the files restored at launch
    /// were gone ten minutes later).
    private func invalidateRestoredAccountFile(for project: UUID) {
        guard usageRestoredFileLive.remove(project) != nil else { return }
        removePersistedUsageFile(project)
        if usageRestoredFileRemovalLogged.insert(project).inserted {
            logUsage(Self.usageAccountRestoredFileRemovedLine(project: project))
        }
    }

    /// The lines this launch's accounting added in 1043, kept as well as logged so a test can say
    /// what was (and was not) written. Bounded.
    private(set) var usageLoggedLines: [String] = []

    private func logUsage(_ line: String) {
        if usageLoggedLines.count >= 256 { usageLoggedLines.removeFirst(64) }
        usageLoggedLines.append(line)
        Self.usageWalkLog.notice("\(line, privacy: .public)")
    }

    /// `usage account: project=39E59D6F restored file removed before first mutation`.
    static func usageAccountRestoredFileRemovedLine(project: UUID) -> String {
        "usage account: project=\(project.uuidString.prefix(8)) restored file removed before first mutation"
    }

    /// Switches this store between the inline strict measure (default: a project with no account
    /// is walked, in one actor turn, by the first query that needs it — kept for tools and
    /// tests) and the deferred one (production): a query never walks; it schedules the chunked,
    /// paced walk (``verifyRestoredUsage(project:)``), answers
    /// ``HydrangeaUsageNotYetMeasured`` until that lands, and the budget handler
    /// (``setUsageVerificationHandler(_:)``) hears when it has. Synchronous and callable from
    /// anywhere, so a factory can set it before anything can read usage. Logs once when it turns on.
    public nonisolated func setUsageMeasurementDeferred(_ deferred: Bool) {
        guard usageModeFlag.set(deferred), deferred else { return }
        Self.usageWalkLog.notice(
            "usage: measurement deferred (no inline strict walk) root=\(self.root.lastPathComponent, privacy: .public)")
    }

    /// Whether the store defers its strict measures (see ``setUsageMeasurementDeferred(_:)``).
    public nonisolated var usageMeasurementDeferred: Bool { usageModeFlag.isDeferred }

    /// The reconcile of a measured account that has aged out, in deferred mode: the account keeps
    /// serving — exactly as a restored one does until its strict measure lands — and the paced
    /// walk is scheduled to re-measure it. It is marked restored-unverified, so the deferred pass,
    /// the mutation tracking beside the walk, the handler and the "never written back" rule all
    /// apply to it unchanged.
    private func deferReconcile(
        _ project: UUID, of account: HydrangeaUsageAccount
    ) -> HydrangeaUsageAccount {
        var serving = account
        serving.restoredUnverified = true
        usageAccounts[project] = serving
        usageRestoredPending.insert(project)
        // The file (if any) still describes this account's last flush; the first mutation
        // removes it before it happens, like a restored one.
        usageRestoredFileLive.insert(project)
        usageDeferredMeasureCount += 1
        noteUsageAccount(project, Self.usageAccountReconcileLine(
            project: project, ageSeconds: Int(Date().timeIntervalSince(account.measuredAt))))
        scheduleUsageVerification()
        return serving
    }

    /// No trustworthy account exists for `project` and the store may not walk inline: leave an
    /// unmeasured placeholder (see ``HydrangeaUsageAccount/unmeasured``) that the paced walk
    /// replaces, and schedule that walk. `restoreLogged` is whether this very query's restore
    /// attempt has just logged why there was nothing to restore, which already says the walk is
    /// deferred; otherwise (the account was dropped meanwhile) this logs it.
    private func deferUnmeasured(_ project: UUID, now: Date, restoreLogged: Bool) {
        var placeholder = HydrangeaUsageAccount(measuredAt: now)
        placeholder.restoredUnverified = true
        placeholder.unmeasured = true
        usageAccounts[project] = placeholder
        usageRestoredPending.insert(project)
        usageDeferredMeasureCount += 1
        if !restoreLogged {
            noteUsageAccount(project, Self.usageAccountUnmeasuredLine(
                project: project, reason: "dropped"))
        }
        scheduleUsageVerification()
    }

    /// The clean-quit flush: the app's termination path (``HydrangeaService/flushUsageAccounts()``)
    /// calls this, so a quit inside the debounce window does not cost the next launch a walk, and
    /// so a restored account the session moved is carried over by a file (``flushUsageAccounts(atQuit:)``).
    /// The debounced flush never calls it.
    public func flushUsageAccounts() { flushUsageAccounts(atQuit: true) }

    /// Writes every account that has moved since it was last written. The debounced flush
    /// calls it with `atQuit: false`; the clean quit with `true`.
    ///
    /// An account that is still only restored is written *only* at a clean quit (`atQuit`; the
    /// debounced flush keeps it dirty and leaves it alone): its in-memory figures have been kept
    /// exact by every tracked delta since the restore (``applyUsageDelta(project:relativePath:kind:from:to:)``),
    /// so at the quit — nothing mid-mutation, the actor holds both — they state the disk, and the
    /// file carries ``HydrangeaPersistedUsageAccount/unverifiedGenerations`` one deeper than the
    /// file it was restored from. A placeholder holds no figures and is never written; a project
    /// whose account was dropped has none to write. A quit-time flush logs what it did:
    /// `usage flush: wrote <n> verified, <k> unverified (generation g), skipped <j>` (the
    /// generation only when an unverified file was written).
    ///
    /// Only a restored account at generation 0 — one that came from a verified file, or from a
    /// measured account that aged out — is carried over, as generation 1. One already at
    /// generation 1 that changed this session is *not* written: the next launch would decline the
    /// file (`unverified chain`) after having tried it, so it is better that it finds none and
    /// walks the project promptly. Launches 1 to 4 (a session's changes and a quit before the
    /// walk lands, each time):
    ///
    /// 1. measures the project and writes a verified file (no generation);
    /// 2. restores it, changes the project (the file is removed at the first change) and quits
    ///    before the walk lands: writes generation 1;
    /// 3. restores generation 1, changes the project (the file is removed again) and quits before
    ///    the walk lands: writes nothing — and had it changed nothing, the file would still be
    ///    the generation 1 it restored, untouched;
    /// 4. finds no file and walks the project without waiting on a restored figure.
    ///
    /// A file at generation 2 or more is still declined on restore, for robustness.
    ///
    /// Every file this writes, verified or not, puts the project back in
    /// ``usageRestoredFileLive``, so any later change before the process exits removes the file
    /// first (``invalidateRestoredAccountFile(for:)``): the usage fingerprint does not cover the
    /// fan-out subdirectories, and a crash after such a change must not leave a file the next
    /// launch would accept. The debounced flush does not do this: it writes while the session is
    /// busy, and removing its file before every first change after each write would leave a
    /// crash during activity with no file at all (a full walk of every large store) for a window
    /// the debounce bounds already; that exposure is the pre-existing one, and a quit is the only
    /// write that is followed by the process's exit rather than by more work.
    func flushUsageAccounts(atQuit: Bool) {
        let projects = usageDirtyProjects.sorted { $0.uuidString < $1.uuidString }
        usageDirtyProjects = []
        usageFirstDirtyAt = nil
        usageLastDeltaAt = nil
        var verified = 0
        var unverified = 0
        var skipped = 0
        var deepest = 0
        for project in projects {
            guard let account = usageAccounts[project] else {
                skipped += 1
                continue
            }
            if account.restoredUnverified, !atQuit {
                // Not written until the walk lands or the process quits cleanly.
                usageDirtyProjects.insert(project)
                continue
            }
            if account.restoredUnverified, account.unverifiedGenerations >= 1 {
                // Not carried a second launch (see above). Its file was removed at the first
                // change; that is made certain here rather than assumed.
                usageRestoredFileLive.remove(project)
                removePersistedUsageFile(project)
                skipped += 1
                continue
            }
            if let generation = persistUsageAccount(project, allowUnverified: atQuit) {
                if generation == 0 {
                    verified += 1
                } else {
                    unverified += 1
                    deepest = max(deepest, generation)
                }
                if atQuit { usageRestoredFileLive.insert(project) }
            } else {
                skipped += 1
            }
        }
        if atQuit {
            logUsage(Self.usageFlushLine(
                verified: verified, unverified: unverified,
                generation: unverified > 0 ? deepest : nil, skipped: skipped))
        }
    }

    /// `usage flush: wrote 3 verified, 2 unverified (generation 1), skipped 0`; with no unverified
    /// file written, `usage flush: wrote 3 verified, 0 unverified, skipped 0`.
    static func usageFlushLine(
        verified: Int, unverified: Int, generation: Int?, skipped: Int
    ) -> String {
        let generationPart = generation.map { " (generation \($0))" } ?? ""
        return "usage flush: wrote \(verified) verified, \(unverified) unverified\(generationPart),"
            + " skipped \(skipped)"
    }

    /// Writes the project's account now, if it has moved since it was last written. A GC pass
    /// calls it when it removed files: the fingerprint reads directory modification times and
    /// top-level entry counts, and files removed from inside a fan-out directory change neither,
    /// so a file written before the pass would still match the directories afterwards and be
    /// restored — by the next launch, or by a second store over the same root — as the figures
    /// the pass just freed. Waiting for the debounce leaves that window open for as long as it
    /// lasts; the pass is infrequent and writes one small file per project it changed.
    func persistUsageAfterRemoval(_ project: UUID) {
        guard usageDirtyProjects.contains(project),
              usageAccounts[project]?.restoredUnverified == false
        else { return }
        persistUsageAccount(project)
    }

    private func markUsageDirty(_ project: UUID) {
        let now = ContinuousClock.now
        usageDirtyProjects.insert(project)
        usageLastDeltaAt = now
        if usageFirstDirtyAt == nil { usageFirstDirtyAt = now }
        guard usageFlushTask == nil else { return }
        usageFlushTask = Task(priority: .utility) { [weak self] in
            await self?.runUsageFlushLoop()
        }
    }

    /// Sleeps until the deltas have been quiet for ``usagePersistenceDebounce`` (or the first
    /// of them is ``usagePersistenceMaxDelay`` old), flushes, and ends. Another delta during the
    /// sleep moves the deadline rather than starting a second task.
    private func runUsageFlushLoop() async {
        let clock = ContinuousClock()
        while let first = usageFirstDirtyAt, let last = usageLastDeltaAt {
            let due = min(
                last.advanced(by: usagePersistenceDebounce),
                first.advanced(by: usagePersistenceMaxDelay))
            if clock.now >= due {
                flushUsageAccounts(atQuit: false)
            } else {
                // A cancelled sleep returns at once with the deadline still ahead; looping on
                // it would spin. The dirty set stays, and the next delta starts a new loop.
                do { try await clock.sleep(until: due) } catch { break }
            }
        }
        usageFlushTask = nil
    }

    // MARK: - Deferred strict re-measure

    /// Projects whose served account is a restored one that no strict walk has confirmed yet, in
    /// the order the paced pass walks them (``usageQueueOrder(_:)``): small first.
    func projectsAwaitingStrictUsage() -> [UUID] {
        usageQueueOrder(usageAccounts.filter { $0.value.restoredUnverified }.keys)
    }

    /// The paced pass's order (1043; on 1042 it was by UUID, so six projects waited behind one
    /// that holds for ten minutes and then walks for one more):
    ///
    /// 1. projects not known to be large — by the account's file count, or for a placeholder the
    ///    hint of the file it declined (``usageFileCountHints``), against the large-project
    ///    threshold, or by their last walk — by file count, then UUID;
    /// 2. then projects of unknown size: a placeholder with neither a figure nor a hint (its file
    ///    was missing). Its count is 0 only because it is unknown, so it does not go ahead of the
    ///    projects known to be small, and it does not sit behind a known-large one;
    /// 3. then known-large projects, by file count, then UUID.
    private func usageQueueOrder<S: Sequence>(_ projects: S) -> [UUID] where S.Element == UUID {
        func key(_ project: UUID) -> (tier: Int, files: Int, uuid: String) {
            guard let account = usageAccounts[project] else {
                return (0, 0, project.uuidString)
            }
            let files = usageQueueFileCount(project, account: account)
            let tier: Int
            if isLargeUsageProject(project, account: account) {
                tier = 2
            } else if account.unmeasured, usageFileCountHints[project] == nil {
                tier = 1
            } else {
                tier = 0
            }
            return (tier, files, project.uuidString)
        }
        return projects.map { ($0, key($0)) }.sorted {
            ($0.1.tier, $0.1.files, $0.1.uuid) < ($1.1.tier, $1.1.files, $1.1.uuid)
        }.map { $0.0 }
    }

    /// The figure the queue and the large-project rule read for a project: the account's file
    /// count, or — for a placeholder, whose count is 0 because it is unknown — the declined file's
    /// hint. A hint never raises an account that does have figures.
    private func usageQueueFileCount(_ project: UUID, account: HydrangeaUsageAccount) -> Int {
        account.unmeasured ? (usageFileCountHints[project] ?? 0) : account.fileCount
    }

    /// Whether a deferred strict walk is in flight. Test observability.
    var usageWalkInFlight: Bool { !usageWalks.isEmpty }

    /// Called, off the store actor, once a deferred pass has found at least one restored project
    /// out of the restored state — replaced by the measure, failed, or dropped — so the service
    /// re-evaluates its budget from whatever the figures are now.
    public func setUsageVerificationHandler(_ handler: (@Sendable () async -> Void)?) {
        usageVerificationHandler = handler
    }

    func setUsageVerificationDelay(_ delay: Duration) { usageVerificationDelay = delay }

    func setUsageVerificationBackoffBase(_ base: Duration) { usageVerificationBackoffBase = base }

    func setUsageWalkStepHook(_ hook: (@Sendable (UUID, String) async -> Void)?) {
        usageWalkStepHook = hook
    }

    /// Whether a deferred pass is waiting to run. Test observability.
    var usageVerificationScheduled: Bool { usageVerificationTask != nil }

    func setUsagePersistenceIntervals(debounce: Duration, maxDelay: Duration) {
        usagePersistenceDebounce = debounce
        usagePersistenceMaxDelay = maxDelay
    }

    /// How long the next deferred pass waits: the restore delay, or after a pass that did not
    /// settle, a doubling backoff from ``usageVerificationBackoffBase`` capped at an hour — the
    /// restored account is still the answer, so there is no hurry to walk a store that just failed.
    private func usageVerificationWait() -> Duration {
        guard usageVerificationFailedRounds > 0 else { return usageVerificationDelay }
        let doublings = min(usageVerificationFailedRounds - 1, 6)
        return min(usageVerificationBackoffBase * (1 << doublings), Self.usageVerificationBackoffCap)
    }

    /// The most one scheduled pass waits, in total, for the launch window to go quiet (see
    /// ``waitForUsageQuiet()``). A pass that has waited this long walks regardless, so a transcript
    /// fetch that never ends cannot keep a restored account unverified for good. 300 s since 1036:
    /// the launch durability pass now holds the window for its first five minutes
    /// (``HydrangeaActiveTasks/launchPassWindow``), and the walk has to be able to wait it out.
    static let defaultUsageVerificationQuietCap: Duration = .seconds(300)
    /// ``defaultUsageVerificationQuietCap``, replaced only by a test.
    var usageVerificationQuietCap: Duration = HydrangeaShardStore.defaultUsageVerificationQuietCap

    /// Whether the launch window is quiet, as the scheduled pass asks it: no durability install or
    /// pass, node start, transcript fetch, lane seed or sidecar rebuild is running. The default
    /// reads ``HydrangeaActiveTasks``; a test replaces it.
    var usageVerificationQuietGate: @Sendable () -> Bool = {
        HydrangeaActiveTasks.shared.isLaunchWindowQuiet
    }
    /// The tasks holding the window, for the `usage walk: deferred` line; a test replaces it.
    var usageVerificationQuietHolders: @Sendable () -> String = {
        HydrangeaActiveTasks.shared.launchWindowBusySummary
    }
    /// Whether the running scheduled pass has logged its `usage walk: deferred` line.
    private var usageQuietDeferralLogged = false
    /// How often a pass that is waiting for the quiet looks again.
    var usageVerificationQuietPoll: Duration = .seconds(1)
    /// Set while a scheduled pass runs: only it waits for the quiet. The periodic walk and the
    /// explicit measure (``measureUsage(_:now:)``) never do, and neither does a direct call of
    /// ``verifyRestoredUsage()``.
    private var usageVerificationGated = false
    /// What the running scheduled pass has waited so far, against ``usageVerificationQuietCap``.
    private var usageQuietWaited: Duration = .zero

    // MARK: Usage walk pacing (1037)
    //
    // The persisted usage accounts follow every mutation, so the launch walk of a restored account
    // is a verification, not a requirement. A big project's walk (1037 canary: 572,730 files, 61 s,
    // a 605 MB footprint delta, started at T+45 s beside lane catch-up and the durability pass) is
    // therefore held to the quiet after the launch's busiest ten minutes, and every deferred walk
    // goes in chunks that yield, and pause for a durability pass or lane apply, within a bound.

    /// A project whose account reports more files than this, or whose last walk took longer than
    /// ``defaultUsageLargeProjectWalkMs``, is "large".
    static let defaultUsageLargeProjectFiles = 100_000
    static let defaultUsageLargeProjectWalkMs = 20_000
    /// A large project's walk starts no earlier than this long after launch...
    static let defaultUsageLargeWalkEarliest: Duration = .seconds(600)
    /// ...and no later than this, whatever the launch window is doing.
    static let defaultUsageLargeWalkCap: Duration = .seconds(1800)
    /// Entries a deferred walk reads between cooperative checkpoints.
    static let defaultUsageWalkChunkEntries = 5_000
    /// The most one walk pauses in all, between chunks, for a durability pass or lane apply.
    static let defaultUsageWalkPauseCap: Duration = .seconds(120)

    var usageLargeProjectFiles = HydrangeaShardStore.defaultUsageLargeProjectFiles
    var usageLargeProjectWalkMs = HydrangeaShardStore.defaultUsageLargeProjectWalkMs
    var usageLargeWalkEarliest = HydrangeaShardStore.defaultUsageLargeWalkEarliest
    var usageLargeWalkCap = HydrangeaShardStore.defaultUsageLargeWalkCap
    var usageWalkChunkEntries = HydrangeaShardStore.defaultUsageWalkChunkEntries
    var usageWalkPauseCap = HydrangeaShardStore.defaultUsageWalkPauseCap

    /// How long ago the launch was, as the large-project rule reads it: the time since this store
    /// was made, which is the launch for the process's stores. A test replaces it with a clock it
    /// drives.
    var usageVerificationLaunchAge: @Sendable () -> Duration = HydrangeaShardStore.launchAgeClock()

    private static func launchAgeClock() -> @Sendable () -> Duration {
        let born = ContinuousClock.now
        return { born.duration(to: ContinuousClock.now) }
    }

    /// Whether the walk may go on past a chunk: no durability pass and no lane apply is running.
    var usageWalkPauseClear: @Sendable () -> Bool = {
        !HydrangeaActiveTasks.shared.isUsageWalkPauseBusy
    }
    /// Whether a lane apply is running, which a large project's walk does not start beside.
    var usageLaneApplyActive: @Sendable () -> Bool = {
        HydrangeaActiveTasks.shared.isLaneApplyActive
    }

    /// How long the last walk of each project took in this process, for the "large" test.
    private var usageLastWalkMs: [UUID: Int] = [:]
    /// The `usage walk` line of each project's last deferred walk. Test observability.
    private(set) var usageWalkCompletedLines: [UUID: String] = [:]
    /// Every wait the scheduled pass has slept, in all; the walk's deferred and paused figures are
    /// differences of it.
    private var usageWaitAccumulated: Duration = .zero
    /// What the running walk has paused so far, against ``usageWalkPauseCap``.
    private var usageWalkPaused: Duration = .zero

    func setUsageLargeProjectThresholds(files: Int, walkMs: Int) {
        usageLargeProjectFiles = files
        usageLargeProjectWalkMs = walkMs
    }
    func setUsageLargeWalkWindow(earliest: Duration, cap: Duration) {
        usageLargeWalkEarliest = earliest
        usageLargeWalkCap = cap
    }
    func setUsageWalkChunkEntries(_ entries: Int) { usageWalkChunkEntries = entries }
    func setUsageWalkPauseCap(_ cap: Duration) { usageWalkPauseCap = cap }
    func setUsageVerificationLaunchAge(_ age: @escaping @Sendable () -> Duration) {
        usageVerificationLaunchAge = age
    }
    func setUsageWalkPauseClear(_ clear: @escaping @Sendable () -> Bool) {
        usageWalkPauseClear = clear
    }
    func setUsageLaneApplyActive(_ active: @escaping @Sendable () -> Bool) {
        usageLaneApplyActive = active
    }

    /// Whether `project`'s walk is a long one: its account reports more files than
    /// ``usageLargeProjectFiles``, or its last walk took more than ``usageLargeProjectWalkMs``.
    private func isLargeUsageProject(_ project: UUID, account: HydrangeaUsageAccount) -> Bool {
        usageQueueFileCount(project, account: account) > usageLargeProjectFiles
            || (usageLastWalkMs[project] ?? 0) > usageLargeProjectWalkMs
    }

    /// Whether the large-project window is open: the launch is ``usageLargeWalkCap`` old, or it is
    /// ``usageLargeWalkEarliest`` old with the launch window quiet and no lane apply running.
    private func usageLargeWindowOpen() -> Bool {
        let age = usageVerificationLaunchAge()
        if age >= usageLargeWalkCap { return true }
        return age >= usageLargeWalkEarliest && usageVerificationQuietGate() && !usageLaneApplyActive()
    }

    /// Whether the scheduled pass would hold `project` right now: a large project awaiting
    /// verification while the window is closed. Never for an ungated call, and never for an
    /// unmeasured placeholder: the hold keeps the *verification* walk of an account whose figure is
    /// already trusted away from a busy launch, and a placeholder has no figure — while it stands
    /// its usage is unknown, so holding it would leave the budget unknown (a replica or pinned
    /// project then advertises nothing) for the whole hold. Its declined file's count
    /// (``usageFileCountHints``) orders the queue and nothing else.
    private func isLargeProjectHeld(_ project: UUID) -> Bool {
        guard usageVerificationGated, let account = usageAccounts[project],
              account.restoredUnverified, !account.unmeasured,
              isLargeUsageProject(project, account: account)
        else { return false }
        return !usageLargeWindowOpen()
    }

    /// Why a large project is being held, for the log: the ten-minute window, or whatever keeps
    /// the launch window busy.
    private func usageLargeHoldReason() -> String {
        usageVerificationLaunchAge() < usageLargeWalkEarliest
            ? "large-project-window" : usageVerificationQuietHolders()
    }

    /// `usage walk: project=39E59D6F large files=546000 held for large-project-window`, once per
    /// project per launch, when the hold *starts* (the line that says how long it lasted is
    /// logged when it ends, and 1042 had only that one).
    private func noteLargeHoldStarted(_ project: UUID, files: Int, reason: String) {
        guard usageLargeHoldLogged.insert(project).inserted else { return }
        logUsage("usage walk: project=\(project.uuidString.prefix(8)) large files=\(files)"
            + " held for \(reason)")
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    /// Holds a *large* project's scheduled walk until the launch is ``usageLargeWalkEarliest`` old
    /// and the launch window is quiet with no lane apply running — or until it is
    /// ``usageLargeWalkCap`` old, when it goes regardless. A small project, an ungated call and a
    /// walk that has no restored account to verify pass straight through (the existing quiet rule,
    /// ``waitForUsageQuiet()``, is all they wait for) — and so does an unmeasured placeholder,
    /// whatever its size hint says (see ``isLargeProjectHeld(_:)``).
    private func waitForLargeProjectWindow(_ project: UUID) async {
        guard usageVerificationGated, let account = usageAccounts[project],
              account.restoredUnverified, !account.unmeasured,
              isLargeUsageProject(project, account: account)
        else { return }
        var waited: Duration = .zero
        var heldBy: String?
        while usageAccounts[project]?.restoredUnverified == true {
            let age = usageVerificationLaunchAge()
            if age >= usageLargeWalkCap { break }
            if age >= usageLargeWalkEarliest, usageVerificationQuietGate(), !usageLaneApplyActive() {
                break
            }
            if heldBy == nil {
                heldBy = age < usageLargeWalkEarliest
                    ? "large-project-window" : usageVerificationQuietHolders()
                noteLargeHoldStarted(
                    project, files: usageQueueFileCount(project, account: account),
                    reason: heldBy ?? "large-project-window")
            }
            let poll = usageVerificationQuietPoll
            do { try await Task.sleep(for: poll) } catch { break }
            waited += poll
            usageWaitAccumulated += poll
        }
        if let heldBy {
            let line = "usage walk: project=\(project.uuidString.prefix(8)) large"
                + " files=\(usageQueueFileCount(project, account: account))"
                + " deferred \(waited.components.seconds) s for \(heldBy)"
            Self.usageWalkLog.notice("\(line, privacy: .public)")
        }
    }

    /// Between chunks of a scheduled walk: holds while a durability pass or lane apply is running,
    /// for at most ``usageWalkPauseCap`` in all and never past the large-walk cap's launch age —
    /// so a pass that comes due every ten seconds slows the walk by a bounded amount, not for good.
    private func pauseUsageWalkWhileBusy() async {
        guard usageVerificationGated else { return }
        while usageWalkPaused < usageWalkPauseCap,
              usageVerificationLaunchAge() < usageLargeWalkCap,
              !usageWalkPauseClear()
        {
            let poll = usageVerificationQuietPoll
            do { try await Task.sleep(for: poll) } catch {
                usageWalkPaused = usageWalkPauseCap
                return
            }
            usageWalkPaused += poll
            usageWaitAccumulated += poll
        }
    }

    /// The most directory enumerators any one deferred walk held open at once. Test observability.
    private(set) var usageWalkOpenHandlePeak = 0

    func setUsageVerificationQuietGate(_ gate: @escaping @Sendable () -> Bool) {
        usageVerificationQuietGate = gate
        // A gate a test injects stands for the whole of the launch window's quiet: the walk's own
        // pause and the lane-apply check read the process-wide registry, which suites running in
        // parallel keep busy. A test that wants them sets them after.
        usageWalkPauseClear = { true }
        usageLaneApplyActive = { false }
    }

    func setUsageVerificationQuietPoll(_ poll: Duration) { usageVerificationQuietPoll = poll }

    func setUsageVerificationQuietCap(_ cap: Duration) { usageVerificationQuietCap = cap }

    /// Holds a scheduled pass back until the launch window is quiet, or until it has waited
    /// ``usageVerificationQuietCap`` in all. The walk is the one launch job nothing waits on, and
    /// the soak showed it at a third of the periodic walk's pace — 85 s against 28 s for the same
    /// 540k files — and, overlapping the durability pass and a transcript fetch, a 46 s walk of a
    /// project that takes 8 s (canary 1032). Called before each project and between directories,
    /// so a heavy task that starts mid-walk pauses it too.
    private func waitForUsageQuiet() async {
        guard usageVerificationGated else { return }
        // A scheduled pass starts with `usageQuietWaited` at zero: its deferral line is due again.
        if usageQuietWaited == .zero { usageQuietDeferralLogged = false }
        var heldBy: String?
        let waitedBefore = usageQuietWaited
        while usageQuietWaited < usageVerificationQuietCap, !usageVerificationQuietGate() {
            if heldBy == nil { heldBy = usageVerificationQuietHolders() }
            let poll = usageVerificationQuietPoll
            do { try await Task.sleep(for: poll) } catch {
                usageQuietWaited = usageVerificationQuietCap
                return
            }
            usageQuietWaited += poll
            usageWaitAccumulated += poll
        }
        // One line per scheduled pass, when its first wait ends (1036: the host's walk started at
        // T+27 s inside the first durability pass and took 68.7 s, with nothing in the log to say
        // it had not been held back).
        if let heldBy, !usageQuietDeferralLogged {
            usageQuietDeferralLogged = true
            let waited = (usageQuietWaited - waitedBefore).components.seconds
            Self.usageWalkLog.notice(
                "usage walk: deferred \(waited, privacy: .public) s for \(heldBy, privacy: .public)")
        }
    }

    private func scheduleUsageVerification() {
        guard usageVerificationTask == nil else { return }
        let delay = usageVerificationWait()
        // `.utility` since 1037: the walk verifies an account that is already being served, so it
        // takes the cores the launch's own work leaves. (On 1032 the walk at utility QoS ran at a
        // third of the pace of the same walk made synchronously, which is why it was `.medium`;
        // it now also waits for the launch window and, large or small, goes in chunks that pause
        // for a durability pass or lane apply — compare `elapsedMs` less `pausedMs` and
        // `deferredMs` on the line against the 1036 figure to see whether the pace cost remains.)
        usageVerificationTask = Task(priority: .utility) { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            await self?.runScheduledUsageVerification()
        }
    }

    private func runScheduledUsageVerification() async {
        usageVerificationGated = true
        usageQuietWaited = .zero
        await verifyRestoredUsage()
        usageVerificationGated = false
        usageVerificationTask = nil
        await notifyUsageVerification()
        if projectsAwaitingStrictUsage().isEmpty {
            usageVerificationFailedRounds = 0
        } else {
            // A project restored while this pass ran asked for a pass of its own, and one whose
            // walk failed or was spoiled is tried again after a backoff.
            scheduleUsageVerification()
        }
    }

    /// Tells the handler when a restored project has left the restored state since the last
    /// time — whichever way it left. The budget has to be evaluated from the new figures (or the
    /// honest unknown) even when no walk settled: an account dropped mid-walk is gone, and the
    /// next read of it measures.
    func notifyUsageVerification() async {
        let left = usageRestoredPending.filter { usageAccounts[$0]?.restoredUnverified != true }
        guard !left.isEmpty else { return }
        usageRestoredPending.subtract(left)
        if let handler = usageVerificationHandler { await handler() }
    }

    /// Replaces every restored account with a strict measure, one project at a time, and returns
    /// the projects it settled.
    ///
    /// The queue is ``projectsAwaitingStrictUsage()`` — small first — read again before every
    /// project, so one restored while the pass runs joins it, and each project is tried once per
    /// pass. A scheduled pass (gated) does not sit on a large project whose window is closed: it
    /// logs the hold's start, leaves the project, walks the rest, and comes back to it when the
    /// window opens (looking again every ``usageVerificationQuietPoll``, so a project that needs
    /// a walk in the meantime is not left behind it). An ungated call never holds.
    @discardableResult
    func verifyRestoredUsage() async -> [UUID] {
        var settled: [UUID] = []
        var attempted: Set<UUID> = []
        var heldSince: [UUID: (at: ContinuousClock.Instant, reason: String)] = [:]
        while true {
            let queue = projectsAwaitingStrictUsage().filter { !attempted.contains($0) }
            guard !queue.isEmpty else { break }
            var next: UUID?
            for candidate in queue {
                if isLargeProjectHeld(candidate) {
                    if heldSince[candidate] == nil, let account = usageAccounts[candidate] {
                        let reason = usageLargeHoldReason()
                        heldSince[candidate] = (ContinuousClock.now, reason)
                        noteLargeHoldStarted(
                            candidate, files: usageQueueFileCount(candidate, account: account),
                            reason: reason)
                    }
                    continue
                }
                next = candidate
                break
            }
            if next == nil {
                // Only held projects remain: look again shortly, rather than sit on one.
                do {
                    try await Task.sleep(for: usageVerificationQuietPoll)
                    continue
                } catch {
                    // Cancelled: stop waiting, as a held walk always has.
                    next = queue[0]
                }
            }
            guard let project = next else { break }
            attempted.insert(project)
            if let held = heldSince.removeValue(forKey: project),
               let account = usageAccounts[project]
            {
                let waited = held.at.duration(to: ContinuousClock.now)
                usageHoldCarry[project] = waited
                let line = "usage walk: project=\(project.uuidString.prefix(8)) large"
                    + " files=\(usageQueueFileCount(project, account: account))"
                    + " deferred \(waited.components.seconds) s for \(held.reason)"
                Self.usageWalkLog.notice("\(line, privacy: .public)")
            }
            if await verifyRestoredUsage(project: project) { settled.append(project) }
            usageHoldCarry[project] = nil
            // A scheduled pass tells the handler as each project settles, not once at the end:
            // with a large project held for ten minutes the budget must not wait on it to hear
            // about the small ones that landed first. (A direct call leaves that to its caller.)
            if usageVerificationGated { await notifyUsageVerification() }
        }
        return settled
    }

    /// The strict re-measure of one restored account, off the critical path: it lists one
    /// directory, then yields the store actor, so heads, shards and every other call are served
    /// between directories instead of behind a 20-30 s walk (canary 1030).
    ///
    /// Because the store keeps working in between, every mutation it makes meanwhile is recorded
    /// (see ``UsageWalk``) and the ones the walk will not see are applied to the result before it
    /// is installed. A mutation that does not fit discards the walk, and so does the account
    /// being dropped meanwhile.
    ///
    /// Nothing here may do the synchronous work this path exists to avoid. A walk that fails, or
    /// that ``usageVerificationAttempts`` mutations spoil in a row, therefore keeps the restored
    /// account as the answer — no tally of the blob directories, no forgetting that would send
    /// the next read into a launch-style measure — and asks for another deferred pass after a
    /// backoff (see ``usageVerificationWait()``).
    ///
    /// Until the measured account lands, the restored one is what every reader — the budget, the
    /// collector, eviction — is served.
    ///
    /// - Returns: `true` when the project's account was replaced by the measure (or by an empty
    ///   one, for a project whose directory is gone); `false` when it was not — nothing to
    ///   verify, the account was dropped meanwhile, or the walk failed or gave up and the
    ///   restored account stays. ``notifyUsageVerification()`` tells the handler about every way
    ///   out of the restored state.
    func verifyRestoredUsage(project: UUID) async -> Bool {
        for _ in 0..<Self.usageVerificationAttempts {
            let waitedAtStart = usageWaitAccumulated
            await waitForUsageQuiet()
            await waitForLargeProjectWindow(project)
            guard let restored = usageAccounts[project], restored.restoredUnverified,
                  usageWalks[project] == nil
            else { return false }
            let now = Date()
            let walk: UsageWalk
            do {
                guard let started = try beginUsageWalk(project, now: now) else {
                    // The directory is gone: nothing is held.
                    usageAccounts[project] = HydrangeaUsageAccount(measuredAt: now)
                    invalidatePersistedUsage(project)
                    return true
                }
                walk = started
            } catch {
                deferUsageVerification(project, reason: String(describing: error))
                return false
            }
            walk.trackMutations()
            walk.toleratesVanishedDirectories = true
            usageWalks[project] = walk
            let stepHook = usageWalkStepHook
            let chunkEntries = max(1, usageWalkChunkEntries)
            walk.deferredMs = Self.milliseconds(usageWaitAccumulated - waitedAtStart)
                + Self.milliseconds(usageHoldCarry[project] ?? .zero)
            let waitedAtWalkStart = usageWaitAccumulated
            usageWalkPaused = .zero
            var failure: Error?
            do {
                // One step is one chunk: a whole directory, or `chunkEntries` entries of a larger
                // one. Each ends in a checkpoint — a yield of the store actor, a pause while a
                // durability pass or lane apply runs, the launch-window quiet — so a 570k-file
                // walk never holds a cooperative thread for more than a chunk.
                while try walk.step(entryBudget: chunkEntries) {
                    walk.chunks += 1
                    await Task.yield()
                    await pauseUsageWalkWhileBusy()
                    await waitForUsageQuiet()
                    await stepHook?(project, walk.lastListedKey)
                    // Spoiled meanwhile (the account dropped, or a mutation of a directory held
                    // open between chunks): the rest of the walk would be thrown away.
                    if walk.invalidated { break }
                }
            } catch {
                failure = error
            }
            walk.chunks += 1
            walk.pausedMs = Self.milliseconds(usageWaitAccumulated - waitedAtWalkStart)
            walk.end()
            usageWalks[project] = nil
            usageWalkOpenHandlePeak = max(usageWalkOpenHandlePeak, walk.peakOpenHandles)
            guard !walk.invalidated, usageAccounts[project]?.restoredUnverified == true else {
                continue
            }
            if let failure {
                deferUsageVerification(project, reason: String(describing: failure))
                return false
            }
            var measured = walk.finish()
            var consistent = true
            for mutation in walk.mutations {
                consistent = consistent
                    && Self.move(&measured, kind: mutation.kind, from: mutation.old, to: mutation.new)
            }
            guard consistent else { continue }
            walk.logCompleted()
            usageWalkCompletedLines[project] = walk.completionLine
            usageLastWalkMs[project] = max(0, walk.elapsedMs - walk.pausedMs)
            usageReplayedMutationCount += walk.mutations.count
            usageObservedMutationCount += walk.observedMutations
            // An unmeasured placeholder has no restored figures to compare against.
            let line = restored.unmeasured
                ? Self.usageAccountMeasuredDeferredLine(
                    project: project, files: measured.fileCount, bytes: measured.totalBytes)
                : Self.usageAccountVerifiedLine(
                    project: project, restoredBytes: restored.totalBytes,
                    measuredBytes: measured.totalBytes, restoredFiles: restored.fileCount,
                    measuredFiles: measured.fileCount)
            Self.usageWalkLog.notice("\(line, privacy: .public)")
            usageAccounts[project] = measured
            usageMeasurementFailures[project] = nil
            usageFileCountHints[project] = nil
            persistUsageAccount(project)
            return true
        }
        if usageAccounts[project]?.restoredUnverified == true {
            // Mutations kept spoiling the walk. The restored account keeps serving.
            deferUsageVerification(
                project, reason: "\(Self.usageVerificationAttempts) walks spoiled by concurrent mutations")
        }
        return false
    }

    /// A deferred walk that could not settle `project`: the restored account stays, and the next
    /// pass is scheduled after a longer wait.
    private func deferUsageVerification(_ project: UUID, reason: String) {
        usageVerificationFailedRounds += 1
        let line = Self.usageAccountVerificationRetryLine(
            project: project, reason: reason,
            retryInSeconds: Int(usageVerificationWait().components.seconds))
        noteUsageAccount(project, line)
    }

    /// The project a store path belongs to, and the path's components below the project
    /// directory. `nil` for anything outside a project (the store root's own files).
    private func usageLocation(of url: URL) -> (project: UUID, relativePath: [String])? {
        let rootComponents = root.standardizedFileURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.count > rootComponents.count + 1,
              Array(components.prefix(rootComponents.count)) == rootComponents,
              let project = UUID(uuidString: components[rootComponents.count])
        else { return nil }
        return (project, Array(components.dropFirst(rootComponents.count + 1)))
    }

    /// Run one filesystem mutation of the files at `urls` and move the owning projects' usage
    /// accounts by exactly what it changed. Each file is statted before and after — the after
    /// side even when `body` throws, since a failed write or removal may still have changed the
    /// disk — so the account follows what *happened*, not what was intended. A path whose state
    /// cannot be read, or a delta that would drive the account negative, drops the account so the
    /// next query re-measures instead of trusting a figure that no longer adds up.
    ///
    /// Projects with no account yet are not statted at all: their first query walks anyway.
    ///
    /// This is also the one place every file mutation under a project passes through, so it
    /// drops the project's ``strictHeadsMemo`` entry too — for every path the memo's value
    /// depends on (see ``memoDependsOn(relativePath:)``).
    ///
    /// - Parameter newBlob: The caller knows `urls` do not exist yet and are about to be created
    ///   — ``put(_:expectedID:in:kind:)`` returns early for a blob that is already there, so it is
    ///   the only caller that can say so without a stat. A new content-addressed manifest cannot
    ///   change a memo that read no manifests (`StrictHeadsMemo.manifestSensitive == false`), so it
    ///   alone leaves that entry in place; see ``memoDependsOn(relativePath:newBlob:memo:)``.
    @discardableResult
    private func accounted<T>(
        _ urls: URL..., newBlob: Bool = false, body: () throws -> T
    ) rethrows -> T {
        let tracked = urls.compactMap {
            url -> (url: URL, project: UUID, relativePath: [String], kind: HydrangeaUsageAccount.Kind)? in
            guard let location = usageLocation(of: url) else { return nil }
            if Self.memoDependsOn(
                relativePath: location.relativePath, newBlob: newBlob,
                memo: strictHeadsMemo[location.project]),
               strictHeadsMemo.removeValue(forKey: location.project) != nil
            {
                strictHeadsMemoDropKind[location.project] = Self.memoDropKind(
                    relativePath: location.relativePath, newBlob: newBlob)
            }
            guard usageAccounts[location.project] != nil else { return nil }
            return (
                url, location.project, location.relativePath,
                HydrangeaUsageAccount.Kind(relativePath: location.relativePath))
        }
        guard !tracked.isEmpty else { return try body() }
        // The first mutation under a restored account: the persisted file it no longer describes
        // goes first, so no crash can leave the mutation on disk beside it
        // (``invalidateRestoredAccountFile(for:)``).
        for entry in tracked { invalidateRestoredAccountFile(for: entry.project) }
        let before = tracked.map { accountedFileState($0.url) }
        defer {
            for (index, entry) in tracked.enumerated() {
                applyUsageDelta(
                    project: entry.project, relativePath: entry.relativePath, kind: entry.kind,
                    from: before[index], to: accountedFileState(entry.url))
            }
        }
        return try body()
    }

    /// Whether a mutation of the file at `relativePath` (below its project directory) can change
    /// what ``strictHeadsMemo`` holds — and so must drop it.
    ///
    /// The memo is a function of `heads.json`, `retention-roots.json` (both covered by the
    /// fingerprints it is served against, but dropped here too so a failed or interrupted write
    /// never leaves an entry behind) and, *only when* ``StrictHeadsMemo/manifestSensitive``, of the
    /// **manifests** the strict load's writer-lane migration opens: a manifest that appears or is
    /// removed or corrupted can turn a load that succeeded into one that migrates or refuses, and
    /// no fingerprint of the two metadata files says so. So these still drop the memo:
    ///
    /// - `heads.json`, `retention-roots.json`, `heads.evicting.json` (the metadata and the
    ///   eviction parking of them);
    /// - everything under `manifests/` (incl. `quarantine/`) — the migration's input — except the
    ///   one case below;
    /// - any path not named below (unknown is conservative).
    ///
    /// These cannot change a strict load and so leave it alone: everything under `objects/` (shard
    /// blobs, never read by the metadata load), and the top-level `writer-epochs.json`,
    /// `history-branch-index.json`, `usage-account.json`, `holding-ledger.json`. Without this, the
    /// epoch-floor persist and the branch index replace that follow every publish discarded the
    /// entry the publish had just seeded, and the next capture decoded the whole ledger again.
    ///
    /// And one manifest write that does not drop it: a **new** manifest (`newBlob`, a first-time
    /// `manifests/<id>` put) against a memo whose load opened no manifest at all. Manifests are
    /// content-addressed and immutable, so a new one modifies no manifest the load could have read,
    /// and a load that read none cannot be changed by one appearing. Canary 1035: the snapshotter
    /// puts a manifest on every capture, which dropped the entry the previous publish had seeded
    /// and made the next capture's strict read decode `heads.json` and `retention-roots.json`
    /// again (621 ticks in 5 s). A removal, a replacement of an existing file, or a `quarantine/`
    /// move still drops it, and so does any manifest write against a `manifestSensitive` entry.
    private static func memoDependsOn(
        relativePath: [String], newBlob: Bool = false, memo: StrictHeadsMemo? = nil
    ) -> Bool {
        guard let first = relativePath.first else { return true }
        if first == "objects" { return false }
        if first == "manifests", newBlob, relativePath.count == 3, relativePath[1].count == 2,
           let memo, !memo.manifestSensitive
        {
            return false
        }
        guard relativePath.count == 1 else { return true }
        switch first {
        case HydrangeaWriterEpochRecord.fileName, HydrangeaHistoryBranchIndex.fileName,
            usageAccountFileName, "holding-ledger.json":
            return false
        default:
            return true
        }
    }

    /// What to call a memo drop on the next miss's `dropped:<kind>` — the path the mutation hit.
    private static func memoDropKind(relativePath: [String], newBlob: Bool) -> String {
        switch relativePath.first {
        case "heads.json": return "heads"
        case "retention-roots.json": return "ledger"
        case "heads.evicting.json": return "evicting"
        case "manifests":
            if relativePath.count > 1, relativePath[1] == "quarantine" { return "manifestQuarantine" }
            return newBlob ? "manifestPut" : "manifestRemoved"
        default: return "other"
        }
    }

    private func accountedAtomicWrite(
        _ data: Data, to url: URL, kind: HydrangeaShardTempWriteKind = .metadata,
        newBlob: Bool = false
    ) throws {
        try accounted(url, newBlob: newBlob) {
            try Self.atomicWrite(data, to: url, root: root, kind: kind)
        }
    }

    private func accountedWriteHeads(_ data: Data, to url: URL) throws {
        try accounted(url) { try writeHeads(data, url) }
    }

    private func accountedRemove(_ url: URL) throws {
        defer { noteContentRemoved(at: url) }
        try accounted(url) { try removeItem(url) }
    }

    private enum AccountedFileState {
        case absent
        case file(UInt64)
        /// Unreadable, or not a regular file: no delta can be trusted.
        case unknown
    }

    /// `attributesOfItem` rather than URL resource values: those are cached on the URL, and the
    /// whole point here is to see the same path before and after it changed.
    private func accountedFileState(_ url: URL) -> AccountedFileState {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.uint64Value
            else { return .unknown }
            return .file(size)
        } catch {
            return isMissingFileError(error) ? .absent : .unknown
        }
    }

    /// Moves `account` from one state of a file to another. `false` when the figures do not fit
    /// (a removal of something never counted, an overflow, an unreadable state).
    private static func move(
        _ account: inout HydrangeaUsageAccount, kind: HydrangeaUsageAccount.Kind,
        from old: AccountedFileState, to new: AccountedFileState
    ) -> Bool {
        var consistent = true
        switch old {
        case .absent: break
        case .file(let bytes): consistent = consistent && account.remove(bytes, kind: kind)
        case .unknown: consistent = false
        }
        switch new {
        case .absent: break
        case .file(let bytes): consistent = consistent && account.add(bytes, kind: kind)
        case .unknown: consistent = false
        }
        return consistent
    }

    private func applyUsageDelta(
        project: UUID, relativePath: [String], kind: HydrangeaUsageAccount.Kind,
        from old: AccountedFileState, to new: AccountedFileState
    ) {
        guard var account = usageAccounts[project] else { return }
        // An unmeasured placeholder holds no figures to move (a removal of a file it never counted
        // would not fit and drop it): the mutation is recorded for the walk in flight, which
        // applies it to what it measures, and nothing is marked for writing.
        if account.unmeasured {
            usageWalks[project]?.record(relativePath: relativePath, kind: kind, from: old, to: new)
            return
        }
        guard Self.move(&account, kind: kind, from: old, to: new) else {
            usageAccounts[project] = nil
            invalidatePersistedUsage(project)
            return
        }
        usageAccounts[project] = account
        usageWalks[project]?.record(relativePath: relativePath, kind: kind, from: old, to: new)
        markUsageDirty(project)
    }

    private func projectDirectoryExists(_ project: UUID) throws -> Bool {
        do {
            let values = try projectDir(project).resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                throw HydrangeaStoreError.io("project path is not a directory")
            }
            return true
        } catch {
            if isMissingFileError(error) { return false }
            throw error
        }
    }

    private func loadOptionalDataStrict(from url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch {
            if isMissingFileError(error) { return nil }
            throw error
        }
    }

    // MARK: - Verified blob IO

    private func put(
        _ ciphertext: Data, expectedID: String, in dir: URL, kind: HydrangeaShardTempWriteKind
    ) throws {
        let actual = HydrangeaCrypto.blobID(ciphertext)
        guard actual == expectedID else {
            throw HydrangeaStoreError.idMismatch(expected: expectedID, actual: actual)
        }
        let dst = blobURL(expectedID, in: dir)
        if FileManager.default.fileExists(atPath: dst.path) { return }  // idempotent
        try accountedAtomicWrite(ciphertext, to: dst, kind: kind, newBlob: true)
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
        noteContentRemoved(at: url)
        accounted(url, dst) {
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.moveItem(at: url, to: dst)
        }
    }

    /// Checked temp + fsync + `rename(2)` + parent fsync via `HydrangeaDurableFileWriter` (its
    /// header documents the process-death vs power-loss guarantees and the Windows contract).
    ///
    /// Throws `HydrangeaDurableFileWriter.Failure` unwrapped: its `outcome` is the caller's
    /// reconcile signal. `.destinationUnchanged` means the previous file is intact;
    /// `.publishedDurabilityUncertain` means the rename happened, so the new bytes ARE the
    /// destination — a caller holding a cached view of `url` must drop it, never assume nothing
    /// changed (`accounted` re-reads the on-disk size after the write for the same reason).
    ///
    /// O2: the write holds the shared maintenance lock and records the temp's owner
    /// (`HydrangeaShardTempWriteScope`), so ``sweepStaleTemps(policy:now:)`` can prove a stranded
    /// temp is nobody's work in progress. The writer and the `.tmp-` shape are unchanged.
    private static func atomicWrite(
        _ data: Data, to url: URL, root: URL, kind: HydrangeaShardTempWriteKind = .metadata
    ) throws {
        let scope = HydrangeaShardTempWriteScope(root: root, kind: kind)
        defer { scope.finish() }
        try HydrangeaDurableFileWriter.write(data, to: url, io: scope.instrumented(.system))
    }

    /// Bounded, ownership-safe removal of `.tmp-*` files stranded by a writer killed between
    /// creating its temp and the `rename(2)` (incident S4, brief O2). Never run implicitly: the
    /// caller picks when. Removes only recognised temps that are older than the policy's age and
    /// provably unowned — see `HydrangeaShardTempMaintenance.swift` for the protocol and the
    /// residual race. Returns what it reclaimed and why it kept the rest; a `truncated` report
    /// means a bound was hit and another pass continues the work.
    public func sweepStaleTemps(
        policy: HydrangeaShardTempSweepPolicy = HydrangeaShardTempSweepPolicy(),
        now: Date = Date()
    ) -> HydrangeaShardTempSweepReport {
        sweepStaleTemps(policy: policy, hooks: HydrangeaShardTempMaintenance.Hooks(now: { now }))
    }

    func sweepStaleTemps(
        policy: HydrangeaShardTempSweepPolicy, hooks: HydrangeaShardTempMaintenance.Hooks
    ) -> HydrangeaShardTempSweepReport {
        let report = HydrangeaShardTempMaintenance.sweep(root: root, policy: policy, hooks: hooks)
        // Removed temps were counted in the project's total bytes; re-measure rather than guess.
        for project in report.projectsAffected { forgetUsage(project) }
        return report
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

    private func holdingLedgerURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("holding-ledger.json")
    }

    private func evictingHeadsURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("heads.evicting.json")
    }

    private func writerEpochsURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent(HydrangeaWriterEpochRecord.fileName)
    }

    private func evictionHistoryURL() -> URL {
        root.appendingPathComponent("eviction-history.json")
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

    private func validateWriterDeviceID(_ writerDeviceID: String) throws {
        guard !writerDeviceID.isEmpty else {
            throw HydrangeaStoreError.io("writer device ID is empty")
        }
    }

    private func loadWriterEpochsStrict(
        _ project: UUID
    ) throws -> [String: HydrangeaWriterEpochRecord] {
        let data: Data
        do {
            data = try Data(contentsOf: writerEpochsURL(project))
        } catch {
            if isMissingFileError(error) { return [:] }
            throw error
        }
        let list = try JSONDecoder().decode([HydrangeaWriterEpochRecord].self, from: data)
        var records: [String: HydrangeaWriterEpochRecord] = [:]
        for record in list {
            guard record.projectUUID == project, !record.writerDeviceID.isEmpty,
                  record.ownerGeneration >= 1
            else {
                throw HydrangeaStoreError.io(
                    "writer-epochs.json contains an invalid record")
            }
            guard records[record.writerDeviceID] == nil else {
                throw HydrangeaStoreError.io(
                    "writer-epochs.json contains a duplicate writer")
            }
            records[record.writerDeviceID] = record
        }
        return records
    }

    private func persistWriterEpochs(
        _ records: [String: HydrangeaWriterEpochRecord], projectUUID: UUID
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let sorted = records.values.sorted {
            if $0.projectUUID != $1.projectUUID {
                return $0.projectUUID.uuidString < $1.projectUUID.uuidString
            }
            return $0.writerDeviceID < $1.writerDeviceID
        }
        try accountedAtomicWrite(try encoder.encode(sorted), to: writerEpochsURL(projectUUID))
    }

    private func headsURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("heads.json")
    }

    private func loadHeads(_ uuid: UUID) -> [HydrangeaStoredHeadKey: HydrangeaHead] {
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
        _ uuid: UUID, prospectiveHead: HydrangeaHead? = nil
    ) throws -> [HydrangeaStoredHeadKey: HydrangeaHead] {
        try loadStrictMetadata(uuid, prospectiveHead: prospectiveHead, consultMemo: true).heads
    }

    /// One strict metadata snapshot: `heads.json` read once, and `retention-roots.json` read at
    /// most once — by the migration when it needs the ledger, otherwise lazily by the caller.
    private struct StrictMetadataRead {
        var heads: [HydrangeaStoredHeadKey: HydrangeaHead]
        /// nil when this read did not need the ledger (and so did not read it).
        var ledger: RetentionLedgerState?
        var projectKey: HydrangeaCrypto.ProjectKey?
        /// The legacy writer-lane migration is due but was not performed (`migrate: false`).
        var migrationPending = false
    }

    /// The single-call transaction snapshot: a fresh strict read of both files, except for a head
    /// *publication* whose files are provably the ones a strict-heads memo entry stands for
    /// (``publicationSnapshotFromMemo(_:prospectiveHead:)``, 1037 E). GC, retirement, eviction,
    /// adoption and reconciliation never pass `publication` and so always read the files.
    ///
    /// - Parameter knownLedger: A strict ledger read the caller has just made, used instead of a
    ///   second read of the same file. A caller that has one never gets the memo.
    /// - Parameter publication: The caller is ``publishOne(_:)``: the memo may serve the snapshot.
    private func openMetadataTransaction(
        _ uuid: UUID, prospectiveHead: HydrangeaHead? = nil,
        knownLedger: RetentionLedgerState? = nil, publication: Bool = false
    ) throws -> HydrangeaShardMetadataTransaction {
        if publication, knownLedger == nil,
           let served = publicationSnapshotFromMemo(uuid, prospectiveHead: prospectiveHead)
        {
            return served
        }
        let read = try loadStrictMetadata(
            uuid, prospectiveHead: prospectiveHead, consultMemo: false, knownLedger: knownLedger)
        return HydrangeaShardMetadataTransaction(
            projectUUID: uuid, projectKey: read.projectKey, heads: read.heads,
            ledger: read.ledger ?? knownLedger ?? retentionLedgerState(uuid))
    }

    /// A batch snapshot, or nil when the project's metadata still needs the legacy migration —
    /// which the single-call path performs (and writes) inside its own load, so a batch must not
    /// fold anything on top of it.
    private func openBatchTransaction(
        _ uuid: UUID, prospectiveHead: HydrangeaHead?
    ) throws -> HydrangeaShardMetadataTransaction? {
        // A memo entry is only ever eligible for metadata with nothing left to migrate, so a
        // served snapshot is exactly the non-nil answer the strict branch below would give.
        if let served = publicationSnapshotFromMemo(uuid, prospectiveHead: prospectiveHead) {
            return served
        }
        let read = try loadStrictMetadata(
            uuid, prospectiveHead: prospectiveHead, consultMemo: false, migrate: false)
        guard !read.migrationPending else { return nil }
        let ledger = read.ledger ?? retentionLedgerState(uuid)
        guard !HydrangeaShardMetadataTransaction.requiresLegacyMigration(ledger.ledger) else {
            return nil
        }
        return HydrangeaShardMetadataTransaction(
            projectUUID: uuid, projectKey: read.projectKey, heads: read.heads, ledger: ledger)
    }

    /// A publication snapshot built from the project's strict-heads memo entry instead of a decode
    /// of `heads.json` and `retention-roots.json`, or nil — and then the caller reads both files
    /// exactly as before. 1037 E: Canary 1036 spent 0.27 core in the open of every history advance
    /// decoding two files the previous commit had just written and seeded.
    ///
    /// Served only when all of these hold, each re-checked now, at open:
    /// - Both files fingerprint (device, inode, size, mtime) exactly as the entry recorded. Every
    ///   write this store makes is a rename, so any rewrite — ours or another process's — changes
    ///   the inode; our own failed or interrupted writes dropped the entry before they began
    ///   (``accounted(_:body:)``), and a commit re-seeds only after every write returned.
    /// - The entry holds the ledger the ledger file stands for, or there is no ledger file. An
    ///   entry that never held it (a read that did not need it) is not completed by a partial
    ///   read here: the strict path runs, and its commit seeds an entry that does hold it.
    /// - Same project key; nothing a strict load would migrate (`manifestSensitive == false`, no
    ///   keyless writer-lane page); no eviction pending.
    /// - The strict load's one remaining check — the writer-lane link check over the heads plus the
    ///   prospective head — passes against the entry. If it throws, nothing is served and the
    ///   strict path reproduces (or disproves) the refusal from the files themselves.
    ///
    /// Why this is still sound mutation authority: the strict path's guarantee was never "no other
    /// writer" (there is no cross-process lock) but "the transaction starts from what the files
    /// held when it opened". A fingerprint equal to the one taken right after our own rename names
    /// the same file, unrewritten, so its content is the entry's. The window between this open and
    /// the commit's rename is the same synchronous one the strict path has.
    private func publicationSnapshotFromMemo(
        _ uuid: UUID, prospectiveHead: HydrangeaHead?
    ) -> HydrangeaShardMetadataTransaction? {
        guard pendingEvictions[uuid] == nil, let memo = strictHeadsMemo[uuid],
              !memo.manifestSensitive
        else { return nil }
        let projectKey = keyProvider(uuid)
        guard memo.projectKey == projectKey,
              let headsFile = fileFingerprint(headsURL(uuid)), headsFile == memo.headsFile,
              let ledgerFile = fileFingerprint(retentionLedgerURL(uuid)),
              ledgerFile == memo.ledgerFile
        else { return nil }
        let ledger: RetentionLedgerState
        if let held = memo.ledger {
            ledger = .present(held)
        } else if ledgerFile == .absent {
            ledger = .absent
        } else {
            return nil
        }
        guard !HydrangeaShardMetadataTransaction.requiresLegacyMigration(ledger.ledger) else {
            return nil
        }
        let transaction = HydrangeaShardMetadataTransaction(
            projectUUID: uuid, projectKey: projectKey, heads: memo.heads, ledger: ledger)
        var overlay: (key: HydrangeaStoredHeadKey, value: HydrangeaHead)?
        if let prospectiveHead,
           HydrangeaStoredHeadKey.isWriterDiscriminated(prospectiveHead.key)
        {
            overlay = (HydrangeaStoredHeadKey(head: prospectiveHead), prospectiveHead)
        }
        if overlay != nil || transaction.hasWriterDiscriminatedHeads, let present = ledger.ledger {
            // With no keyless page nothing is rewritten here (and no manifest opened); only the
            // refusals matter, exactly as in ``revalidateLoad(for:in:)``.
            do {
                _ = try migratedRetentionLedger(
                    present, heads: memo.heads, overlaying: overlay, project: uuid,
                    projectKey: projectKey)
            } catch {
                return nil
            }
        }
        // What the commit's seed compares against — the stat above, taken before anything is read.
        transactionSnapshotFingerprints[uuid] = TransactionSnapshotFingerprints(
            headsFile: headsFile, ledgerFile: ledgerFile)
        metadataCounters.memoSnapshots += 1
        HydrangeaStrictHeadsMemoStats.recordHeads(memoSnapshots: 1)
        return transaction
    }

    /// What a fresh strict load would check for this publication, run against the batch's
    /// working state instead of the files: an unreadable ledger fails a load that needs it, and
    /// the migration's lane-link check runs over the working heads plus the prospective head.
    /// `openBatchTransaction` and the batch's legacy-page close guarantee the migration itself
    /// has nothing to rewrite, so only its refusals matter here.
    private func revalidateLoad(
        for prepared: PreparedPublication, in transaction: HydrangeaShardMetadataTransaction
    ) throws {
        var prospectiveDiscriminated = false
        if let prospective = prepared.prospectiveHead {
            prospectiveDiscriminated = HydrangeaStoredHeadKey.isWriterDiscriminated(prospective.key)
        }
        guard transaction.hasWriterDiscriminatedHeads || prospectiveDiscriminated else { return }
        switch transaction.ledger {
        case .absent:
            return
        case .unreadable(let error):
            throw error
        case .present(let ledger):
            // The prospective head is overlaid rather than inserted, so the working map is never
            // copied per publication.
            var overlay: (key: HydrangeaStoredHeadKey, value: HydrangeaHead)?
            if prospectiveDiscriminated, let prospective = prepared.prospectiveHead {
                overlay = (HydrangeaStoredHeadKey(head: prospective), prospective)
            }
            _ = try migratedRetentionLedger(
                ledger, heads: transaction.heads, overlaying: overlay,
                project: transaction.projectUUID, projectKey: transaction.projectKey)
        }
    }

    private func loadStrictMetadata(
        _ uuid: UUID, prospectiveHead: HydrangeaHead?, consultMemo: Bool,
        knownLedger: RetentionLedgerState? = nil, migrate: Bool = true
    ) throws -> StrictMetadataRead {
        // Statted before reading, so a file that changes mid-load leaves a memo that no longer
        // matches and the next call reloads. A prospective head feeds the migration, so a load
        // that carries one is neither answered from nor recorded in the memo.
        let projectKey = keyProvider(uuid)
        let headsFile = fileFingerprint(headsURL(uuid))
        let ledgerFile = fileFingerprint(retentionLedgerURL(uuid))
        if !consultMemo {
            // A transaction snapshot: remember what it was statted against, for the commit's seed.
            // Not with a caller-supplied ledger — that read happened *before* this stat, so the
            // fingerprint would not vouch for it.
            if knownLedger == nil, let headsFile, let ledgerFile {
                transactionSnapshotFingerprints[uuid] = TransactionSnapshotFingerprints(
                    headsFile: headsFile, ledgerFile: ledgerFile)
            } else {
                transactionSnapshotFingerprints[uuid] = nil
            }
        }
        // Why this memo-eligible load is not answered from the memo, counted once the load ends
        // (`migrationNeeded` replaces the lookup's reason when the decode finds a migration, so
        // the reasons stay one per miss). Mutating loads and prospective-head loads never count.
        var missReason: String?
        defer { if let missReason { noteStrictHeadsMemoMiss(project: uuid, reason: missReason) } }
        if consultMemo, prospectiveHead == nil {
            if let memo = strictHeadsMemo[uuid] {
                if let headsFile, let ledgerFile,
                   memo.headsFile == headsFile, memo.ledgerFile == ledgerFile,
                   memo.projectKey == projectKey
                {
                    return StrictMetadataRead(heads: memo.heads, ledger: nil, projectKey: projectKey)
                }
                missReason = memo.headsFile != headsFile
                    ? "fingerprint:heads"
                    : memo.ledgerFile != ledgerFile ? "fingerprint:ledger" : "key"
            } else {
                missReason = strictHeadsMemoDropKind.removeValue(forKey: uuid)
                    .map { "dropped:\($0)" } ?? "noEntry"
            }
        }
        func remembered(
            _ heads: [HydrangeaStoredHeadKey: HydrangeaHead],
            ledger: RetentionLedgerState? = nil
        ) -> StrictMetadataRead {
            if prospectiveHead == nil, let headsFile, let ledgerFile {
                // Only a ledger this load decoded itself, after the stat above: a caller-supplied
                // one was read before it, so the fingerprint would not vouch for it.
                var heldLedger: HydrangeaRetentionLedger?
                if knownLedger == nil, case .present(let present)? = ledger {
                    heldLedger = present
                }
                strictHeadsMemo[uuid] = StrictHeadsMemo(
                    heads: heads, headsFile: headsFile, ledgerFile: ledgerFile,
                    projectKey: projectKey, ledger: heldLedger,
                    manifestSensitive: StrictHeadsMemo.readsManifests(
                        heads: heads, ledger: ledger?.ledger, projectKey: projectKey))
                strictHeadsMemoDropKind[uuid] = nil
            }
            return StrictMetadataRead(heads: heads, ledger: ledger, projectKey: projectKey)
        }

        let data: Data
        do {
            data = try Data(contentsOf: headsURL(uuid))
        } catch {
            if isMissingFileError(error) { return remembered([:]) }
            throw error
        }
        metadataCounters.strictHeadsReads += 1
        strictHeadsDecodeCount += 1
        let decoded = try decodeHeadsResult(data, project: uuid, projectKey: projectKey)
        // The ledger migration is allowed to read the head the caller is *about* to make durable,
        // because an incoming head often carries the only proof of a legacy page's lane. It is
        // never allowed to *persist* it: only `decoded.heads` is written below, so a tear between
        // the two writes leaves a ledger whose lane is named after a head that never landed.
        // That is the safe direction and it converges — the named page pins the same roots the
        // unknown one did, and the next load re-derives the migration from whatever heads.json
        // actually holds. See `failedLegacyMigrationHeadWriteLeavesOnlyTheWriterLedgerAhead`.
        // The prospective head is overlaid on the decoded map rather than inserted into a copy of
        // it: a copy of a large map per publication is exactly the churn this load must not add.
        var overlay: (key: HydrangeaStoredHeadKey, value: HydrangeaHead)?
        if let prospectiveHead,
           HydrangeaStoredHeadKey.isWriterDiscriminated(prospectiveHead.key)
        {
            overlay = (HydrangeaStoredHeadKey(head: prospectiveHead), prospectiveHead)
        }
        let hasWriterDiscriminatedHeads = overlay != nil
            || decoded.heads.keys.contains {
                HydrangeaStoredHeadKey.isWriterDiscriminated($0.streamKey)
            }
        guard hasWriterDiscriminatedHeads else { return remembered(decoded.heads) }
        let existingLedger: HydrangeaRetentionLedger?
        switch knownLedger {
        case .some(.absent): existingLedger = nil
        case .some(.present(let ledger)): existingLedger = ledger
        case .some(.unreadable(let error)): throw error
        case nil: existingLedger = try loadRetentionLedgerStrict(uuid)
        }
        let existingState: RetentionLedgerState = existingLedger.map { .present($0) } ?? .absent
        let migratedLedger = try migratedRetentionLedger(
            existingLedger, heads: decoded.heads, overlaying: overlay, project: uuid,
            projectKey: projectKey)
        let ledgerMigrated = migratedLedger != existingLedger
        guard decoded.needsRewrite || ledgerMigrated else {
            return remembered(decoded.heads, ledger: existingState)
        }
        if missReason != nil { missReason = "migrationNeeded" }
        guard migrate else {
            return StrictMetadataRead(
                heads: decoded.heads, ledger: existingState, projectKey: projectKey,
                migrationPending: true)
        }

        do {
            // Ledger first, heads second — Stage 2a's additive order. A tear here can only leave
            // the ledger ahead of the heads, which over-pins; the reverse would leave a migrated
            // head whose roots are still filed under the unknown lane, which under-pins. Each file
            // is written only when the migration actually changed it.
            if ledgerMigrated, let migratedLedger {
                try persistRetentionLedger(migratedLedger.normalized(), projectUUID: uuid)
            } else if existingLedger != nil {
                metadataCounters.skippedLedgerWrites += 1
            }
            if decoded.needsRewrite {
                try persistHeads(decoded.heads, projectUUID: uuid)
            } else {
                metadataCounters.skippedHeadsWrites += 1
            }
        } catch {
            headsCache[uuid] = nil
            retentionLedgerCache[uuid] = nil
            throw error
        }
        headsCache[uuid] = decoded.heads
        if let migratedLedger { retentionLedgerCache[uuid] = migratedLedger.normalized() }
        // The snapshot is what is now on disk: the migrated canonical bytes, or the untouched
        // file when only the heads needed rewriting.
        let durableLedger = ledgerMigrated ? migratedLedger?.normalized() : existingLedger
        return StrictMetadataRead(
            heads: decoded.heads, ledger: durableLedger.map { .present($0) } ?? .absent,
            projectKey: projectKey)
    }

    private struct DecodedHeadsResult {
        var heads: [HydrangeaStoredHeadKey: HydrangeaHead]
        var needsRewrite: Bool
    }

    private struct StrictHeadsMemo {
        var heads: [HydrangeaStoredHeadKey: HydrangeaHead]
        var headsFile: FileFingerprint
        var ledgerFile: FileFingerprint
        var projectKey: HydrangeaCrypto.ProjectKey?
        /// The ledger `ledgerFile` stood for, when the entry's writer had it in hand (a commit's
        /// seed, a strict load that decoded it, or an `ensureRetentionLedger` miss). Served only
        /// to `ensureRetentionLedger`, and only while the file still fingerprints as `ledgerFile`.
        var ledger: HydrangeaRetentionLedger?
        /// Whether the load this entry stands for could have opened a manifest: it had the
        /// project key and a keyless writer-discriminated ledger page or head, which is the only
        /// thing the strict load's writer-lane migration opens manifests for. Such an entry also
        /// depends on manifests *appearing* (a stamp manifest that was absent may now prove the
        /// page's lane), so every manifest write drops it. An entry that read none is unaffected
        /// by a new immutable manifest (``memoDependsOn(relativePath:newBlob:memo:)``).
        ///
        /// Defaults to `true`, the conservative answer: an entry built without saying keeps the
        /// old behaviour (any `manifests/` write drops it). Only ``readsManifests`` and the
        /// commit's seed — which refuses a keyless page or head outright — say `false`.
        var manifestSensitive = true

        static func readsManifests(
            heads: [HydrangeaStoredHeadKey: HydrangeaHead], ledger: HydrangeaRetentionLedger?,
            projectKey: HydrangeaCrypto.ProjectKey?
        ) -> Bool {
            guard projectKey != nil else { return false }
            if HydrangeaShardMetadataTransaction.requiresLegacyMigration(ledger) { return true }
            return heads.contains { storedKey, head in
                HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey)
                    && head.ownerDeviceID == nil
            }
        }
    }

    /// Counts one memo-eligible strict load that was not answered from the memo, and logs it at
    /// `.debug` at most once per reason per 30 s (an idle host loads many times a minute).
    private func noteStrictHeadsMemoMiss(project: UUID, reason: String) {
        metadataCounters.missBy[reason, default: 0] += 1
        HydrangeaStrictHeadsMemoStats.record(reason)
        let now = ContinuousClock.now
        if let last = strictHeadsMissLastLogged[reason], now - last < .seconds(30) { return }
        strictHeadsMissLastLogged[reason] = now
        Self.strictHeadsMemoLog.debug(
            "strict heads memo miss: project=\(project.uuidString, privacy: .public) reason=\(reason, privacy: .public)"
        )
    }

    private struct TransactionSnapshotFingerprints {
        var headsFile: FileFingerprint
        var ledgerFile: FileFingerprint
    }

    /// Enough of a file's identity to tell that it changed without reading it. Every write this
    /// store makes is a rename onto the path, which always changes the inode.
    private enum FileFingerprint: Equatable {
        case absent
        case file(device: UInt64, inode: UInt64, size: UInt64, modified: Date)
    }

    /// nil when the file's state cannot be read: such a load is never memoised.
    private func fileFingerprint(_ url: URL) -> FileFingerprint? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  let modified = attributes[.modificationDate] as? Date
            else { return nil }
            return .file(device: device, inode: inode, size: size, modified: modified)
        } catch {
            return isMissingFileError(error) ? .absent : nil
        }
    }

    private func decodeHeads(
        _ data: Data, project uuid: UUID
    ) throws -> [HydrangeaStoredHeadKey: HydrangeaHead] {
        try decodeHeadsResult(data, project: uuid, projectKey: keyProvider(uuid)).heads
    }

    /// - Parameter projectKey: The caller's single read of the key, so one load never asks the
    ///   provider — which reads key custody — more than once.
    private func decodeHeadsResult(
        _ data: Data, project uuid: UUID, projectKey: HydrangeaCrypto.ProjectKey?
    ) throws -> DecodedHeadsResult {
        let list = try JSONDecoder().decode([HydrangeaHead].self, from: data)
        var map: [HydrangeaStoredHeadKey: HydrangeaHead] = [:]
        var needsRewrite = false
        for original in list {
            var head = original
            guard head.key.projectUUID == uuid else {
                throw HydrangeaStoreError.io("heads.json contains another project")
            }
            try Self.validateStoredHeadFields(head)
            if HydrangeaStoredHeadKey.isWriterDiscriminated(head.key), head.ownerDeviceID == nil,
               let projectKey
            {
                let manifest = try migrationManifest(
                    id: head.manifestID, project: uuid, crypto: HydrangeaCrypto(projectKey: projectKey))
                guard manifest.stream == head.key.stream,
                      manifest.sessionID == head.key.sessionID,
                      manifest.ownerGeneration == head.ownerGeneration,
                      manifest.snapshotSeq == head.snapshotSeq,
                      !manifest.ownerDeviceID.isEmpty,
                      (manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1)
                else {
                    throw HydrangeaStoreError.io(
                        "heads.json legacy writer does not match its manifest")
                }
                head = HydrangeaHead(
                    key: head.key, manifestID: head.manifestID,
                    ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                    keyMissing: head.keyMissing, retention: head.retention,
                    ownerDeviceID: manifest.ownerDeviceID,
                    keyGeneration: manifest.keyGeneration)
                needsRewrite = true
            }
            let storedKey = HydrangeaStoredHeadKey(head: head)
            guard map[storedKey] == nil else {
                throw HydrangeaStoreError.io("heads.json contains a duplicate stored head key")
            }
            map[storedKey] = head
        }
        return DecodedHeadsResult(heads: map, needsRewrite: needsRewrite)
    }

    private func garbageCollectionHeads(
        _ uuid: UUID
    ) -> [HydrangeaStoredHeadKey: HydrangeaHead]? {
        try? loadHeadsStrict(uuid)
    }

    private static func validateStoredHeadFields(
        _ head: HydrangeaHead, allowDuplicateRetentionRoots: Bool = false
    ) throws {
        guard !head.manifestID.isEmpty, head.ownerGeneration >= 1, head.snapshotSeq >= 1,
              (head.keyGeneration ?? 1) >= 1,
              head.ownerDeviceID.map({ !$0.isEmpty }) ?? true,
              head.key.sessionID.map({ !$0.isEmpty }) ?? true
        else { throw HydrangeaStoreError.io("heads.json contains an invalid head") }
        if let retention = head.retention {
            var roots = Set<String>()
            for root in retention.retainedRestoreRoots {
                let inserted = roots.insert(root.manifestID).inserted
                guard !root.manifestID.isEmpty, root.ownerGeneration >= 1,
                      root.snapshotSeq >= 1, inserted || allowDuplicateRetentionRoots
                else {
                    throw HydrangeaStoreError.io(
                        "heads.json contains an invalid retained root")
                }
            }
        }
    }

    private func migrationManifest(
        id: String, project: UUID, crypto: HydrangeaCrypto
    ) throws -> HydrangeaManifest {
        let url = blobURL(id, in: manifestsDir(project))
        let blob = try Data(contentsOf: url)
        guard HydrangeaCrypto.blobID(blob) == id else {
            throw HydrangeaStoreError.io("heads.json legacy writer manifest is corrupt")
        }
        let manifest = try HydrangeaManifest.open(blob, with: crypto)
        guard manifest.project.uuid == project else {
            throw HydrangeaStoreError.io("heads.json legacy writer manifest has another project")
        }
        return manifest
    }

    /// Decide a project-content head's writer lane *before* anything durable keys off it.
    ///
    /// A member that predates writer lanes advertises its project head with no `ownerDeviceID`,
    /// and storing that head as it arrived opens a second, keyless lane beside the writer's named
    /// one. Both are then durable in the same file, and the next key-bearing load migrates the
    /// keyless entry onto the owner its manifest names, collides with the lane already there, and
    /// throws `heads.json contains a duplicate stored head key` for good — a brick that
    /// ``writerHeads(projectUUID:)`` then hides behind an empty result.
    ///
    /// So the lane is proven here, on the way in. With the project key available the head's own
    /// manifest is opened and the head is rewritten to the `ownerDeviceID` (and key generation)
    /// sealed inside it — the same proof ``decodeHeadsResult(_:project:)`` applies to a durable
    /// legacy entry, applied one write earlier. A head whose manifest is absent, corrupt, or
    /// disagrees is refused rather than stored: it is precisely the entry that would brick the
    /// next strict load. Without the key nothing local can prove a lane, so the head is returned
    /// untouched for the unknown lane — see ``refuseUnprovableUnknownLane(_:in:)``.
    private func laneResolvedHead(_ head: HydrangeaHead) throws -> HydrangeaHead {
        guard HydrangeaStoredHeadKey.isWriterDiscriminated(head.key), head.ownerDeviceID == nil,
              let projectKey = keyProvider(head.key.projectUUID)
        else { return head }
        let manifest: HydrangeaManifest
        do {
            manifest = try migrationManifest(
                id: head.manifestID, project: head.key.projectUUID,
                crypto: HydrangeaCrypto(projectKey: projectKey))
        } catch {
            if isMissingFileError(error) {
                throw HydrangeaStoreError.io(
                    "legacy project head has no local manifest to prove its writer")
            }
            throw error
        }
        guard manifest.stream == head.key.stream,
              manifest.sessionID == head.key.sessionID,
              manifest.ownerGeneration == head.ownerGeneration,
              manifest.snapshotSeq == head.snapshotSeq,
              !manifest.ownerDeviceID.isEmpty,
              (manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1)
        else {
            throw HydrangeaStoreError.io("legacy project head does not match its manifest")
        }
        return HydrangeaHead(
            key: head.key, manifestID: head.manifestID,
            ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
            keyMissing: head.keyMissing, retention: head.retention,
            ownerDeviceID: manifest.ownerDeviceID, keyGeneration: manifest.keyGeneration)
    }

    /// The unknown lane holds a project-content head this store cannot attribute — a separately
    /// rooted fact, never merged into a named lane. It may only take a head no named lane already
    /// holds: a named lane carrying this very manifest is the *same* fact under its proven
    /// writer, so admitting the keyless copy beside it would store one head twice and leave the
    /// pair a later key-bearing load must migrate into a duplicate stored key. Refused as stale
    /// against the lane that already proved itself.
    private static func refuseUnprovableUnknownLane(
        _ head: HydrangeaHead, in heads: [HydrangeaStoredHeadKey: HydrangeaHead]
    ) throws {
        guard HydrangeaStoredHeadKey.isWriterDiscriminated(head.key), head.ownerDeviceID == nil
        else { return }
        guard let named = heads.first(where: {
            $0.key.streamKey == head.key && $0.key.writerDeviceID != nil
                && $0.value.manifestID == head.manifestID
        })?.value else { return }
        throw HydrangeaStoreError.staleHead(current: named, attempted: head)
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

    private func encodedHeads(
        _ heads: [HydrangeaStoredHeadKey: HydrangeaHead]
    ) throws -> Data {
        try Self.fullyEncodedHeads(heads)
    }

    /// The canonical `heads.json` bytes, encoded whole: every head, sorted by stored key, as one
    /// compact `.sortedKeys` JSON array. The reference the incremental encoder must equal byte for
    /// byte (`HydrangeaShardStoreCoalescingTests`).
    static func fullyEncodedHeads(
        _ heads: [HydrangeaStoredHeadKey: HydrangeaHead]
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(heads.sorted(by: Self.headEntrySort).map(\.value))
    }

    /// What ``headsEncodingCache`` holds for one project.
    private struct HeadsEncodingCache {
        /// The stored keys in the order they were written — a function of the key set alone
        /// (``headEntrySort`` only breaks ties on equal keys, which a map cannot hold).
        var order: [HydrangeaStoredHeadKey]
        /// Each entry's encoded bytes, with the head they were encoded from.
        var entries: [HydrangeaStoredHeadKey: HeadEntryEncoding]
        /// ``encodingCacheClock`` at the last use: least recently used is evicted first.
        var lastUse: UInt64
    }

    /// One `heads.json` entry's bytes — a slice of the whole file the last write produced, so the
    /// cache holds one copy of the file, not two — with the head they encode and, for a head that
    /// carries retained roots, that list encoded element by element (Canary 1040).
    private struct HeadEntryEncoding {
        var head: HydrangeaHead
        var bytes: Data
        /// `retention.retainedRestoreRoots`, element by element, and where its `[` sits in
        /// `bytes`; nil for a head without roots (or the whole-entry fallback).
        var roots: EncodedJSONArray<HydrangeaRetainedRestoreRoot>?
        var rootsOffset: Int
    }

    /// The empty root list in a head's shell, where the real list's bytes are spliced. Keys are
    /// sorted, so `"retainedRestoreRootsDigest"` cannot match it (its next byte is `D`, not `"`),
    /// and a quote inside a string value is always escaped.
    private static let retainedRootsMarker = Data("\"retainedRestoreRoots\":[]".utf8)

    /// ``fullyEncodedHeads(_:)``, byte for byte, re-encoding only the entries whose head differs
    /// from the one the project's last heads write encoded (1037 E: Canary 1036 spent 0.05 core
    /// re-encoding every head of a large `heads.json` per history advance).
    ///
    /// The array form is what makes this exact: a compact `JSONEncoder` array is `[`, the elements'
    /// own encodings joined by `,`, then `]`, and each element's encoding is independent of its
    /// neighbours. The sort is skipped too while the key set is unchanged (the common advance moves
    /// an existing stream). Nothing here depends on disk state, so no failure can make it stale.
    ///
    /// Canary 1040: the head that does change on a worktree checkpoint is the one that carries the
    /// lane's whole retained-root list — one root longer per checkpoint, tens of thousands on a
    /// long-lived lane — and re-encoding it whole was 162 of the 599 `publishOne` samples. Such an
    /// entry is now its small shell (the head with an empty list) encoded fresh, with the list
    /// spliced in from ``incrementalArray(_:previous:encoder:)``: only the roots that differ
    /// from the cached list are encoded (one, for an ordinary checkpoint).
    ///
    /// Internal (not private) only so the byte-identity tests can drive add/update/remove
    /// sequences the public publication API cannot produce.
    func encodedHeads(
        _ heads: [HydrangeaStoredHeadKey: HydrangeaHead], projectUUID: UUID
    ) throws -> Data {
        let cached = headsEncodingCache.removeValue(forKey: projectUUID)
        encodingCacheClock &+= 1
        let order: [HydrangeaStoredHeadKey]
        if let cached, cached.order.count == heads.count,
           cached.order.allSatisfy({ heads[$0] != nil })
        {
            order = cached.order
        } else {
            order = heads.sorted(by: Self.headEntrySort).map(\.key)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var placed: [(key: HydrangeaStoredHeadKey, entry: HeadEntryEncoding, start: Int)] = []
        placed.reserveCapacity(order.count)
        var data = Data()
        data.append(UInt8(ascii: "["))
        var encodedCount = 0
        var reusedCount = 0
        var rootsEncoded = 0
        var rootsReused = 0
        for key in order {
            guard let head = heads[key] else { continue }
            let previous = cached?.entries[key]
            let entry: HeadEntryEncoding
            if let previous, previous.head == head {
                entry = previous
                reusedCount += 1
            } else {
                let fresh = try Self.encodedHeadEntry(head, previous: previous, encoder: encoder)
                entry = fresh.entry
                encodedCount += 1
                rootsEncoded += fresh.rootsEncoded
                rootsReused += fresh.rootsReused
            }
            if !placed.isEmpty { data.append(UInt8(ascii: ",")) }
            placed.append((key, entry, data.count))
            data.append(entry.bytes)
        }
        data.append(UInt8(ascii: "]"))
        // Re-point every cached entry (and its root list) at its slice of the file just built.
        var entries: [HydrangeaStoredHeadKey: HeadEntryEncoding] = [:]
        entries.reserveCapacity(placed.count)
        for item in placed {
            var entry = item.entry
            let start = data.startIndex + item.start
            if let roots = entry.roots {
                entry.roots = roots.rebased(onto: data, at: start + entry.rootsOffset)
            }
            entry.bytes = data[start..<(start + item.entry.bytes.count)]
            entries[item.key] = entry
        }
        metadataCounters.headsEntriesEncoded += encodedCount
        metadataCounters.headsEntriesReused += reusedCount
        metadataCounters.headsRetainedRootsEncoded += rootsEncoded
        metadataCounters.headsRetainedRootsReused += rootsReused
        Self.evictLeastRecentlyUsed(
            &headsEncodingCache, limit: Self.headsEncodingCacheLimit, lastUse: \.lastUse)
        headsEncodingCache[projectUUID] = HeadsEncodingCache(
            order: order, entries: entries, lastUse: encodingCacheClock)
        return data
    }

    /// One head's `heads.json` entry: encoded whole when it carries no retained roots, otherwise
    /// as its shell with the root list spliced in, reusing `previous`'s per-root bytes. Pure.
    private static func encodedHeadEntry(
        _ head: HydrangeaHead, previous: HeadEntryEncoding?, encoder: JSONEncoder
    ) throws -> (entry: HeadEntryEncoding, rootsEncoded: Int, rootsReused: Int) {
        guard let retention = head.retention, !retention.retainedRestoreRoots.isEmpty else {
            let whole = HeadEntryEncoding(
                head: head, bytes: try encoder.encode(head), roots: nil, rootsOffset: 0)
            return (whole, 0, 0)
        }
        let shell = HydrangeaHead(
            key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
            snapshotSeq: head.snapshotSeq, keyMissing: head.keyMissing,
            retention: HydrangeaHeadRetention(
                v: retention.v, retainedRestoreRoots: [],
                retainedRestoreRootCount: retention.retainedRestoreRootCount,
                retainedRestoreRootsDigest: retention.retainedRestoreRootsDigest),
            ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)
        let shellBytes = try encoder.encode(shell)
        guard let marker = shellBytes.range(of: retainedRootsMarker) else {
            let whole = HeadEntryEncoding(
                head: head, bytes: try encoder.encode(head), roots: nil, rootsOffset: 0)
            return (whole, retention.retainedRestoreRoots.count, 0)
        }
        let roots = try incrementalArray(
            retention.retainedRestoreRoots, previous: previous?.roots, encoder: encoder)
        var bytes = Data()
        bytes.reserveCapacity(shellBytes.count + roots.array.bytes.count)
        // Everything before the empty list's `[`, the list, everything after its `]`.
        bytes.append(shellBytes[shellBytes.startIndex..<(marker.upperBound - 2)])
        let rootsOffset = bytes.count
        bytes.append(roots.array.bytes)
        bytes.append(shellBytes[marker.upperBound...])
        let entry = HeadEntryEncoding(
            head: head, bytes: bytes, roots: roots.array, rootsOffset: rootsOffset)
        return (entry, roots.encoded, roots.reused)
    }

    private func persistHeads(
        _ heads: [HydrangeaStoredHeadKey: HydrangeaHead], projectUUID: UUID
    ) throws {
        let data = try encodedHeads(heads, projectUUID: projectUUID)
        metadataCounters.headsEncodes += 1
        metadataCounters.headsBytesWritten += UInt64(data.count)
        lastWrittenHeadsSize = UInt64(data.count)
        try accountedWriteHeads(data, to: headsURL(projectUUID))
    }

    fileprivate static func storedKeyPrecedes(
        _ lhs: HydrangeaStoredHeadKey, _ rhs: HydrangeaStoredHeadKey
    ) -> Bool {
        if lhs.streamKey.projectUUID != rhs.streamKey.projectUUID {
            return lhs.streamKey.projectUUID.uuidString < rhs.streamKey.projectUUID.uuidString
        }
        if lhs.streamKey.stream.rawValue != rhs.streamKey.stream.rawValue {
            return lhs.streamKey.stream.rawValue < rhs.streamKey.stream.rawValue
        }
        switch (lhs.streamKey.sessionID, rhs.streamKey.sessionID) {
        case (nil, .some): return true
        case (.some, nil): return false
        case let (.some(left), .some(right)) where left != right: return left < right
        default: break
        }
        switch (lhs.writerDeviceID, rhs.writerDeviceID) {
        case (nil, .some): return true
        case (.some, nil): return false
        case let (.some(left), .some(right)) where left != right: return left < right
        default: return false
        }
    }

    private static func headEntrySort(
        _ lhs: Dictionary<HydrangeaStoredHeadKey, HydrangeaHead>.Element,
        _ rhs: Dictionary<HydrangeaStoredHeadKey, HydrangeaHead>.Element
    ) -> Bool {
        if lhs.key != rhs.key { return storedKeyPrecedes(lhs.key, rhs.key) }
        return lhs.value.manifestID < rhs.value.manifestID
    }

    private func legacyProjection(
        _ heads: [HydrangeaStoredHeadKey: HydrangeaHead]
    ) -> [HydrangeaStreamKey: HydrangeaHead] {
        var laneCounts: [HydrangeaStreamKey: Int] = [:]
        for storedKey in heads.keys
        where HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey) {
            laneCounts[storedKey.streamKey, default: 0] += 1
        }
        var projected: [HydrangeaStreamKey: HydrangeaHead] = [:]
        for (storedKey, head) in heads {
            if !HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey)
                || laneCounts[storedKey.streamKey] == 1
            {
                projected[storedKey.streamKey] = head
            }
        }
        return projected
    }

    private struct WriterHeadDigestTuple: Encodable {
        let storedKey: HydrangeaStoredHeadKey
        let manifestID: String
        let ownerGeneration: UInt64
        let snapshotSeq: UInt64
        let keyGeneration: UInt64
        let retention: HydrangeaHeadRetention?
    }

    private func canonicalWriterHeadsDigest(
        _ heads: [HydrangeaStoredHeadKey: HydrangeaHead]
    ) throws -> String {
        let tuples = heads.sorted(by: Self.headEntrySort).map {
            WriterHeadDigestTuple(
                storedKey: $0.key, manifestID: $0.value.manifestID,
                ownerGeneration: $0.value.ownerGeneration, snapshotSeq: $0.value.snapshotSeq,
                keyGeneration: $0.value.keyGeneration ?? 1, retention: $0.value.retention)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return HydrangeaCrypto.blobID(try encoder.encode(tuples))
    }

    private struct LegacyHeadDigestTuple: Encodable {
        let key: HydrangeaStreamKey
        let manifestID: String
        let ownerGeneration: UInt64
        let snapshotSeq: UInt64
        let retention: HydrangeaHeadRetention?
    }

    private func canonicalLegacyHeadsDigest(
        _ heads: [HydrangeaStreamKey: HydrangeaHead]
    ) throws -> String {
        let tuples = heads.values.sorted {
            let left = HydrangeaStoredHeadKey(streamKey: $0.key)
            let right = HydrangeaStoredHeadKey(streamKey: $1.key)
            if left != right { return Self.storedKeyPrecedes(left, right) }
            return $0.manifestID < $1.manifestID
        }.map {
            LegacyHeadDigestTuple(
                key: $0.key, manifestID: $0.manifestID,
                ownerGeneration: $0.ownerGeneration, snapshotSeq: $0.snapshotSeq,
                retention: $0.retention)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return HydrangeaCrypto.blobID(try encoder.encode(tuples))
    }

    // MARK: - Holding and eviction ledgers

    private func loadHoldingLedgerStrict(_ project: UUID) throws -> HydrangeaHoldingLedger? {
        let data: Data
        do {
            data = try Data(contentsOf: holdingLedgerURL(project))
        } catch {
            if isMissingFileError(error) { return nil }
            throw error
        }
        let ledger = try JSONDecoder().decode(HydrangeaHoldingLedger.self, from: data)
        guard ledger.projectUUID == project else {
            throw HydrangeaStoreError.io("holding-ledger.json contains another project")
        }
        return try ledger.validated()
    }

    private func loadEvictionHistoryStrict() throws -> HydrangeaEvictionHistory? {
        let data: Data
        do {
            data = try Data(contentsOf: evictionHistoryURL())
        } catch {
            if isMissingFileError(error) { return nil }
            throw error
        }
        let history = try JSONDecoder().decode(HydrangeaEvictionHistory.self, from: data)
        guard history.v == HydrangeaEvictionHistory.version else {
            throw HydrangeaStoreError.io(
                "eviction-history.json speaks unknown version \(history.v)")
        }
        var recordIDs = Set<UUID>()
        var preparedProjects = Set<UUID>()
        for record in history.records {
            guard recordIDs.insert(record.id).inserted else {
                throw HydrangeaStoreError.io("eviction-history.json contains a duplicate record")
            }
            guard record.preparedAt.timeIntervalSinceReferenceDate.isFinite,
                  record.completedAt?.timeIntervalSinceReferenceDate.isFinite != false,
                  record.backfilledAt?.timeIntervalSinceReferenceDate.isFinite != false
            else {
                throw HydrangeaStoreError.io("eviction-history.json contains an invalid timestamp")
            }
            switch record.state {
            case .prepared:
                guard record.completedAt == nil, record.bytesFreed == nil,
                      record.backfilledAt == nil,
                      preparedProjects.insert(record.projectUUID).inserted
                else {
                    throw HydrangeaStoreError.io(
                        "eviction-history.json contains an invalid prepared record")
                }
            case .completed:
                guard record.completedAt != nil, record.bytesFreed != nil
                else {
                    throw HydrangeaStoreError.io(
                        "eviction-history.json contains an invalid completed record")
                }
            }
        }
        return history
    }

    private func persistEvictionHistory(_ history: HydrangeaEvictionHistory) throws {
        var history = history
        // A completed record with no `backfilledAt` *is* the locally-evicted marker: it is what
        // `locallyEvictedProjects()` reads and what stops the producer capturing a project whose
        // data this store deliberately dropped. Trimming one would silently re-admit capture, so
        // the cap applies only to records that have already been back-filled (prepared records are
        // live state and are never trimmed either).
        let trimmable = history.records
            .filter { $0.state == .completed && $0.backfilledAt != nil }
            .sorted {
                ($0.completedAt ?? $0.preparedAt) > ($1.completedAt ?? $1.preparedAt)
            }
        let retainedCompleted = Set(trimmable.prefix(32).map(\.id))
        history.records.removeAll {
            $0.state == .completed && $0.backfilledAt != nil
                && !retainedCompleted.contains($0.id)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try writeHeads(try encoder.encode(history), evictionHistoryURL())
    }

    // MARK: - Retention ledger persistence

    private func retentionLedgerURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("retention-roots.json")
    }

    /// The three answers a ledger read can have. Collapsing `unreadable` into `absent` is the one
    /// mistake that would turn a corrupt file into a licence to delete every pinned root, so the
    /// distinction is carried in the type rather than in a comment. Shared with the metadata
    /// transaction, which carries one such read as its ledger snapshot.
    private typealias RetentionLedgerState = HydrangeaShardMetadataLedgerState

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
        metadataCounters.strictLedgerReads += 1
        ledgerDecodeCount += 1
        let ledger = try JSONDecoder().decode(HydrangeaRetentionLedger.self, from: data)
        guard ledger.v == HydrangeaRetentionLedger.version else {
            throw HydrangeaStoreError.io(
                "retention-roots.json speaks unknown version \(ledger.v)")
        }
        var seenKeys = Set<HydrangeaStoredHeadKey>()
        for stream in ledger.streams {
            guard stream.key.projectUUID == uuid else {
                throw HydrangeaStoreError.io("retention-roots.json contains another project")
            }
            guard stream.writerDeviceID.map({ !$0.isEmpty }) ?? true,
                  stream.writerDeviceID == nil
                    || HydrangeaStoredHeadKey.isWriterDiscriminated(stream.key)
            else {
                throw HydrangeaStoreError.io(
                    "retention-roots.json contains an invalid writer discriminator")
            }
            guard seenKeys.insert(stream.storedHeadKey).inserted else {
                throw HydrangeaStoreError.io(
                    "retention-roots.json contains a duplicate stored head key")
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

    /// Maps every legacy retention page to the lane proven by the already-migrated head map. A
    /// page that cannot be tied to exactly one lane remains an unknown lane only when it is not
    /// linked to a named current head; ambiguity is never resolved by ordering.
    ///
    /// - Parameter overlay: A head to read as if it were in `heads` (replacing any entry under its
    ///   key) — the prospective head of a publication, without copying the map to insert it.
    private func migratedRetentionLedger(
        _ ledger: HydrangeaRetentionLedger?,
        heads: [HydrangeaStoredHeadKey: HydrangeaHead],
        overlaying overlay: (key: HydrangeaStoredHeadKey, value: HydrangeaHead)? = nil,
        project: UUID, projectKey: HydrangeaCrypto.ProjectKey?
    ) throws -> HydrangeaRetentionLedger? {
        guard let ledger else { return nil }
        var migrated = ledger
        var pages: [HydrangeaRetentionStreamLedger] = []
        var seen = Set<HydrangeaStoredHeadKey>()
        var changed = false
        // Every page only ever looks at the lanes of its own stream. Scanning the whole head map
        // per page made this pages × heads — millions of head copies for a large project, on
        // every strict load. Buckets keep the map's iteration order, so `first` picks the same
        // head the full scan did.
        var lanesByStream: [HydrangeaStreamKey: [(key: HydrangeaStoredHeadKey, value: HydrangeaHead)]] = [:]
        for lane in heads where lane.key != overlay?.key {
            lanesByStream[lane.key.streamKey, default: []].append(lane)
        }
        if let overlay { lanesByStream[overlay.key.streamKey, default: []].append(overlay) }

        for original in ledger.streams {
            var page = original
            let lanes = lanesByStream[page.key] ?? []
            if HydrangeaStoredHeadKey.isWriterDiscriminated(page.key), page.writerDeviceID == nil {
                let candidates = lanes.filter { lane in
                    guard let stamp = page.head else { return true }
                    return stamp.matches(lane.value)
                }
                // A lane is taken from a manifest wherever a manifest can be opened. Counting
                // lanes proves nothing on its own — "the only head on this stream right now" is a
                // fact about *this* moment, not about who wrote the page — so a *headless* page is
                // never adopted by the lane that happens to be standing beside it.
                if let stamp = page.head, let projectKey {
                    let manifest: HydrangeaManifest?
                    do {
                        manifest = try migrationManifest(
                            id: stamp.manifestID, project: project,
                            crypto: HydrangeaCrypto(projectKey: projectKey))
                    } catch {
                        // A missing stamped manifest proves nothing either way, so the page stays
                        // in the unknown lane rather than bricking the whole project's load; any
                        // other error (corrupt, undecryptable) still fails closed.
                        if isMissingFileError(error) { manifest = nil } else { throw error }
                    }
                    if let manifest {
                        guard manifest.stream == page.key.stream,
                              manifest.sessionID == page.key.sessionID,
                              manifest.ownerGeneration == stamp.ownerGeneration,
                              manifest.snapshotSeq == stamp.snapshotSeq,
                              !manifest.ownerDeviceID.isEmpty
                        else {
                            throw HydrangeaStoreError.io(
                                "retention-roots.json legacy writer does not match its manifest")
                        }
                        page.writerDeviceID = manifest.ownerDeviceID
                    }
                } else if let projectKey,
                          let proven = try provenRetentionPageWriter(
                            page, project: project,
                            crypto: HydrangeaCrypto(projectKey: projectKey))
                {
                    page.writerDeviceID = proven
                } else if page.head != nil, candidates.count == 1, let only = candidates.first {
                    // No key, so there is no manifest to open here at all. This is not an
                    // attribution: the page is stamped against exactly one head this store holds,
                    // and the invariant below already requires a stamped page and its head to
                    // share a lane. Following that link is reading a fact, not guessing a writer.
                    page.writerDeviceID = only.key.writerDeviceID
                } else if projectKey != nil, candidates.count > 1 {
                    // Ambiguity is only ambiguity when this store could have resolved it: with the
                    // key in hand, several named lanes on one stream and nothing readable to
                    // choose between them is a real fork, and picking one would silently repoint a
                    // pin. Without the key nothing here is provable in the first place — that is
                    // an ordinary keyless mirror, not a fork.
                    throw HydrangeaStoreError.io(
                        "retention-roots.json legacy writer is ambiguous")
                }
                // Anything still unproven stays in the unknown lane: over-pinning a root is the
                // safe direction, guessing an owner is not.
            }
            changed = changed || page.writerDeviceID != original.writerDeviceID

            let storedKey = page.storedHeadKey
            guard seen.insert(storedKey).inserted else {
                throw HydrangeaStoreError.io(
                    "retention-roots.json migration creates a duplicate stored head key")
            }
            if let stamp = page.head {
                let matchingHead = lanes.first { stamp.matches($0.value) }
                guard matchingHead?.key == nil || matchingHead?.key == storedKey else {
                    throw HydrangeaStoreError.io(
                        "retention-roots.json page is linked to another writer lane")
                }
            }
            pages.append(page)
        }
        guard changed else { return ledger }
        migrated.streams = pages
        return migrated.normalized()
    }

    /// The writer a *headless* legacy retention page proves, or nil when nothing this store holds
    /// proves one. Such a page carries no head stamp to open, but it does name the roots it pins,
    /// and every root is a manifest whose sealed `ownerDeviceID` is the same authority the head
    /// migration reads. A root this store no longer holds proves nothing and is skipped; two
    /// readable roots naming different writers are a genuine ambiguity and throw rather than pick.
    private func provenRetentionPageWriter(
        _ page: HydrangeaRetentionStreamLedger, project: UUID, crypto: HydrangeaCrypto
    ) throws -> String? {
        var proven: String?
        for record in page.ledger {
            let url = blobURL(record.root.manifestID, in: manifestsDir(project))
            guard let blob = try? Data(contentsOf: url),
                  HydrangeaCrypto.blobID(blob) == record.root.manifestID,
                  let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                  manifest.project.uuid == project,
                  manifest.stream == page.key.stream,
                  manifest.sessionID == page.key.sessionID,
                  manifest.ownerGeneration == record.root.ownerGeneration,
                  manifest.snapshotSeq == record.root.snapshotSeq,
                  !manifest.ownerDeviceID.isEmpty
            else { continue }
            if let proven, proven != manifest.ownerDeviceID {
                throw HydrangeaStoreError.io(
                    "retention-roots.json legacy writer is ambiguous")
            }
            proven = manifest.ownerDeviceID
        }
        return proven
    }

    private enum RetentionTransactionDirection {
        case additive
        case retirement
    }

    /// Direction-aware two-file retention transaction. Additive paths keep Stage 2a's
    /// ledger-first order, so a tear can only over-pin. Retirement reverses the writes: the head
    /// withdraws its assertion before the ledger marks those roots retired, so its tear can also
    /// only over-pin. Caches publish only after both writes and are dropped after every failure.
    ///
    /// This form has no snapshot to compare against, so it re-reads the ledger and always writes
    /// the heads; every publication goes through ``commitMetadataTransaction(_:direction:)``
    /// instead. It remains for full-mode retirement, which plans from its own strict reads.
    private func commitRetentionTransaction(
        heads: [HydrangeaStoredHeadKey: HydrangeaHead],
        ledger: HydrangeaRetentionLedger?,
        projectUUID: UUID,
        direction: RetentionTransactionDirection = .additive
    ) throws {
        let normalizedLedger = ledger?.normalized()
        func persistLedgerIfChanged() throws {
            if let normalizedLedger,
               try loadRetentionLedgerStrict(projectUUID) != normalizedLedger
            {
                try persistRetentionLedger(normalizedLedger, projectUUID: projectUUID)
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

    /// Commit one snapshot-based metadata transaction: the same direction-aware order as
    /// ``commitRetentionTransaction(heads:ledger:projectUUID:direction:)``, but each file is
    /// encoded and written only when the transaction changed it (see
    /// ``HydrangeaShardMetadataTransaction/writePlan()``). A transaction that changed nothing
    /// writes nothing — after every validation has already run. Caches publish only once every
    /// needed write has landed, and both are dropped after any failure, including one after the
    /// first file was replaced (a `publishedDurabilityUncertain` rename included).
    private func commitMetadataTransaction(
        _ transaction: HydrangeaShardMetadataTransaction,
        direction: RetentionTransactionDirection = .additive
    ) throws {
        let projectUUID = transaction.projectUUID
        metadataCounters.transactions += 1
        lastWrittenHeadsSize = nil
        lastWrittenLedgerSize = nil
        let snapshotFingerprints = transactionSnapshotFingerprints.removeValue(forKey: projectUUID)
        let plan: HydrangeaShardMetadataWritePlan
        do {
            plan = try transaction.writePlan()
        } catch {
            headsCache[projectUUID] = nil
            retentionLedgerCache[projectUUID] = nil
            throw error
        }
        if plan.isNoOp { metadataCounters.noOpTransactions += 1 }
        func persistLedger() throws {
            if let ledger = plan.ledgerToWrite {
                try persistRetentionLedger(ledger, projectUUID: projectUUID)
            } else if plan.committedLedger != nil {
                metadataCounters.skippedLedgerWrites += 1
            }
        }
        func persistHeadsIfChanged() throws {
            if plan.writesHeads {
                try persistHeads(transaction.heads, projectUUID: projectUUID)
            } else {
                metadataCounters.skippedHeadsWrites += 1
            }
        }
        do {
            switch direction {
            case .additive:
                try persistLedger()
                try persistHeadsIfChanged()
            case .retirement:
                try persistHeadsIfChanged()
                try persistLedger()
            }
        } catch {
            headsCache[projectUUID] = nil
            retentionLedgerCache[projectUUID] = nil
            throw error
        }
        headsCache[projectUUID] = transaction.heads
        if let ledger = plan.committedLedger { retentionLedgerCache[projectUUID] = ledger }
        if plan.writesHeads {
            // One durable heads replacement (and one fsync) landed for this whole transaction.
            metadataCounters.headsCommits += 1
            HydrangeaStrictHeadsMemoStats.recordHeads(commits: 1)
        }
        seedStrictMemo(after: transaction, plan: plan, snapshot: snapshotFingerprints)
    }

    /// Record the state a successfully committed transaction left on disk as the project's strict
    /// memo, so the next strict read in this process is a hit (no decode of either file).
    ///
    /// Reached only after every write of the commit returned normally: a throwing write —
    /// including `publishedDurabilityUncertain`, where the rename may have landed — never gets
    /// here, and it dropped the memo (see ``accounted(_:body:)``), so the next read decodes.
    ///
    /// What makes the entry safe to serve, all of which must hold or nothing is seeded:
    /// - Each file is statted *after* the commit's last rename. A file this transaction wrote must
    ///   be exactly the byte count it wrote (an external writer that replaced it in the gap is a
    ///   different size or, failing that, is caught by the next fingerprint compare because the
    ///   inode changes); a file it did not write must still be the very file the snapshot statted
    ///   before reading. Any stat failure or a snapshot that was not statted seeds nothing.
    ///   There is no cross-process lock on these files, so the window between our rename and our
    ///   stat is not zero — but a replacement there is no worse than one an instant later, which
    ///   the memo's own fingerprint check handles, and it never lets a *mutation* trust the memo.
    /// - The result is memo-eligible, i.e. exactly what a strict load would have recorded: no
    ///   unreadable ledger, no keyless writer-lane page or legacy head (a load would migrate and
    ///   write, which a hit must not skip).
    private func seedStrictMemo(
        after transaction: HydrangeaShardMetadataTransaction,
        plan: HydrangeaShardMetadataWritePlan,
        snapshot: TransactionSnapshotFingerprints?
    ) {
        let uuid = transaction.projectUUID
        guard let snapshot, pendingEvictions[uuid] == nil else { return }
        switch transaction.ledger {
        case .unreadable: return
        case .absent, .present: break
        }
        guard !HydrangeaShardMetadataTransaction.requiresLegacyMigration(plan.committedLedger)
        else { return }
        if transaction.projectKey != nil {
            let hasLegacyHead = transaction.heads.contains { storedKey, head in
                HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey)
                    && head.ownerDeviceID == nil
            }
            guard !hasLegacyHead else { return }
        }
        guard let headsFile = fileFingerprint(headsURL(uuid)),
              let ledgerFile = fileFingerprint(retentionLedgerURL(uuid))
        else { return }
        if plan.writesHeads {
            guard case .file(_, _, let size, _) = headsFile, size == lastWrittenHeadsSize else {
                return
            }
        } else if headsFile != snapshot.headsFile {
            return
        }
        if plan.ledgerToWrite != nil {
            guard case .file(_, _, let size, _) = ledgerFile, size == lastWrittenLedgerSize else {
                return
            }
        } else if ledgerFile != snapshot.ledgerFile {
            return
        }
        // `committedLedger` is the canonical ledger just written, or the snapshot's when the file
        // was left alone (its fingerprint was just compared with the snapshot's): either way the
        // ledger `ledgerFile` stands for. Nil with no ledger.
        strictHeadsMemo[uuid] = StrictHeadsMemo(
            heads: transaction.heads, headsFile: headsFile, ledgerFile: ledgerFile,
            projectKey: transaction.projectKey, ledger: plan.committedLedger,
            manifestSensitive: false)
        strictHeadsMemoDropKind[uuid] = nil
    }

    /// The canonical `retention-roots.json` bytes, encoded whole. The reference the incremental
    /// encoder (``encodedLedger(_:projectUUID:)``) must equal byte for byte
    /// (`HydrangeaShardStoreCoalescingTests`). Callers pass an already-normalized ledger.
    static func fullyEncodedLedger(_ normalized: HydrangeaRetentionLedger) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(normalized)
    }

    /// ``HydrangeaRetentionLedger/normalized()``, value for value — the same record order, the same
    /// page order, so the same canonical bytes — except that a page whose records are already in
    /// canonical order is passed through untouched instead of being re-sorted (Canary 1040).
    ///
    /// `normalized()` sorts every page's records in place on a copy, which always allocates a
    /// fresh array (and drops the page's manifest-index cache through `ledger.didSet`), even when
    /// nothing moved. That made the ledger encoder unable to tell an untouched page from a changed
    /// one by array identity, and forced the next fold to rebuild the index by hashing every
    /// manifest id. Here an untouched page keeps the very storage the previous commit held, so
    /// ``encodedLedger(_:projectUUID:)`` recognises it in O(1), and the fold's index survives.
    ///
    /// Skipping the sort for an already-ordered page is exact: Swift's `sort` is stable, so it
    /// leaves a non-decreasing sequence as it is. Used by
    /// ``HydrangeaShardMetadataTransaction/writePlan()``.
    static func canonicalLedger(_ ledger: HydrangeaRetentionLedger) -> HydrangeaRetentionLedger {
        var copy = ledger
        var streams = ledger.streams
        for index in streams.indices
        where !isInCanonicalRecordOrder(streams[index].ledger) {
            streams[index].ledger.sort(by: canonicalRecordPrecedes)
        }
        // The very comparator `normalized()` sorts pages with, applied to the same sequence.
        copy.streams = streams.sorted { lhs, rhs in
            let left = lhs.storedHeadKey
            let right = rhs.storedHeadKey
            if left != right {
                return storedKeyPrecedes(left, right)
            }
            return false
        }
        return copy
    }

    /// `normalized()`'s record order: the gossip order `(ownerGeneration, snapshotSeq, manifestID)`.
    private static func canonicalRecordPrecedes(
        _ lhs: HydrangeaRetainedRootRecord, _ rhs: HydrangeaRetainedRootRecord
    ) -> Bool {
        (lhs.root.ownerGeneration, lhs.root.snapshotSeq, lhs.root.manifestID)
            < (rhs.root.ownerGeneration, rhs.root.snapshotSeq, rhs.root.manifestID)
    }

    /// Whether `records` is non-decreasing under ``canonicalRecordPrecedes(_:_:)`` — one pass of
    /// comparisons, no hashing, no allocation.
    private static func isInCanonicalRecordOrder(_ records: [HydrangeaRetainedRootRecord]) -> Bool {
        var index = records.startIndex
        while index + 1 < records.endIndex {
            if canonicalRecordPrecedes(records[index + 1], records[index]) { return false }
            index += 1
        }
        return true
    }

    /// What ``ledgerEncodingCache`` holds for one project (1037 K, reworked for Canary 1040).
    private struct LedgerEncodingCache {
        /// The ledger version and page keys, in order, that `bytes` encodes.
        var v: Int
        var order: [HydrangeaStoredHeadKey]
        var bytes: Data
        /// Each page's encoding, by stored key: slices of `bytes`.
        var pages: [HydrangeaStoredHeadKey: LedgerPageEncoding]
        /// ``encodingCacheClock`` at the last use: least recently used is evicted first.
        var lastUse: UInt64
    }

    /// One page's bytes (a slice of the whole file the last write produced, so the cache holds one
    /// copy of the file) with the page they encode and its two arrays element by element.
    private struct LedgerPageEncoding {
        /// The page `bytes` encodes. Holding it keeps its arrays' storage alive, which is what
        /// makes ``isSamePage(_:_:)``'s identity comparison sound: storage that is still
        /// referenced cannot be freed and reused for a different array.
        var page: HydrangeaRetentionStreamLedger
        var bytes: Data
        /// `advertisedRoots` and `ledger`, element by element, and where each `[` sits in
        /// `bytes`; nil only for the whole-page fallback.
        var advertised: EncodedJSONArray<String>?
        var advertisedOffset: Int
        var records: EncodedJSONArray<HydrangeaRetainedRootRecord>?
        var recordsOffset: Int
    }

    /// The last encoded ledger per project, bounded to ``ledgerEncodingCacheLimit`` projects,
    /// least recently used evicted first; anything evicted is simply re-encoded next time. A pure
    /// function of content — nothing in it depends on disk state, so no write failure or external
    /// edit can make it stale.
    private var ledgerEncodingCache: [UUID: LedgerEncodingCache] = [:]
    /// See ``headsEncodingCacheLimit``: 16 cleared the whole map on the 17th project.
    private static let ledgerEncodingCacheLimit = 64
    /// Monotonic use counter shared by both encoding caches, for least-recently-used eviction.
    private var encodingCacheClock: UInt64 = 0

    /// The empty arrays in a page's shell where the real arrays' bytes are spliced. Keys are
    /// sorted (`advertisedRoots` < `head` < `key` < `ledger` < `legacyWriterGap`), and a quote
    /// inside a string value is always escaped, so neither can match anywhere else.
    private static let advertisedRootsMarker = Data("\"advertisedRoots\":[]".utf8)
    private static let ledgerRecordsMarker = Data("\"ledger\":[]".utf8)

    /// ``fullyEncodedLedger(_:)``, byte for byte, re-encoding only what differs from the project's
    /// last encoded ledger.
    ///
    /// 1037 K cached each page's whole record array and reused it only when the array was *equal*
    /// to the cached one. Canary 1040 showed why that was not enough: every worktree checkpoint
    /// appends the root it severs to its page (and the head's advertised list grows by the same
    /// id), so the page that changes always differs, and its whole record array — tens of
    /// thousands of records on a long-lived lane — was re-encoded per commit: 378 of the 599
    /// `publishOne` samples, more CPU than the garbage collector running beside it.
    ///
    /// Now, per page, by stored key:
    /// - A page whose fields are equal and whose two arrays are the *very storage* the cache holds
    ///   (``isSamePage(_:_:)``: no element is compared, hashed or encoded) reuses its bytes whole.
    ///   ``canonicalLedger(_:)`` is what keeps an untouched page's storage from one commit to the
    ///   next, through the strict-heads memo that serves the next snapshot.
    /// - Any other page is its small shell (every field but the two arrays) encoded fresh, with
    ///   `advertisedRoots` and `ledger` spliced in from ``incrementalArray(_:previous:encoder:)``,
    ///   which encodes only the elements between the first and last that differ from the cached
    ///   array. A stamp-only change encodes no record; a checkpoint encodes one.
    ///
    /// The splice is exact because a compact `.sortedKeys` ledger is `{"streams":[<page>,…],"v":1}`
    /// and every page, array and element encodes independently of its neighbours. Should a marker
    /// ever be missing the page falls back to a whole-page encode. Internal (not private) only so
    /// the byte-identity tests can drive sequences the publication API cannot produce.
    func encodedLedger(
        _ normalized: HydrangeaRetentionLedger, projectUUID: UUID
    ) throws -> Data {
        let cached = ledgerEncodingCache.removeValue(forKey: projectUUID)
        encodingCacheClock &+= 1
        let recordCount = normalized.streams.reduce(0) { $0 + $1.ledger.count }
        if var cached, Self.isSameLedger(cached, normalized) {
            // Every page is the cached one: the cached file is the answer.
            metadataCounters.ledgerPagesReused += normalized.streams.count
            metadataCounters.ledgerRecordsReused += recordCount
            HydrangeaStrictHeadsMemoStats.recordLedgerEncoding(
                pagesEncoded: 0, pagesReused: normalized.streams.count, recordsEncoded: 0)
            cached.lastUse = encodingCacheClock
            ledgerEncodingCache[projectUUID] = cached
            return cached.bytes
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var placed: [(key: HydrangeaStoredHeadKey, entry: LedgerPageEncoding, start: Int)] = []
        placed.reserveCapacity(normalized.streams.count)
        var data = Data()
        data.append(Data("{\"streams\":[".utf8))
        var pagesEncoded = 0
        var pagesReused = 0
        var recordsEncoded = 0
        var recordsReused = 0
        for page in normalized.streams {
            let key = page.storedHeadKey
            let previous = cached?.pages[key]
            let entry: LedgerPageEncoding
            if let previous, Self.isSamePage(previous.page, page) {
                entry = previous
                pagesReused += 1
                recordsReused += page.ledger.count
            } else {
                let fresh = try Self.encodedLedgerPage(page, previous: previous, encoder: encoder)
                entry = fresh.entry
                recordsEncoded += fresh.recordsEncoded
                recordsReused += fresh.recordsReused
                if fresh.recordsEncoded > 0 { pagesEncoded += 1 } else { pagesReused += 1 }
            }
            if !placed.isEmpty { data.append(UInt8(ascii: ",")) }
            placed.append((key, entry, data.count))
            data.append(entry.bytes)
        }
        data.append(Data("],\"v\":\(normalized.v)}".utf8))
        // Re-point every cached page (and its arrays) at its slice of the file just built.
        var pages: [HydrangeaStoredHeadKey: LedgerPageEncoding] = [:]
        pages.reserveCapacity(placed.count)
        for item in placed {
            var entry = item.entry
            let start = data.startIndex + item.start
            if let advertised = entry.advertised {
                entry.advertised = advertised.rebased(onto: data, at: start + entry.advertisedOffset)
            }
            if let records = entry.records {
                entry.records = records.rebased(onto: data, at: start + entry.recordsOffset)
            }
            entry.bytes = data[start..<(start + item.entry.bytes.count)]
            pages[item.key] = entry
        }
        metadataCounters.ledgerPagesEncoded += pagesEncoded
        metadataCounters.ledgerPagesReused += pagesReused
        metadataCounters.ledgerRecordsEncoded += recordsEncoded
        metadataCounters.ledgerRecordsReused += recordsReused
        HydrangeaStrictHeadsMemoStats.recordLedgerEncoding(
            pagesEncoded: pagesEncoded, pagesReused: pagesReused, recordsEncoded: recordsEncoded)
        Self.evictLeastRecentlyUsed(
            &ledgerEncodingCache, limit: Self.ledgerEncodingCacheLimit, lastUse: \.lastUse)
        ledgerEncodingCache[projectUUID] = LedgerEncodingCache(
            v: normalized.v, order: placed.map(\.key), bytes: data, pages: pages,
            lastUse: encodingCacheClock)
        return data
    }

    /// Whether `cached` encodes exactly `ledger`: same version, same pages in the same order, each
    /// one ``isSamePage(_:_:)``. O(pages); never compares, hashes or encodes a record.
    private static func isSameLedger(
        _ cached: LedgerEncodingCache, _ ledger: HydrangeaRetentionLedger
    ) -> Bool {
        guard cached.v == ledger.v, cached.order.count == ledger.streams.count else {
            return false
        }
        for (key, page) in zip(cached.order, ledger.streams) {
            guard key == page.storedHeadKey, let held = cached.pages[key],
                  isSamePage(held.page, page)
            else { return false }
        }
        return true
    }

    /// Whether `page` is the page `held` was encoded from, decided without touching any element:
    /// the scalar fields are compared, and each array must be the very storage `held` keeps alive
    /// (or both empty). A false answer only means "encode it", never a wrong reuse.
    private static func isSamePage(
        _ held: HydrangeaRetentionStreamLedger, _ page: HydrangeaRetentionStreamLedger
    ) -> Bool {
        held.key == page.key && held.writerDeviceID == page.writerDeviceID
            && held.head == page.head && held.legacyWriterGap == page.legacyWriterGap
            && sharesStorage(held.advertisedRoots, page.advertisedRoots)
            && sharesStorage(held.ledger, page.ledger)
    }

    /// One page that is not the cached one: its shell encoded fresh, both arrays spliced in from
    /// ``incrementalArray(_:previous:encoder:)`` against `previous`'s. Pure.
    private static func encodedLedgerPage(
        _ page: HydrangeaRetentionStreamLedger, previous: LedgerPageEncoding?,
        encoder: JSONEncoder
    ) throws -> (entry: LedgerPageEncoding, recordsEncoded: Int, recordsReused: Int) {
        var shell = page
        shell.advertisedRoots = []
        shell.ledger = []
        let shellBytes = try encoder.encode(shell)
        guard let advertisedMarker = shellBytes.range(of: advertisedRootsMarker),
              let recordsMarker = shellBytes.range(of: ledgerRecordsMarker),
              advertisedMarker.upperBound <= recordsMarker.lowerBound
        else {
            let whole = LedgerPageEncoding(
                page: page, bytes: try encoder.encode(page), advertised: nil, advertisedOffset: 0,
                records: nil, recordsOffset: 0)
            return (whole, page.ledger.count, 0)
        }
        let advertised = try incrementalArray(
            page.advertisedRoots, previous: previous?.advertised, encoder: encoder)
        let records = try incrementalArray(
            page.ledger, previous: previous?.records, encoder: encoder)
        var bytes = Data()
        bytes.reserveCapacity(
            shellBytes.count + advertised.array.bytes.count + records.array.bytes.count)
        bytes.append(shellBytes[shellBytes.startIndex..<(advertisedMarker.upperBound - 2)])
        let advertisedOffset = bytes.count
        bytes.append(advertised.array.bytes)
        bytes.append(shellBytes[advertisedMarker.upperBound..<(recordsMarker.upperBound - 2)])
        let recordsOffset = bytes.count
        bytes.append(records.array.bytes)
        bytes.append(shellBytes[recordsMarker.upperBound...])
        let entry = LedgerPageEncoding(
            page: page, bytes: bytes, advertised: advertised.array,
            advertisedOffset: advertisedOffset, records: records.array,
            recordsOffset: recordsOffset)
        return (entry, records.encoded, records.reused)
    }

    // MARK: Element-wise JSON arrays (Canary 1040)

    /// One compact `.sortedKeys` JSON array, `[e0,e1,…]`, exactly as `JSONEncoder` writes the whole
    /// array, with the values it encodes and where each element's bytes end — so a later encode
    /// can reuse any run of unchanged elements by slicing instead of encoding.
    struct EncodedJSONArray<Element: Encodable & Equatable> {
        /// The values `bytes` encodes, in order. Holding them keeps their storage alive.
        var elements: [Element]
        /// The array's bytes; may be a slice of a larger buffer (offsets below are relative to
        /// `bytes.startIndex`).
        var bytes: Data
        /// Exclusive end offset of each element's bytes; nil when the bytes could not be split
        /// (never expected), and then only an identical array can reuse them.
        var ends: [Int]?

        /// The same array, its bytes re-pointed at `buffer[start…]` (which must hold them).
        func rebased(onto buffer: Data, at start: Int) -> EncodedJSONArray {
            EncodedJSONArray(
                elements: elements, bytes: buffer[start..<(start + bytes.count)], ends: ends)
        }
    }

    /// `values` encoded as ``EncodedJSONArray``, reusing `previous`'s bytes for every element it
    /// can prove unchanged without hashing:
    /// - the very storage `previous` holds: everything reused, nothing compared;
    /// - otherwise the longest common prefix and suffix (element `==`, positional): those runs are
    ///   sliced from `previous`, and only the elements between them are encoded, as one array.
    ///   An append, a removal, or a run of state changes costs the span it touches.
    /// The bytes always equal `encoder.encode(values)`. Pure.
    static func incrementalArray<Element: Encodable & Equatable>(
        _ values: [Element], previous: EncodedJSONArray<Element>?, encoder: JSONEncoder
    ) throws -> (array: EncodedJSONArray<Element>, encoded: Int, reused: Int) {
        if values.isEmpty {
            return (EncodedJSONArray(elements: values, bytes: Data("[]".utf8), ends: []), 0, 0)
        }
        if let previous, sharesStorage(previous.elements, values) {
            return (previous, 0, values.count)
        }
        guard let previous, let oldEnds = previous.ends, !previous.elements.isEmpty else {
            let bytes = try encoder.encode(values)
            let array = EncodedJSONArray(
                elements: values, bytes: bytes,
                ends: jsonArrayElementEnds(bytes, expected: values.count))
            return (array, values.count, 0)
        }
        let old = previous.elements
        let limit = min(old.count, values.count)
        var prefix = 0
        while prefix < limit && old[prefix] == values[prefix] { prefix += 1 }
        if prefix == old.count && prefix == values.count {
            // Equal, element for element, in new storage: same bytes; hold the new storage.
            return (
                EncodedJSONArray(elements: values, bytes: previous.bytes, ends: oldEnds),
                0, values.count)
        }
        var suffix = 0
        while suffix < limit - prefix
            && old[old.count - 1 - suffix] == values[values.count - 1 - suffix]
        {
            suffix += 1
        }
        let middle = Array(values[prefix..<(values.count - suffix)])
        let base = previous.bytes.startIndex
        var bytes = Data()
        bytes.reserveCapacity(previous.bytes.count + middle.count * 256)
        bytes.append(UInt8(ascii: "["))
        var ends: [Int] = []
        ends.reserveCapacity(values.count)
        if prefix > 0 {
            // Elements 0..<prefix sit at offsets 1..<oldEnds[prefix - 1] in both arrays.
            bytes.append(previous.bytes[(base + 1)..<(base + oldEnds[prefix - 1])])
            ends.append(contentsOf: oldEnds[0..<prefix])
        }
        if !middle.isEmpty {
            let encoded = try encoder.encode(middle)
            guard let middleEnds = jsonArrayElementEnds(encoded, expected: middle.count) else {
                let whole = try encoder.encode(values)
                let array = EncodedJSONArray(
                    elements: values, bytes: whole,
                    ends: jsonArrayElementEnds(whole, expected: values.count))
                return (array, values.count, 0)
            }
            if prefix > 0 { bytes.append(UInt8(ascii: ",")) }
            // `encoded` is `[m0,…]`: its elements start at offset 1, here at `bytes.count`.
            let shift = bytes.count - 1
            bytes.append(encoded[(encoded.startIndex + 1)..<(encoded.endIndex - 1)])
            ends.append(contentsOf: middleEnds.map { $0 + shift })
        }
        if suffix > 0 {
            let firstOld = old.count - suffix
            let from = firstOld == 0 ? 1 : oldEnds[firstOld - 1] + 1
            let to = oldEnds[old.count - 1]
            if prefix > 0 || !middle.isEmpty { bytes.append(UInt8(ascii: ",")) }
            let shift = bytes.count - from
            bytes.append(previous.bytes[(base + from)..<(base + to)])
            ends.append(contentsOf: oldEnds[firstOld...].map { $0 + shift })
        }
        bytes.append(UInt8(ascii: "]"))
        return (
            EncodedJSONArray(elements: values, bytes: bytes, ends: ends),
            middle.count, prefix + suffix)
    }

    /// The exclusive end offset of each top-level element of a compact JSON array, relative to
    /// `bytes.startIndex`, or nil unless there are exactly `expected` of them. One byte scan that
    /// tracks string state (escapes included) and nesting depth; no decoding.
    static func jsonArrayElementEnds(_ bytes: Data, expected: Int) -> [Int]? {
        bytes.withUnsafeBytes { raw -> [Int]? in
            let count = raw.count
            guard count >= 2, raw[0] == UInt8(ascii: "["), raw[count - 1] == UInt8(ascii: "]")
            else { return nil }
            let last = count - 1
            if last == 1 { return expected == 0 ? [] : nil }
            var ends: [Int] = []
            ends.reserveCapacity(expected)
            var depth = 0
            var inString = false
            var escaped = false
            var index = 1
            while index < last {
                let byte = raw[index]
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if byte == UInt8(ascii: "\"") {
                        inString = false
                    }
                } else {
                    switch byte {
                    case UInt8(ascii: "\""): inString = true
                    case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                    case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
                    case UInt8(ascii: ",") where depth == 0: ends.append(index)
                    default: break
                    }
                }
                index += 1
            }
            ends.append(last)
            return ends.count == expected ? ends : nil
        }
    }

    /// Whether two arrays are the same storage (or both empty): O(1), no element touched. Sound
    /// only while one of them keeps that storage alive, which every cache here does.
    private static func sharesStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
        if lhs.isEmpty || rhs.isEmpty { return lhs.isEmpty && rhs.isEmpty }
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    /// Drop least-recently-used entries until one more fits under `limit`.
    private static func evictLeastRecentlyUsed<Value>(
        _ cache: inout [UUID: Value], limit: Int, lastUse: KeyPath<Value, UInt64>
    ) {
        while cache.count >= max(1, limit) {
            guard let victim = cache.min(by: { $0.value[keyPath: lastUse] < $1.value[keyPath: lastUse] })?.key
            else { return }
            cache[victim] = nil
        }
    }

    /// The one writer of `retention-roots.json`. Callers pass an already-normalized ledger, and
    /// only call this when the ledger changed (``HydrangeaShardMetadataTransaction/writePlan()``
    /// compares it with the snapshot; a heads-only commit never reaches here). One file, one
    /// durable replacement, one fsync; `ledgerWrites` counts the ones that landed.
    private func persistRetentionLedger(
        _ normalized: HydrangeaRetentionLedger, projectUUID: UUID
    ) throws {
        let data = try encodedLedger(normalized, projectUUID: projectUUID)
        metadataCounters.ledgerEncodes += 1
        metadataCounters.ledgerBytesWritten += UInt64(data.count)
        lastWrittenLedgerSize = UInt64(data.count)
        try accountedAtomicWrite(data, to: retentionLedgerURL(projectUUID))
        metadataCounters.ledgerWrites += 1
        HydrangeaStrictHeadsMemoStats.recordLedger(writes: 1)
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
    ///
    /// `ledgerState` is the transaction's working ledger (its snapshot, plus whatever earlier
    /// publications of the same transaction folded), never a fresh read. The result is left
    /// unnormalized: the commit normalizes only a ledger that actually changed.
    private func foldedRetentionLedger(
        advancing heads: inout [HydrangeaStoredHeadKey: HydrangeaHead],
        head: HydrangeaHead,
        previous: HydrangeaHead?,
        checkpoint: Bool,
        ledgerState: RetentionLedgerState
    ) throws -> HydrangeaRetentionLedger? {
        var ledger: HydrangeaRetentionLedger
        switch ledgerState {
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
        heads[HydrangeaStoredHeadKey(head: head)] = Self.fold(
            head: head, previous: previous, checkpoint: checkpoint, into: &ledger)
        return ledger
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
        let storedKey = HydrangeaStoredHeadKey(head: head)
        let existing = ledger[storedKey]
        // Stage 2a deliberately pages only worktree snapshots. Existing pages from an earlier
        // Stage-2a build are still folded fail-closed, but a retention-nil non-worktree advance
        // never creates one (native transcript rebases must leave their abandoned segments free).
        guard existing != nil || head.key.stream == .worktreeSnapshot else { return head }
        var stream = existing ?? HydrangeaRetentionStreamLedger(
            key: head.key, writerDeviceID: storedKey.writerDeviceID)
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
                        v: declared.v, retainedRestoreRoots: uniqueRoots),
                    ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)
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
                        keyMissing: head.keyMissing, retention: rehydrated,
                        ownerDeviceID: head.ownerDeviceID, keyGeneration: head.keyGeneration)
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
        heads: [HydrangeaStoredHeadKey: HydrangeaHead],
        additionalClosureRoots: [String] = []
    ) throws -> HydrangeaRetentionLedger {
        guard let key = keyProvider(project) else {
            throw HydrangeaStoreError.keyMissing(project)
        }
        let urls = try garbageCollectionBlobFiles(in: manifestsDir(project))
            .sorted { $0.path < $1.path }
        // The same compact graph GC reads, synchronized with this listing without suspending:
        // after a GC pass it costs one stat per manifest instead of a second full decode.
        let synchronized = manifestGraphCache.graphs[
            project, default: HydrangeaManifestGraph(key: key)
        ].synchronize(with: urls, project: project, key: key)
        if let unreadable = synchronized.unreadable {
            throw HydrangeaStoreError.io(
                "retention adoption cannot audit manifest \(unreadable)")
        }
        let graph = manifestGraphCache.graphs[project] ?? HydrangeaManifestGraph(key: key)

        var reached = [Bool](repeating: false, count: graph.nodes.count)
        for id in heads.values.map(\.manifestID).sorted() {
            // Each head walks its own chain; one missing anywhere fails the whole audit.
            var cursor = graph.presentNode(id)
            if cursor == nil {
                throw HydrangeaStoreError.io(
                    "retention adoption cannot reach head manifest \(id)")
            }
            while let node = cursor, !reached[Int(node)] {
                reached[Int(node)] = true
                guard let parent = graph.parentNode(node) else { break }
                guard graph.nodes[Int(parent)].present else {
                    throw HydrangeaStoreError.io(
                        "retention adoption cannot reach head manifest \(graph.idString(parent))")
                }
                cursor = parent
            }
        }
        // The extra roots are the advance's own before/after pair. A missing one is not a hole in
        // the audit — there is simply nothing of it here to preserve — so it is skipped, not
        // thrown on, unlike a head this store claims to hold.
        for id in additionalClosureRoots.sorted() {
            var cursor = graph.presentNode(id)
            while let node = cursor, graph.nodes[Int(node)].present, !reached[Int(node)] {
                reached[Int(node)] = true
                cursor = graph.parentNode(node)
            }
        }

        // Stage 2a is worktree-only: history, native-transcript, and lock severances keep their
        // Stage-1 collectability and do not acquire pages merely because this project was adopted.
        var streams: [HydrangeaStoredHeadKey: HydrangeaRetentionStreamLedger] = [:]
        for (storedKey, head) in heads where head.key.stream == .worktreeSnapshot {
            var stream = HydrangeaRetentionStreamLedger(
                key: head.key, writerDeviceID: storedKey.writerDeviceID)
            stream.head = HydrangeaRetentionHeadStamp(head)
            if let declared = Self.recognisedRetention(head) {
                stream.advertisedRoots = declared.retainedRestoreRoots.map(\.manifestID)
                for root in declared.retainedRestoreRoots { stream.record(root, as: .active) }
            }
            streams[storedKey] = stream
        }
        let severed = graph.nodes.indices.filter { index in
            graph.nodes[index].present && !reached[index]
                && graph.nodes[index].stream == .worktreeSnapshot
        }
        let claimedParents = Set(severed.compactMap { graph.parentNode(Int32($0)) })
        let tips = severed.filter { !claimedParents.contains(Int32($0)) }
            .map { (id: graph.idString(Int32($0)), node: graph.nodes[$0], index: Int32($0)) }
            .sorted { $0.id < $1.id }
        for (id, manifest, index) in tips {
            let streamKey = HydrangeaStreamKey(
                projectUUID: project, stream: manifest.stream, sessionID: graph.sessionID(index))
            let storedKey = HydrangeaStoredHeadKey(
                streamKey: streamKey, writerDeviceID: graph.ownerDeviceID(index))
            var stream = streams[storedKey]
                ?? HydrangeaRetentionStreamLedger(
                    key: streamKey, writerDeviceID: storedKey.writerDeviceID)
            // No successor checkpoint is knowable here: the build that severed this segment had
            // no vocabulary to name one. The empty id says exactly that, and never reaches the
            // wire — a legacyPreserved root is not advertised.
            stream.record(
                HydrangeaRetainedRestoreRoot(
                    manifestID: id, ownerGeneration: manifest.ownerGeneration,
                    snapshotSeq: manifest.snapshotSeq, successorCheckpointManifestID: ""),
                as: .legacyPreserved)
            streams[storedKey] = stream
        }
        return HydrangeaRetentionLedger(streams: Array(streams.values)).normalized()
    }

    // MARK: - History branch index (the reconstructible per-writer branch cache)

    private func historyBranchIndexURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent(HydrangeaHistoryBranchIndex.fileName)
    }

    /// Read the project's branch cache, or `nil` when there is nothing this build can trust.
    ///
    /// Missing, unreadable, undecodable, and structurally invalid all answer the same `nil`,
    /// deliberately: the cache is a reconstructible accelerator, so its absence must never block
    /// a capture and its contents must never *by themselves* authorize an object negative. A
    /// caller that wants to negate a tip still has to prove that tip reachable from the exact
    /// writer lane head it is extending.
    public func historyBranchIndex(projectUUID: UUID) -> HydrangeaHistoryBranchIndex? {
        guard pendingEvictions[projectUUID] == nil else { return nil }
        // `try?` flattens the optional the strict loader returns: missing file and read failure
        // both land here as nil, which is the same answer as "nothing to trust".
        guard let bytes = try? loadOptionalDataStrict(from: historyBranchIndexURL(projectUUID)),
            let decoded = try? JSONDecoder().decode(
                HydrangeaHistoryBranchIndex.self, from: bytes),
            let validated = try? decoded.validated()
        else { return nil }
        return validated
    }

    /// Replace the cache with a validated, normalized value in one atomic rename. Called by the
    /// producer only *after* the final segment's head advance, so a crash mid-group leaves a
    /// cache describing the previous head — which the next capture discards and rebuilds.
    public func replaceHistoryBranchIndex(
        _ index: HydrangeaHistoryBranchIndex, projectUUID: UUID
    ) throws {
        try refuseWhileEvicting(projectUUID)
        let validated = try index.validated()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try accountedAtomicWrite(
            try encoder.encode(validated), to: historyBranchIndexURL(projectUUID))
    }
}

// MARK: - History branch index (spec: `history-branch-index.json`)

/// Per-writer "last manifest that carried this branch" cache for the project `history` stream.
///
/// Plaintext (manifest IDs, tips and sequences only — the same class of bookkeeping as
/// `heads.json`), reconstructible by walking the exact local writer lane, and **non-authoritative**:
/// it exists so a branch revisit does not need the bounded backward walk, and nothing here may
/// stand in for reachability the producer has not proven against the lane head it is extending.
public struct HydrangeaHistoryBranchIndex: Sendable, Codable, Equatable {
    public static let fileName = "history-branch-index.json"
    public static let currentVersion = 1

    /// The last capture group on this lane that carried `ref`, and the tip it reached.
    public struct Branch: Sendable, Codable, Equatable {
        /// Full `refs/heads/...` name.
        public let ref: String
        /// The group's **final** segment manifest — the one that became the lane head.
        public let manifestID: String
        public let tipSHA: String
        public let snapshotSeq: UInt64

        public init(ref: String, manifestID: String, tipSHA: String, snapshotSeq: UInt64) {
            self.ref = ref
            self.manifestID = manifestID
            self.tipSHA = tipSHA
            self.snapshotSeq = snapshotSeq
        }
    }

    /// One exact `(writer, owner generation, key generation)` lane. Entries never merge across
    /// lanes: that separation is what stops one writer's cache from authorizing a negative
    /// against another writer's objects.
    public struct Writer: Sendable, Codable, Equatable {
        public let writerDeviceID: String
        public let ownerGeneration: UInt64
        /// The **normalized** key generation (1 when the manifest omitted it); never absent here.
        public let keyGeneration: UInt64
        public let branches: [Branch]

        public init(
            writerDeviceID: String, ownerGeneration: UInt64, keyGeneration: UInt64,
            branches: [Branch]
        ) {
            self.writerDeviceID = writerDeviceID
            self.ownerGeneration = ownerGeneration
            self.keyGeneration = keyGeneration
            self.branches = branches
        }

        /// This lane with its entry for `branch.ref` replaced (or added).
        public func replacing(branch: Branch) -> Writer {
            Writer(
                writerDeviceID: writerDeviceID, ownerGeneration: ownerGeneration,
                keyGeneration: keyGeneration,
                branches: branches.filter { $0.ref != branch.ref } + [branch])
        }
    }

    public let v: Int
    public let writers: [Writer]

    public init(v: Int = HydrangeaHistoryBranchIndex.currentVersion, writers: [Writer]) {
        self.v = v
        self.writers = writers
    }

    /// The cached branch for one exact lane, or nil. Lane coordinates all have to match: a
    /// different writer, owner generation, or key generation is a different lane, not a fallback.
    public func branch(
        ref: String, writerDeviceID: String, ownerGeneration: UInt64, keyGeneration: UInt64
    ) -> Branch? {
        writers.first {
            $0.writerDeviceID == writerDeviceID && $0.ownerGeneration == ownerGeneration
                && $0.keyGeneration == keyGeneration
        }?.branches.first { $0.ref == ref }
    }

    /// This index with `lane`'s entry for `branch.ref` replaced (or added), everything else kept.
    public func replacing(
        branch: Branch, writerDeviceID: String, ownerGeneration: UInt64, keyGeneration: UInt64
    ) -> HydrangeaHistoryBranchIndex {
        var writers = self.writers
        let match = writers.firstIndex {
            $0.writerDeviceID == writerDeviceID && $0.ownerGeneration == ownerGeneration
                && $0.keyGeneration == keyGeneration
        }
        if let match {
            var branches = writers[match].branches.filter { $0.ref != branch.ref }
            branches.append(branch)
            writers[match] = Writer(
                writerDeviceID: writerDeviceID, ownerGeneration: ownerGeneration,
                keyGeneration: keyGeneration, branches: branches)
        } else {
            writers.append(
                Writer(
                    writerDeviceID: writerDeviceID, ownerGeneration: ownerGeneration,
                    keyGeneration: keyGeneration, branches: [branch]))
        }
        return HydrangeaHistoryBranchIndex(v: Self.currentVersion, writers: writers)
    }

    /// This index with `writer`'s whole lane entry substituted, every other lane kept untouched.
    /// A producer that had to rebuild its own lane writes the rebuild back this way: patching one
    /// ref into a file that has lost the rest would leave the cache permanently thinner than the
    /// lane it describes.
    public func replacing(writer: Writer) -> HydrangeaHistoryBranchIndex {
        var writers = self.writers.filter {
            !($0.writerDeviceID == writer.writerDeviceID
                && $0.ownerGeneration == writer.ownerGeneration
                && $0.keyGeneration == writer.keyGeneration)
        }
        writers.append(writer)
        return HydrangeaHistoryBranchIndex(v: Self.currentVersion, writers: writers)
    }

    /// Structural validation plus the frozen sort. Writers order by the UTF-8 bytes of
    /// `writerDeviceID`, then generation; branches order by the UTF-8 bytes of the full ref —
    /// explicitly bytewise, so two devices with different locales encode the same file.
    public func validated() throws -> HydrangeaHistoryBranchIndex {
        guard v == Self.currentVersion else {
            throw HydrangeaStoreError.io("\(Self.fileName): unsupported version \(v)")
        }
        var lanes = Set<String>()
        var sorted: [Writer] = []
        for writer in writers {
            guard !writer.writerDeviceID.isEmpty else {
                throw HydrangeaStoreError.io("\(Self.fileName): empty writer device ID")
            }
            guard writer.ownerGeneration >= 1, writer.keyGeneration >= 1 else {
                throw HydrangeaStoreError.io("\(Self.fileName): generation below 1")
            }
            let lane =
                "\(writer.writerDeviceID)\u{0}\(writer.ownerGeneration)\u{0}\(writer.keyGeneration)"
            guard lanes.insert(lane).inserted else {
                throw HydrangeaStoreError.io("\(Self.fileName): duplicate writer lane")
            }
            var refs = Set<String>()
            for entry in writer.branches {
                guard Self.isFullBranchRef(entry.ref) else {
                    throw HydrangeaStoreError.io("\(Self.fileName): invalid ref \(entry.ref)")
                }
                guard refs.insert(entry.ref).inserted else {
                    throw HydrangeaStoreError.io("\(Self.fileName): duplicate ref \(entry.ref)")
                }
                guard !entry.manifestID.isEmpty, !entry.tipSHA.isEmpty else {
                    throw HydrangeaStoreError.io("\(Self.fileName): empty manifest ID or tip")
                }
                guard entry.snapshotSeq >= 1 else {
                    throw HydrangeaStoreError.io("\(Self.fileName): snapshot sequence below 1")
                }
            }
            sorted.append(
                Writer(
                    writerDeviceID: writer.writerDeviceID, ownerGeneration: writer.ownerGeneration,
                    keyGeneration: writer.keyGeneration,
                    branches: writer.branches.sorted { Self.utf8Less($0.ref, $1.ref) }))
        }
        sorted.sort { lhs, rhs in
            if lhs.writerDeviceID != rhs.writerDeviceID {
                return Self.utf8Less(lhs.writerDeviceID, rhs.writerDeviceID)
            }
            if lhs.ownerGeneration != rhs.ownerGeneration {
                return lhs.ownerGeneration < rhs.ownerGeneration
            }
            return lhs.keyGeneration < rhs.keyGeneration
        }
        return HydrangeaHistoryBranchIndex(v: v, writers: sorted)
    }

    /// Lexicographic order on raw UTF-8 bytes — *not* `String`'s Unicode ordering, which would
    /// make the encoded file depend on the collation rules of whichever build wrote it.
    public static func utf8Less(_ lhs: String, _ rhs: String) -> Bool {
        var left = lhs.utf8.makeIterator()
        var right = rhs.utf8.makeIterator()
        while true {
            switch (left.next(), right.next()) {
            case (nil, nil): return false
            case (nil, _): return true
            case (_, nil): return false
            case (let l?, let r?):
                if l != r { return l < r }
            }
        }
    }

    /// A full branch ref this cache is willing to name: `refs/heads/` plus a nonempty remainder
    /// with no path oddities, control characters, or whitespace.
    public static func isFullBranchRef(_ ref: String) -> Bool {
        let prefix = "refs/heads/"
        guard ref.hasPrefix(prefix) else { return false }
        let name = String(ref.dropFirst(prefix.count))
        guard !name.isEmpty, !name.hasPrefix("/"), !name.hasSuffix("/"), !name.hasSuffix(".lock"),
            !name.contains("//"), !name.contains(".."), !name.contains("@{")
        else { return false }
        for unit in name.utf8 where unit <= 0x20 || unit == 0x7F || unit == 0x5C {
            return false
        }
        return true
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
/// Exact on-disk usage of one project, as ``HydrangeaShardStore`` maintains it between walks.
struct HydrangeaUsageAccount: Equatable {
    /// Where a file sits in the project layout, which decides which figures it moves.
    enum Kind: Equatable {
        case shard
        case manifest
        case quarantined
        /// Bookkeeping, temp files, anything hidden: counted in ``totalBytes`` only.
        case other

        /// Mirrors the viewer's historic tally: non-hidden files at any depth below `objects/`
        /// or `manifests/`, quarantined when their parent directory is `quarantine`.
        init(relativePath path: [String]) {
            guard path.count >= 2, !path.contains(where: { $0.hasPrefix(".") }) else {
                self = .other
                return
            }
            if path[path.count - 2] == "quarantine",
               path[0] == "objects" || path[0] == "manifests"
            {
                self = .quarantined
                return
            }
            switch path[0] {
            case "objects": self = .shard
            case "manifests": self = .manifest
            default: self = .other
            }
        }
    }

    /// Every regular file below the project directory — ``HydrangeaShardStore/strictTotalUsage(now:)``.
    var totalBytes: UInt64 = 0
    var shardCount = 0
    var manifestCount = 0
    var quarantinedCount = 0
    /// Shards, manifests and quarantine — ``HydrangeaStoreUsage/bytes``.
    var blobBytes: UInt64 = 0
    /// Every regular file counted in ``totalBytes``, whatever its kind.
    var fileCount = 0
    var measuredAt: Date
    /// Restored from `usage-account.json` on the strength of its fingerprint and not yet
    /// confirmed by a strict walk. Served as is until the deferred re-measure replaces it, never
    /// aged out by ``HydrangeaShardStore/usageReconcileInterval`` (the re-measure is the
    /// reconcile), and never written back: re-fingerprinting it would launder it into a trusted
    /// snapshot.
    var restoredUnverified = false
    /// A placeholder, not a measurement: no trustworthy account existed, so the strict walk was
    /// deferred (``HydrangeaShardStore/setUsageMeasurementDeferred(_:)``) and this holds the
    /// project's place — every figure is zero and means *unknown*. Always also
    /// ``restoredUnverified``, so the deferred walk, the mutation tracking beside it and the
    /// budget handler treat it as they treat a restored account; unlike one, it is never served:
    /// ``HydrangeaShardStore/accountedUsage(_:now:)`` throws ``HydrangeaUsageNotYetMeasured``
    /// while it stands, and a mutation is recorded for the walk instead of being applied to it.
    var unmeasured = false
    /// How many launches this figure has been carried across without a strict walk confirming it:
    /// 0 for a measured account; for a restored one, the `unverifiedGenerations` of the file it
    /// came from. The clean-quit flush writes a restored-unverified account only at 0, as 1 (one
    /// at 1 that changed is not written: ``HydrangeaShardStore/flushUsageAccounts(atQuit:)``), and
    /// ``HydrangeaShardStore/restoreUsageAccount(_:)`` declines a file at 2 or more.
    var unverifiedGenerations = 0

    /// `false` on overflow, leaving the account unusable.
    mutating func add(_ bytes: UInt64, kind: Kind) -> Bool {
        let total = totalBytes.addingReportingOverflow(bytes)
        guard !total.overflow else { return false }
        totalBytes = total.partialValue
        fileCount += 1
        guard kind != .other else { return true }
        let blob = blobBytes.addingReportingOverflow(bytes)
        guard !blob.overflow else { return false }
        blobBytes = blob.partialValue
        switch kind {
        case .shard: shardCount += 1
        case .manifest: manifestCount += 1
        case .quarantined: quarantinedCount += 1
        case .other: break
        }
        return true
    }

    /// `false` when the file was never counted — the account has drifted from the disk.
    mutating func remove(_ bytes: UInt64, kind: Kind) -> Bool {
        guard totalBytes >= bytes, fileCount > 0 else { return false }
        totalBytes -= bytes
        fileCount -= 1
        guard kind != .other else { return true }
        guard blobBytes >= bytes else { return false }
        blobBytes -= bytes
        switch kind {
        case .shard:
            guard shardCount > 0 else { return false }
            shardCount -= 1
        case .manifest:
            guard manifestCount > 0 else { return false }
            manifestCount -= 1
        case .quarantined:
            guard quarantinedCount > 0 else { return false }
            quarantinedCount -= 1
        case .other: break
        }
        return true
    }
}

struct HydrangeaUsageMeasurementFailure {
    var message: String
    var at: Date
    var fallback: HydrangeaStoreUsage
}

/// `<project>/usage-account.json`: a measured ``HydrangeaUsageAccount`` and the fingerprint of the
/// directories it was measured against, so the next launch can trust it instead of walking the
/// project before the node starts.
struct HydrangeaPersistedUsageAccount: Codable, Equatable {
    var version: Int
    var project: UUID
    var measuredAt: Date
    /// Every counted regular file, whatever its kind.
    var files: Int
    var totalBytes: UInt64
    /// Shards, manifests and quarantine.
    var blobBytes: UInt64
    var shardCount: Int
    var manifestCount: Int
    var quarantinedCount: Int
    var fingerprint: HydrangeaUsageFingerprint
    /// Absent (or 0) for an account a strict walk measured; 1 for one the clean-quit flush wrote
    /// from a restored-unverified account that came from a verified file (a generation-1 account
    /// that changed is not written again, so in practice no file carries more than 1). A file at 2
    /// or more is not restored (``HydrangeaShardStore/restoreUsageAccount(_:)``). Optional so that a file
    /// without it decodes, and a build that does not know the key ignores it.
    var unverifiedGenerations: Int? = nil
}

/// What ``HydrangeaPersistedUsageAccount`` was true of, cheaply read: the directories whose entries
/// decide the figures (`manifests/`, `objects/`, `quarantine/` and the two quarantines below the
/// first two) by modification time and entry count (capped), the project directory's own entry
/// count, and the format version. A directory's modification time moves when an entry is created,
/// removed or renamed directly in it, which is how a fan-out directory appearing, a quarantine
/// move or a file dropped in behind the store's back shows; a blob written into an existing fan-out
/// directory does not — which is what the deferred strict re-measure is for.
struct HydrangeaUsageFingerprint: Codable, Equatable {
    struct Directory: Codable, Equatable {
        var name: String
        var present: Bool
        /// Seconds since 1970, as the file system reported it.
        var mtime: Double
        var entries: Int
    }

    var formatVersion: Int
    /// Entries of the project directory, without `usage-account.json` and temp files.
    var rootEntries: Int
    var directories: [Directory]

    /// The first thing that differs from `other`, named for the log; nil when they match.
    func firstDifference(from other: HydrangeaUsageFingerprint) -> String? {
        if formatVersion != other.formatVersion { return "format version" }
        if rootEntries != other.rootEntries { return "project entries" }
        for directory in directories {
            guard let current = other.directories.first(where: { $0.name == directory.name }) else {
                return "\(directory.name) missing"
            }
            if directory.present != current.present { return "\(directory.name) presence" }
            if directory.mtime != current.mtime { return "\(directory.name) mtime" }
            if directory.entries != current.entries { return "\(directory.name) entries" }
        }
        return directories.count == other.directories.count ? nil : "directory set"
    }
}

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

public struct HydrangeaStoreTotalUsage: Sendable, Equatable {
    public let bytesTotal: UInt64
    public let bytesByProject: [UUID: UInt64]

    /// A store that holds nothing: a known zero (a sibling root that does not exist yet), never a
    /// stand-in for usage that is unknown.
    package static let zero = HydrangeaStoreTotalUsage(bytesTotal: 0, bytesByProject: [:])
}

/// What ``HydrangeaShardStore/strictUsageReading(now:)`` knows: the measured projects' usage, and
/// the projects (sorted by UUID) whose strict walk is still deferred. `measured.bytesTotal` is a
/// *lower bound* of the store's total whenever `unmeasured` is not empty — a display figure at best.
public struct HydrangeaStoreUsageReading: Sendable, Equatable {
    public let measured: HydrangeaStoreTotalUsage
    public let unmeasured: [UUID]
    public let projectCount: Int
}

public struct HydrangeaBudgetReservation: Sendable, Equatable {
    public let id: UUID
    public let bytes: UInt64
}

public enum HydrangeaCapacityAdmission: Sendable, Equatable {
    case admitted(HydrangeaBudgetReservation)
    case deferredDiskCap(requiredBytes: UInt64, availableBytes: UInt64)
}

public enum HydrangeaEvictionPreparation: Sendable {
    case prepared(HydrangeaPreparedProjectEviction)
    case busy
    case missing
    case changed
    case unreadable(String)
}

public struct HydrangeaPreparedProjectEviction: Sendable {
    public let token: UUID
    public let projectUUID: UUID
    public let headsDigest: String
    public let bytesBefore: UInt64
}

public struct HydrangeaProjectEvictionResult: Sendable, Equatable {
    public let projectUUID: UUID
    public let bytesFreed: UInt64
}

/// What crash recovery did with each prepared eviction record it found. `unresolved` is the part
/// that must not be swallowed: those projects still have their serving gate on and still have a
/// prepared record on disk, so the next recovery — not silence — is what clears them.
public struct HydrangeaEvictionRecoveryReport: Sendable, Equatable {
    public struct Failure: Sendable, Equatable {
        public let projectUUID: UUID?
        public let message: String

        public init(projectUUID: UUID?, message: String) {
            self.projectUUID = projectUUID
            self.message = message
        }
    }

    /// Projects whose saved heads audited clean and were put back.
    public var restored: [UUID]
    /// Projects finalized as locally evicted, either because the directory was already gone or
    /// because the saved heads could not be honestly restored.
    public var finalized: [UUID]
    public var unresolved: [Failure]

    public init(
        restored: [UUID] = [], finalized: [UUID] = [], unresolved: [Failure] = []
    ) {
        self.restored = restored
        self.finalized = finalized
        self.unresolved = unresolved
    }

    public var isEmpty: Bool {
        restored.isEmpty && finalized.isEmpty && unresolved.isEmpty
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
    /// Nothing the pass reads has changed since this process's last completed pass found nothing
    /// to do: the manifest and object fan-outs, heads.json, the retention ledger, the key, the
    /// mode and the age floors are as that pass left them, and no young blob has come of age.
    /// Neither a completed pass nor a refusal: no deletion, no listing, no lease taken.
    case skippedUnchanged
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
    /// Manifests the pass listed, for the node's adaptive schedule (a project that grew is worth
    /// collecting again at the base interval). Nil where the pass never listed them (turned away
    /// at entry, key missing, a refusal before the warm phase) and for an older payload.
    public var manifestCount: Int?
    /// Highest footprint seen during the pass minus the footprint at its start, as on the
    /// `gc pass` line; nil where the footprint cannot be read and for an older payload.
    public var peakFootprintDeltaBytes: UInt64?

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
        case projectRootSnapshot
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

    /// Stored-key-aware lifecycle classification. A live nil-session worktree lane is a project
    /// root with its own fixed checkpoint bound; archived/unknown project state stays conservative.
    public func lifecycle(of storedHeadKey: HydrangeaStoredHeadKey) -> Lifecycle {
        if storedHeadKey.streamKey.stream == .worktreeSnapshot,
           storedHeadKey.streamKey.sessionID == nil
        {
            return projectLifecycle == .active ? .projectRootSnapshot : projectLifecycle
        }
        return lifecycle(ofSession: storedHeadKey.streamKey.sessionID)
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
    public var ledger: [HydrangeaRetainedRootRecord] {
        // Any outside mutation (append, in-place edit, sort) may move or rename records, so the
        // lookup cache is dropped rather than patched. `record` is the one mutator that knows how
        // to keep it, and re-installs it after its own write.
        didSet { manifestIndexCache = nil }
    }
    /// Sticky, and deliberately one-way in Stage 2a: a writer that cannot speak retention has
    /// advanced this stream, so this member can no longer establish what that writer keeps.
    /// Blocks `.full` retirement for this stream's roots until a later design clears it.
    public var legacyWriterGap: Bool
    /// Writer lane for project-scoped content. Omitted for legacy pages and every singular stream.
    public var writerDeviceID: String?

    /// manifestID -> position of the *first* record carrying it in `ledger` (the one a linear
    /// `first(where:)` would find). Derived, never encoded and never compared; nil means "not
    /// built yet or invalidated". See `ledger.didSet`.
    private var manifestIndexCache: [String: Int]?

    public var storedHeadKey: HydrangeaStoredHeadKey {
        HydrangeaStoredHeadKey(streamKey: key, writerDeviceID: writerDeviceID)
    }

    /// Equality is over the persisted fields only; the lookup cache is derived from `ledger`.
    public static func == (
        lhs: HydrangeaRetentionStreamLedger, rhs: HydrangeaRetentionStreamLedger
    ) -> Bool {
        lhs.key == rhs.key && lhs.head == rhs.head && lhs.advertisedRoots == rhs.advertisedRoots
            && lhs.ledger == rhs.ledger && lhs.legacyWriterGap == rhs.legacyWriterGap
            && lhs.writerDeviceID == rhs.writerDeviceID
    }

    private static func firstIndexByManifestID(
        _ records: [HydrangeaRetainedRootRecord]
    ) -> [String: Int] {
        var index: [String: Int] = [:]
        index.reserveCapacity(records.count)
        for (position, record) in records.enumerated()
        where index[record.root.manifestID] == nil {
            index[record.root.manifestID] = position
        }
        return index
    }

    public init(
        key: HydrangeaStreamKey,
        head: HydrangeaRetentionHeadStamp? = nil,
        advertisedRoots: [String] = [],
        ledger: [HydrangeaRetainedRootRecord] = [],
        legacyWriterGap: Bool = false,
        writerDeviceID: String? = nil
    ) {
        self.key = key
        self.head = head
        self.advertisedRoots = advertisedRoots
        self.ledger = ledger
        self.legacyWriterGap = legacyWriterGap
        self.writerDeviceID = HydrangeaStoredHeadKey.isWriterDiscriminated(key)
            ? writerDeviceID : nil
    }

    private enum CodingKeys: String, CodingKey {
        case key, head, advertisedRoots, ledger, legacyWriterGap, writerDeviceID
    }

    /// Record a root, or move an existing one — but only ever *towards* retention. A root already
    /// `legacyPreserved` is permanent, and a re-declared `retired` root becomes active again
    /// rather than staying deletable, because the declaration is newer evidence than the
    /// retirement was.
    public mutating func record(
        _ root: HydrangeaRetainedRestoreRoot, as state: HydrangeaRetainedRootState
    ) {
        // Take the cache out so the writes below (whose `didSet` clears it) do not force a copy,
        // then put it back: an append adds one entry and a replace keeps the manifest ID, so the
        // index stays exact and a run of `record` calls costs O(1) each after the first.
        var manifestIndex = manifestIndexCache ?? Self.firstIndexByManifestID(ledger)
        manifestIndexCache = nil
        defer { manifestIndexCache = manifestIndex }
        guard let index = manifestIndex[root.manifestID] else {
            ledger.append(HydrangeaRetainedRootRecord(root: root, state: state))
            manifestIndex[root.manifestID] = ledger.count - 1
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
        // One pass over the ledger instead of one scan per advertised id: a page can hold tens of
        // thousands of records, and this runs on every root capture.
        let manifestIndex = manifestIndexCache ?? Self.firstIndexByManifestID(ledger)
        var roots: [HydrangeaRetainedRestoreRoot] = []
        roots.reserveCapacity(advertisedRoots.count)
        for id in advertisedRoots {
            guard let position = manifestIndex[id] else { return nil }
            roots.append(ledger[position].root)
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

    public subscript(key: HydrangeaStoredHeadKey) -> HydrangeaRetentionStreamLedger? {
        streams.first { $0.storedHeadKey == key }
    }

    /// Compatibility projection for callers that still address a singular stream. A
    /// writer-discriminated stream is visible only when it has exactly one page.
    public subscript(key: HydrangeaStreamKey) -> HydrangeaRetentionStreamLedger? {
        let matching = streams.filter { $0.key == key }
        return matching.count == 1 ? matching[0] : nil
    }

    public mutating func upsert(_ stream: HydrangeaRetentionStreamLedger) {
        if let index = streams.firstIndex(where: {
            $0.storedHeadKey == stream.storedHeadKey
        }) {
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
    /// and not on the order records happened to be folded in: streams by
    /// (project, kind, sessionID, writer), roots by the gossip order
    /// `(ownerGeneration, snapshotSeq, manifestID)`.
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
        .sorted { lhs, rhs in
            let left = lhs.storedHeadKey
            let right = rhs.storedHeadKey
            if left != right {
                return HydrangeaShardStore.storedKeyPrecedes(left, right)
            }
            return false
        }
        return copy
    }
}

/// A project's usage has not been measured yet: no trustworthy account exists for it and its strict
/// walk is deferred (``HydrangeaShardStore/setUsageMeasurementDeferred(_:)``), so the store does not
/// know the figure and says so instead of answering zero. Thrown by ``HydrangeaShardStore/strictTotalUsage(now:)``
/// until the walk lands; every consumer reads it as the "usage unknown" it already handles for a
/// failed measure — the budget advertises nothing and reports no pressure, admission defers, an
/// eviction preparation is refused — and none of them may read it as zero.
public struct HydrangeaUsageNotYetMeasured: Error, CustomStringConvertible, Sendable {
    public let project: UUID
    public init(project: UUID) { self.project = project }
    public var description: String {
        "usage not yet measured: project=\(project.uuidString.prefix(8)); strict walk deferred"
    }
}

/// The store's measurement mode, readable and settable from outside its actor so the production
/// factories can switch it on synchronously, before anything can read usage.
private final class HydrangeaUsageModeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var deferred = false
    var isDeferred: Bool { lock.withLock { deferred } }
    /// `true` when the value changed.
    func set(_ value: Bool) -> Bool {
        lock.withLock {
            defer { deferred = value }
            return deferred != value
        }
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
    /// A whole-project drop cannot race an admitted multi-call operation.
    case projectBusy(UUID)
    /// Immediate eviction is forbidden once the project's heads have been retracted, and so is
    /// every write to a project with a pending preparation: the commit would destroy it and a
    /// cancel would restore heads that do not describe it.
    case evictionPending(UUID)
    /// A prepared eviction could not be rolled back honestly — the saved heads name blobs the
    /// store no longer holds, or the sidecar itself is gone. The record was finalized as locally
    /// evicted with empty heads instead of restored.
    case evictionRestoreUnsafe(project: UUID, reason: String)
    /// A two-phase token did not identify the durable prepared record for this project.
    case invalidEvictionPreparation(UUID)
    /// A checkpoint's assertion did not name the head it displaces (with this checkpoint as that
    /// root's successor). Advertisement is what makes every *mirror* keep the severed segment too,
    /// so a severance nobody is told about is refused rather than kept only here.
    case severedRootUndeclared(key: HydrangeaStreamKey, manifestID: String)
    /// A checkpoint declared a root that is neither recorded in this stream's ledger, nor
    /// advertised by the head it displaces, nor that head itself: a retention claim with no
    /// provenance, which this member would have gone on to advertise as its own.
    case retentionRootUnknown(key: HydrangeaStreamKey, manifestID: String)
    /// `advanceHead` was handed a head bounded to the tail of its retained roots (a stated count
    /// above the roots it lists). Only a completed head may be stored.
    case partialRetention(key: HydrangeaStreamKey, manifestID: String)
}
