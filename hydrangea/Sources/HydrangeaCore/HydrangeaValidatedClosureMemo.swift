import Foundation
import HydrangeaProtocol

/// What `HydrangeaService` already proved about a project-history closure, so the 2 s follower and
/// the producer stop re-walking an unchanged lane back to its parentless base on every pass.
///
/// Canary 1032, 17 h idle on the mesh: ~0.9 cores in `HydrangeaRestore.chain(from:projectUUID:)`,
/// one store read (lstat, read, decrypt, custody lookup under the key-directory lock) per manifest
/// of a long closure, three times per producer turn and once per foreign writer every 2 s — for
/// heads that had not moved. Manifests are content-addressed and immutable, so the answer for a
/// given head cannot change while nothing it read has been removed.
///
/// Two tables, one owner (the service), one lock:
///
/// - **Closures**, keyed by exactly what ``HydrangeaRestore/validateHistorySegments(_:pin:)`` reads
///   of a pin — project, writer, owner generation, history head, key generation. An entry is the
///   proven refs map, the closure length, the head's position, and whether every closure shard has
///   been seen present. Written only after validation succeeded; failures are never remembered.
/// - **Chains**, keyed by head manifest ID: the validated closure's entries, so a head that
///   advanced by a few manifests is walked only back to the last validated head and the rest is
///   spliced (``HydrangeaRestore/chain(from:projectUUID:)``).
///
/// Every entry is stamped with a ``Token``: the store's per-project removal generation (bumped by
/// every manifest/shard removal — GC, quarantine, eviction) and this memo's per-project epoch
/// (bumped by ``invalidate(projectUUID:)`` — key purge, key activation, GC pass, mismatch). The
/// token is taken *before* the walk, so anything removed or invalidated while a walk is in flight
/// leaves its result stamped stale and never served.
public final class HydrangeaValidatedClosureMemo: @unchecked Sendable {
    /// Cumulative counters and current retention. `chainStepsSaved` is manifest reads a fresh walk
    /// would have made and the memo answered instead: a closure's whole length on a hit, the
    /// spliced prefix on a chain splice.
    public struct Stats: Sendable, Equatable {
        public var memoHits = 0
        public var memoMisses = 0
        public var chainStepsSaved = 0
        public var chainSplices = 0
        public var invalidations = 0
        public var mismatches = 0
        public var retainedChains = 0
        public var retainedEntries = 0

        public init() {}

        /// `key=value` fields for the hourly notice and the footprint line.
        public var summary: String {
            "closureMemoHits=\(memoHits) closureMemoMisses=\(memoMisses) "
                + "chainStepsSaved=\(chainStepsSaved) chainSplices=\(chainSplices) "
                + "closureMemoInvalidations=\(invalidations) closureMemoMismatches=\(mismatches) "
                + "closureMemoChains=\(retainedChains) closureMemoEntries=\(retainedEntries)"
        }
    }

    /// The validator's whole input from a pin.
    struct ClosureKey: Hashable, Sendable {
        let projectUUID: UUID
        let writer: String
        let ownerGeneration: UInt64
        let historyHeadID: String
        let keyGeneration: UInt64

        init(pin: HydrangeaMaterializationPin) {
            projectUUID = pin.projectUUID
            writer = pin.history.writerDeviceID
            ownerGeneration = pin.history.ownerGeneration
            historyHeadID = pin.history.manifestID
            keyGeneration = pin.history.keyGeneration ?? 1
        }
    }

    /// What an entry was proved against. Equal tokens mean nothing the proof read has been removed
    /// and nothing has invalidated the project since.
    struct Token: Hashable, Sendable {
        let projectUUID: UUID
        let removalGeneration: UInt64
        let epoch: UInt64
    }

    typealias ChainEntries = [(id: String, manifest: HydrangeaManifest)]

    private struct ClosureEntry {
        let proven: [String: String]
        let closureLength: Int
        let headSnapshotSeq: UInt64
        var shardsVerified: Bool
        let token: Token
        var lastUsed: UInt64
    }

    private struct ChainKey: Hashable {
        let projectUUID: UUID
        let headID: String
    }

    private struct ChainEntry {
        let entries: ChainEntries
        let token: Token
        var lastUsed: UInt64
    }

