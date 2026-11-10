import Foundation
import HydrangeaProtocol

// Publication discipline for a project's two metadata files, `heads.json` and
// `retention-roots.json` (incident S4, brief M5 phase 1).
//
// Both files are still whole-file JSON replaced atomically; phase 1 changes *how often* and *how
// much work* each publication costs, never what a publication means:
//
// - One strict snapshot per transaction. A transaction reads each file at most once and threads
//   that snapshot through validation, folding, and the write decision. It never answers from a
//   cache: the store has no proof it is the only writer of these files (another process, or an
//   edit behind its back, may have replaced them), so cached state is not mutation authority.
// - Semantic no-op detection before sort, encode, and write. A file is written only when the
//   transaction's result differs from the snapshot it read. Validation is never skipped for an
//   apparent duplicate: the no-op decision is taken after every check has run.
// - Bounded same-project batching (`HydrangeaShardStore.publishHeads`). Publications the caller
//   already holds are validated one by one, in order, each against the state the previous ones
//   produced, exactly as separate calls would see it; every fold runs, so every displaced root a
//   publication records stays recorded even when a later publication in the batch moves the same
//   stream again. Only the intermediate *file writes* are coalesced. A publication reported
//   `.published` is durable when the call returns; nothing is deferred.
// - Ordering is unchanged: additive transactions write the ledger before the heads, retirement
//   writes the heads before the ledger, so a tear can still only over-pin.
// - Any failure after the first write drops both convenience caches (see the store).

/// One head publication a batch can carry. Each case is exactly one of the store's single-call
/// publication entry points, with the same validation and the same meaning.
public enum HydrangeaHeadPublication: Sendable, Equatable {
    /// `HydrangeaShardStore.advanceHead(_:)`.
    case advance(HydrangeaHead)
    /// `HydrangeaShardStore.advanceHeadWithRetention(_:)`.
    case checkpoint(HydrangeaHead)
    /// `HydrangeaShardStore.advanceProjectContentHeads(history:root:)`.
    case projectContentPair(history: HydrangeaHead, root: HydrangeaHead)

    public var projectUUID: UUID {
        switch self {
        case .advance(let head), .checkpoint(let head): head.key.projectUUID
        case .projectContentPair(let history, _): history.key.projectUUID
        }
    }
}

/// What happened to one publication of a `publishHeads` call.
public enum HydrangeaHeadPublicationResult: Sendable {
    /// Durably published: both files of the transaction that carried it have landed (or needed
    /// no write because the snapshot already said the same thing).
    case published
    /// Refused by validation, exactly as the single-call entry point would have thrown. It
    /// changed nothing, and later publications were validated as if it had never been offered.
    case rejected(any Error)
    /// Valid, but the transaction carrying it failed to commit. When the error is a
    /// `HydrangeaDurableFileWriter.Failure` its `outcome` says whether anything was renamed into
    /// place; either way the caller must treat the publication as not known to be durable.
    case failed(any Error)
    /// Never validated: an earlier transaction in the same call failed to commit, and the store
    /// stops rather than building on a state it no longer knows.
    case notAttempted

    public var isPublished: Bool {
        if case .published = self { return true }
        return false
    }
}

/// Bounds on one batched metadata transaction.
public enum HydrangeaShardMetadataBatching {
    /// Publications (accepted or rejected) validated against one snapshot before it is committed
    /// and a fresh one is read. Bounds the per-publication validation work a single transaction
    /// can accumulate and the number of callers one failed write can fail at once.
    public static let maximumPublicationsPerTransaction = 64
}

/// What one strict read of `retention-roots.json` answered. `unreadable` is never collapsed into
/// `absent`: that is the mistake that would turn a corrupt file into a licence to delete.
enum HydrangeaShardMetadataLedgerState {
    case absent
    case present(HydrangeaRetentionLedger)
    case unreadable(any Error)

    var ledger: HydrangeaRetentionLedger? {
        if case .present(let ledger) = self { return ledger }
        return nil
    }
}

/// Work counters for the two metadata files. Observability for tests and the benchmark
/// (`scripts/diagnostics/shard-metadata-benchmark.swift`); never consulted by production logic.
struct HydrangeaShardMetadataCounters: Equatable, Sendable {
    /// `heads.json` reads that actually read the file (memo hits are not counted).
    var strictHeadsReads = 0
    /// `retention-roots.json` strict reads.
    var strictLedgerReads = 0
    /// Encodes, each of which was followed by exactly one durable replacement attempt.
    var headsEncodes = 0
    var ledgerEncodes = 0
    var headsBytesWritten: UInt64 = 0
    var ledgerBytesWritten: UInt64 = 0
    /// Snapshot-based transactions committed or attempted.
    var transactions = 0
    /// Transactions whose result equalled their snapshot, so neither file was written.
    var noOpTransactions = 0
    /// Per-file writes a transaction skipped because that file's result equalled its snapshot.
    var skippedHeadsWrites = 0
    var skippedLedgerWrites = 0
    /// Strict-head loads that were *eligible* for the memo and did not get it, by reason
    /// (`noEntry`, `fingerprint:heads`, `fingerprint:ledger`, `key`, `dropped:<kind>`,
    /// `migrationNeeded`) — see ``HydrangeaStrictHeadsMemoStats``. Mutating loads never count.
    var missBy: [String: Int] = [:]
    /// Committed transactions that replaced `heads.json`: each is exactly one durable rename
    /// (temp write, `fsync`, rename). The denominator of the coalescing ratio.
    var headsCommits = 0
    /// `retention-roots.json` replacements that landed (each one durable rename and one fsync). A
    /// heads-only commit that left the ledger unchanged adds none — only a ledger mutation (a
    /// worktree-snapshot head's stamp included) writes it (1037 K).
    var ledgerWrites = 0
    /// Head publications that rode a transaction another publication had already opened (every
    /// committed publication after the first in its transaction). Zero for single-call publishes;
    /// `headsCoalesced / headsCommits` is what a batch saved in commits.
    var headsCoalesced = 0
    /// Publication snapshots served from a verified strict-heads memo entry instead of decoding
    /// `heads.json` and `retention-roots.json` (1037 E, see `openMetadataTransaction`).
    var memoSnapshots = 0
    /// `heads.json` entries re-encoded by a commit, and entries whose cached bytes were spliced in
    /// unchanged (the incremental encoder, `encodedHeads(_:projectUUID:)`).
    var headsEntriesEncoded = 0
    var headsEntriesReused = 0
    /// Within re-encoded `heads.json` entries, retained roots encoded versus spliced from the
    /// entry's cached list (Canary 1040: a checkpoint lengthens one head's list by one root).
    var headsRetainedRootsEncoded = 0
    var headsRetainedRootsReused = 0
    /// Ledger pages per encode whose record array needed at least one record encoded, versus
    /// pages whose records were all reused — by storage identity or the cached element bytes
    /// (Canary 1040, `encodedLedger(_:projectUUID:)`). A stamp-only commit adds only to
    /// `ledgerPagesReused`; a checkpoint adds one page to `ledgerPagesEncoded`.
    var ledgerPagesEncoded = 0
    var ledgerPagesReused = 0
    /// The same split per record: the work a ledger write actually did.
    var ledgerRecordsEncoded = 0
    var ledgerRecordsReused = 0
}

/// The strict-heads memo's miss reasons, summed over every store in the process: what
/// `HydrangeaNode.queueDiagnostics()` puts on the footprint line as `strictHeadsMemoMissBy=[…]`.
///
/// Canary 1035 spent 621 ticks in one capture re-decoding `heads.json` and `retention-roots.json`
/// behind a memo that should have held; this is what names the reason next time instead of
/// leaving it to a hypothesis. Observability only — nothing reads it to decide anything.
public struct HydrangeaStrictHeadsMemoStats: Sendable, Equatable {
    public var missBy: [String: Int] = [:]
    /// Process-wide sums of ``HydrangeaShardMetadataCounters/headsCommits``,
    /// ``HydrangeaShardMetadataCounters/headsCoalesced`` and
    /// ``HydrangeaShardMetadataCounters/memoSnapshots`` (1037 E): the soak reads the commit ratio
    /// and how many publications skipped the decode off the footprint line.
    public var headsCommits = 0
    public var headsCoalesced = 0
    public var snapshotMemoHits = 0
    /// Process-wide sum of ``HydrangeaShardMetadataCounters/ledgerWrites`` (1037 K).
    public var ledgerWrites = 0
    /// Process-wide sums of ``HydrangeaShardMetadataCounters/ledgerPagesEncoded``,
    /// ``HydrangeaShardMetadataCounters/ledgerPagesReused`` and
    /// ``HydrangeaShardMetadataCounters/ledgerRecordsEncoded`` (Canary 1040): the soak reads how
    /// much of each ledger write was actually encoded.
    public var ledgerPagesEncoded = 0
    public var ledgerPagesReused = 0
    public var ledgerRecordsEncoded = 0