    /// Closure entries are a refs map and four scalars — well under a kilobyte each — so 256 of them
    /// (far more lanes than any mesh holds) cost nothing worth bounding more tightly.
    public static let defaultMaxClosures = 256
    /// Chain entries hold decoded manifests, and a manifest with its shard list is roughly 0.5-2 KiB
    /// resident. 131,072 entries caps the table at about 64-256 MiB in the worst case, and in the
    /// common case it holds one chain per lane. A closure longer than the budget (the 272,919-manifest
    /// project on 1032 could be one) is simply not retained: the closure table still answers its
    /// unchanged head, and only an advanced head pays a full walk.
    public static let defaultMaxChainEntries = 131_072
    /// A lane keeps one chain (storing a head drops the chains it extends), so 16 covers every lane
    /// of a large mesh; the entry budget is the bound that matters.
    public static let defaultMaxChains = 16
    /// How often the service logs ``Stats/summary`` (plus once at the first hit after launch).
    public static let reportInterval: TimeInterval = 3600

    private let lock = NSLock()
    private let maxClosures: Int
    private let maxChainEntries: Int
    private let maxChains: Int
    private var closures: [ClosureKey: ClosureEntry] = [:]
    private var chains: [ChainKey: ChainEntry] = [:]
    private var epochs: [UUID: UInt64] = [:]
    private var useClock: UInt64 = 0
    private var counters = Stats()
    private var lastReportAt: Date?

    public init(
        maxClosures: Int = HydrangeaValidatedClosureMemo.defaultMaxClosures,
        maxChainEntries: Int = HydrangeaValidatedClosureMemo.defaultMaxChainEntries,
        maxChains: Int = HydrangeaValidatedClosureMemo.defaultMaxChains
    ) {
        self.maxClosures = max(maxClosures, 1)
        self.maxChainEntries = max(maxChainEntries, 0)
        self.maxChains = max(maxChains, 0)
    }

    public var stats: Stats { lock.withLock { counters } }

    // MARK: - Process aggregate (the footprint line)

    private static let processLock = NSLock()
    nonisolated(unsafe) private static var processCounters = Stats()

    /// Every memo in the process, summed: what `HydrangeaNode.queueDiagnostics()` puts on the
    /// footprint line. Production runs one service, so this is that service's memo.
    public static var processStats: Stats { processLock.withLock { processCounters } }

    /// Applies one change to this memo's counters and the process aggregate. Caller holds `lock`.
    private func count(_ change: (inout Stats) -> Void) {
        change(&counters)
        Self.processLock.withLock { change(&Self.processCounters) }
    }

    // MARK: - Tokens

    /// The stamp a walk starting now proves against, or nil when the memo must not be used at all
    /// (the store has an eviction pending for the project, or cannot say).
    func token(projectUUID: UUID, removalGeneration: UInt64?) -> Token? {
        guard let removalGeneration else { return nil }
        return lock.withLock {
            Token(
                projectUUID: projectUUID, removalGeneration: removalGeneration,
                epoch: epochs[projectUUID, default: 0])
        }
    }

    /// Caller holds `lock`.
    private func isCurrent(_ stamped: Token, against token: Token) -> Bool {
        stamped == token && epochs[token.projectUUID, default: 0] == token.epoch
    }

    private func nextUse() -> UInt64 {
        useClock &+= 1
        return useClock
    }

    // MARK: - Closures

    /// The proven refs of a closure validated at `token`, or nil (a miss). `headSnapshotSeq` is the
    /// head position the caller just read fresh from the store: an entry that disagrees with it is
    /// a mismatch, which drops everything held for the project. `requireShards` misses an entry
    /// whose closure shards have not been seen present (the classifier's probe never checks them).
    func closure(
        _ key: ClosureKey, headSnapshotSeq: UInt64, token: Token?, requireShards: Bool
    ) -> [String: String]? {
        lock.withLock {
            guard let token, var entry = closures[key] else {
                count { $0.memoMisses += 1 }
                return nil
            }
            guard isCurrent(entry.token, against: token) else {
                closures[key] = nil
                count { $0.memoMisses += 1 }
                return nil
            }
            guard entry.headSnapshotSeq == headSnapshotSeq else {
                count { $0.mismatches += 1; $0.memoMisses += 1 }
                invalidateLocked(key.projectUUID)
                return nil
            }
            guard !requireShards || entry.shardsVerified else {
                count { $0.memoMisses += 1 }
                return nil
            }
            entry.lastUsed = nextUse()
            closures[key] = entry
            let saved = entry.closureLength
            count { $0.memoHits += 1; $0.chainStepsSaved += saved }
            return entry.proven
        }
    }