    public init(
        missBy: [String: Int] = [:], headsCommits: Int = 0, headsCoalesced: Int = 0,
        snapshotMemoHits: Int = 0, ledgerWrites: Int = 0, ledgerPagesEncoded: Int = 0,
        ledgerPagesReused: Int = 0, ledgerRecordsEncoded: Int = 0
    ) {
        self.missBy = missBy
        self.headsCommits = headsCommits
        self.headsCoalesced = headsCoalesced
        self.snapshotMemoHits = snapshotMemoHits
        self.ledgerWrites = ledgerWrites
        self.ledgerPagesEncoded = ledgerPagesEncoded
        self.ledgerPagesReused = ledgerPagesReused
        self.ledgerRecordsEncoded = ledgerRecordsEncoded
    }

    /// `strictHeadsMemoMissBy=[dropped:manifestPut=3,noEntry=1]`: non-zero reasons only, sorted by
    /// name so the line is stable between samples — followed by
    /// `headsCommits=N headsCoalesced=M snapshotMemoHits=K` once any heads commit or memo-served
    /// publication snapshot has happened, then — once any ledger encode has happened —
    /// `ledgerPagesEncoded=E ledgerPagesReused=R ledgerRecordsEncoded=C` right after
    /// `ledgerWrites=`. nil while there is nothing to say.
    public var summary: String? {
        var parts: [String] = []
        let present = missBy.filter { $0.value > 0 }.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
        if !present.isEmpty {
            parts.append("strictHeadsMemoMissBy=[\(present.joined(separator: ","))]")
        }
        let ledgerEncoding = ledgerPagesEncoded > 0 || ledgerPagesReused > 0
            || ledgerRecordsEncoded > 0
        if headsCommits > 0 || headsCoalesced > 0 || snapshotMemoHits > 0 || ledgerWrites > 0
            || ledgerEncoding
        {
            parts.append(
                "headsCommits=\(headsCommits) headsCoalesced=\(headsCoalesced) snapshotMemoHits=\(snapshotMemoHits) ledgerWrites=\(ledgerWrites)"
            )
        }
        if ledgerEncoding {
            parts.append(
                "ledgerPagesEncoded=\(ledgerPagesEncoded) ledgerPagesReused=\(ledgerPagesReused) ledgerRecordsEncoded=\(ledgerRecordsEncoded)"
            )
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static let processLock = NSLock()
    nonisolated(unsafe) private static var processCounters = HydrangeaStrictHeadsMemoStats()

    public static var processStats: HydrangeaStrictHeadsMemoStats {
        processLock.withLock { processCounters }
    }

    static func record(_ reason: String) {
        processLock.withLock { processCounters.missBy[reason, default: 0] += 1 }
    }

    /// Adds one store's heads-commit deltas to the process-wide sums.
    static func recordHeads(commits: Int = 0, coalesced: Int = 0, memoSnapshots: Int = 0) {
        guard commits != 0 || coalesced != 0 || memoSnapshots != 0 else { return }
        processLock.withLock {
            processCounters.headsCommits += commits
            processCounters.headsCoalesced += coalesced
            processCounters.snapshotMemoHits += memoSnapshots
        }
    }

    /// Adds `retention-roots.json` replacements that landed to the process-wide sum.
    static func recordLedger(writes: Int) {
        guard writes != 0 else { return }
        processLock.withLock { processCounters.ledgerWrites += writes }
    }

    /// Adds one ledger encode's page and record split to the process-wide sums.
    static func recordLedgerEncoding(pagesEncoded: Int, pagesReused: Int, recordsEncoded: Int) {
        guard pagesEncoded != 0 || pagesReused != 0 || recordsEncoded != 0 else { return }
        processLock.withLock {
            processCounters.ledgerPagesEncoded += pagesEncoded
            processCounters.ledgerPagesReused += pagesReused
            processCounters.ledgerRecordsEncoded += recordsEncoded
        }
    }
}

/// One strict snapshot of a project's metadata and the working copy a transaction mutates.
///
/// Pure value logic: the store does all I/O, validation, and folding; this type only remembers
/// what was read, tracks what a publication touched (so a rejected one can be rolled back without
/// copying the whole map), and decides what — if anything — must be written.
struct HydrangeaShardMetadataTransaction {
    let projectUUID: UUID
    /// The single key-provider read the snapshot's migration ran with.
    let projectKey: HydrangeaCrypto.ProjectKey?
    let baseHeads: [HydrangeaStoredHeadKey: HydrangeaHead]
    let baseLedger: HydrangeaShardMetadataLedgerState
    var heads: [HydrangeaStoredHeadKey: HydrangeaHead]
    var ledger: HydrangeaShardMetadataLedgerState
    /// Whether `heads` holds any writer-discriminated lane — the gate on the strict loader's
    /// ledger-migration check, kept current so a batch never rescans the map to answer it.
    private(set) var hasWriterDiscriminatedHeads: Bool
    /// Publications validated against this snapshot so far (accepted or rejected).
    private(set) var publicationCount = 0

    init(
        projectUUID: UUID, projectKey: HydrangeaCrypto.ProjectKey?,
        heads: [HydrangeaStoredHeadKey: HydrangeaHead], ledger: HydrangeaShardMetadataLedgerState
    ) {
        self.projectUUID = projectUUID
        self.projectKey = projectKey
        self.baseHeads = heads
        self.baseLedger = ledger
        self.heads = heads
        self.ledger = ledger
        self.hasWriterDiscriminatedHeads = heads.keys.contains {
            HydrangeaStoredHeadKey.isWriterDiscriminated($0.streamKey)
        }
    }

    mutating func setHead(_ head: HydrangeaHead, for key: HydrangeaStoredHeadKey) {
        heads[key] = head
        if HydrangeaStoredHeadKey.isWriterDiscriminated(key.streamKey) {
            hasWriterDiscriminatedHeads = true
        }
    }

    /// Enough to undo one publication: the prior value of each head it may write and the prior
    /// ledger (a struct copy; the streams array is copied only if the publication folds).
    struct Mark {
        fileprivate let heads: [(HydrangeaStoredHeadKey, HydrangeaHead?)]
        fileprivate let ledger: HydrangeaShardMetadataLedgerState
        fileprivate let hasWriterDiscriminatedHeads: Bool
    }

    mutating func mark(touching keys: [HydrangeaStoredHeadKey]) -> Mark {
        publicationCount += 1
        return Mark(
            heads: keys.map { ($0, heads[$0]) }, ledger: ledger,
            hasWriterDiscriminatedHeads: hasWriterDiscriminatedHeads)
    }

    mutating func rollback(to mark: Mark) {
        for (key, head) in mark.heads { heads[key] = head }
        ledger = mark.ledger
        hasWriterDiscriminatedHeads = mark.hasWriterDiscriminatedHeads
    }

    /// The writes this transaction needs. Throws when the result would overwrite a ledger the
    /// snapshot could not read: the pre-phase-1 commit re-read the file before writing and failed
    /// there, and a write must never paper over an unreadable ledger.
    func writePlan() throws -> HydrangeaShardMetadataWritePlan {
        var plan = HydrangeaShardMetadataWritePlan()
        // Dictionary equality: a count check and one lookup per entry. No sort, no encode.
        plan.writesHeads = heads != baseHeads
        if case .present(let working) = ledger {
            switch baseLedger {
            case .unreadable(let error):
                throw error
            case .present(let base) where working == base:
                // Nothing folded changed the ledger: no normalization, no encode, no write.
                plan.committedLedger = base
            case .present, .absent:
                // Canonical bytes are a function of content, so only a real difference is
                // normalized — and a normalized result equal to the snapshot is still no write.
                // `canonicalLedger` is `normalized()` value for value, but leaves an
                // already-ordered page's storage (and manifest index) as it was, so the encoder
                // recognises untouched pages by identity and the next fold keeps its index
                // (Canary 1040).
                let normalized = HydrangeaShardStore.canonicalLedger(working)
                if normalized == baseLedger.ledger {
                    plan.committedLedger = baseLedger.ledger
                } else {
                    plan.ledgerToWrite = normalized
                    plan.committedLedger = normalized
                }
            }
        }
        return plan
    }

    /// A page this build would migrate on its next strict load: a writer-discriminated stream
    /// with no writer lane. A batch never folds past one, because the sequential semantics are
    /// "load (which migrates and writes), then advance" and a batch cannot reproduce that write.
    static func requiresLegacyMigration(_ ledger: HydrangeaRetentionLedger?) -> Bool {
        ledger?.streams.contains {
            HydrangeaStoredHeadKey.isWriterDiscriminated($0.key) && $0.writerDeviceID == nil
        } ?? false
    }

    /// The same check for the one page a publication touched, so a batch can close its
    /// transaction right after the publication that creates such a page.
    func touchedLegacyPage(_ key: HydrangeaStoredHeadKey) -> Bool {
        guard HydrangeaStoredHeadKey.isWriterDiscriminated(key.streamKey),
            key.writerDeviceID == nil, let ledger = ledger.ledger
        else { return false }
        return ledger[key] != nil
    }
}

/// What a transaction must write. `committedLedger` is what the ledger cache may publish after a
/// successful commit: the canonical bytes just written, or the snapshot when nothing changed.
struct HydrangeaShardMetadataWritePlan {
    var writesHeads = false
    var ledgerToWrite: HydrangeaRetentionLedger?
    var committedLedger: HydrangeaRetentionLedger?

    var isNoOp: Bool { !writesHeads && ledgerToWrite == nil }
}