    /// Remember a closure that just validated. A token gone stale during the walk stores nothing.
    func storeClosure(
        _ key: ClosureKey, proven: [String: String], closureLength: Int, headSnapshotSeq: UInt64,
        shardsVerified: Bool, token: Token?
    ) {
        lock.withLock {
            guard let token, epochs[token.projectUUID, default: 0] == token.epoch else { return }
            let verified = shardsVerified
                || (closures[key].map { $0.shardsVerified && $0.token == token } ?? false)
            closures[key] = ClosureEntry(
                proven: proven, closureLength: closureLength, headSnapshotSeq: headSnapshotSeq,
                shardsVerified: verified, token: token, lastUsed: nextUse())
            while closures.count > maxClosures,
                let oldest = closures.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key
            {
                closures[oldest] = nil
            }
        }
    }

    /// Record that every shard of the closure validated at `token` was present.
    func markShardsVerified(_ key: ClosureKey, token: Token?) {
        lock.withLock {
            guard let token, var entry = closures[key], isCurrent(entry.token, against: token)
            else { return }
            entry.shardsVerified = true
            closures[key] = entry
        }
    }

    // MARK: - Chains

    /// The validated chain ending at `headID`, oldest → newest, or nil. An entry that does not
    /// describe what it claims to — not ending at `headID`, or not starting parentless — is a
    /// mismatch: it is dropped and the caller keeps walking the store.
    func chain(projectUUID: UUID, headID: String, token: Token) -> ChainEntries? {
        lock.withLock {
            let key = ChainKey(projectUUID: projectUUID, headID: headID)
            guard var entry = chains[key] else { return nil }
            guard isCurrent(entry.token, against: token) else {
                removeChainLocked(key)
                return nil
            }
            guard let last = entry.entries.last, last.id == headID,
                entry.entries[0].manifest.parentManifest == nil
            else {
                count { $0.mismatches += 1 }
                removeChainLocked(key)
                return nil
            }
            entry.lastUsed = nextUse()
            chains[key] = entry
            let saved = entry.entries.count
            count { $0.chainSplices += 1; $0.chainStepsSaved += saved }
            return entry.entries
        }
    }

    /// Retain a validated closure's chain under its head. Chains of the same project that this one
    /// extends are dropped (it holds them as a prefix); least-recently-used chains go until the
    /// budget fits. A chain longer than the whole budget is not retained.
    func storeChain(_ entries: ChainEntries, projectUUID: UUID, token: Token?) {
        lock.withLock {
            guard let token, epochs[token.projectUUID, default: 0] == token.epoch,
                let head = entries.last, !entries.isEmpty,
                entries.count <= maxChainEntries, maxChains > 0
            else { return }
            for (key, existing) in chains where key.projectUUID == projectUUID {
                let length = existing.entries.count
                if length <= entries.count, entries[length - 1].id == key.headID {
                    removeChainLocked(key)
                }
            }
            let key = ChainKey(projectUUID: projectUUID, headID: head.id)
            removeChainLocked(key)
            while !chains.isEmpty,
                chains.count >= maxChains
                    || counters.retainedEntries + entries.count > maxChainEntries,
                let oldest = chains.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key
            {
                removeChainLocked(oldest)
            }
            chains[key] = ChainEntry(entries: entries, token: token, lastUsed: nextUse())
            let added = entries.count
            count { $0.retainedChains += 1; $0.retainedEntries += added }
        }
    }

    /// Caller holds `lock`.
    private func removeChainLocked(_ key: ChainKey) {
        guard let removed = chains.removeValue(forKey: key) else { return }
        let dropped = removed.entries.count
        count { $0.retainedChains -= 1; $0.retainedEntries -= dropped }
    }

    // MARK: - Invalidation

    /// Forget everything proved for a project and stale every walk in flight for it.
    public func invalidate(projectUUID: UUID) {
        lock.withLock { invalidateLocked(projectUUID) }
    }

    /// Caller holds `lock`.
    private func invalidateLocked(_ projectUUID: UUID) {
        epochs[projectUUID, default: 0] &+= 1
        closures = closures.filter { $0.key.projectUUID != projectUUID }
        for key in chains.keys where key.projectUUID == projectUUID { removeChainLocked(key) }
        count { $0.invalidations += 1 }
    }

    // MARK: - Reporting

    /// The notice to log now, if one is due: at the first hit after launch, then once per
    /// ``reportInterval``.
    func takeReport(now: Date = Date()) -> String? {
        lock.withLock {
            if let last = lastReportAt {
                guard now.timeIntervalSince(last) >= Self.reportInterval else { return nil }
            } else {
                guard counters.memoHits > 0 else { return nil }
            }
            lastReportAt = now
            return "HYDRANGEA closure memo: \(counters.summary)"
        }
    }
}
