import Foundation

// Session-history compaction: what was judged and when, a cheap pre-estimate of whether a real
// pass can pay, and the sweep's pacing and summary line (canary 1034).
//
// Canary 1034 at 4.6 h: the compaction sweep had declined 658 distinct sessions in three hours.
// 599 were under the size floor (a manifest walk, cheap). The other ~58 had each been staged
// (`stageChainObjects` decrypting every chain shard and `git index-pack --fix-thin --stdin`
// against it) and re-packed, only to decline with `freed ≈ added` (`freed=2707809
// added=2707811`): chains that were already thin against the lane, mostly chains this device had
// compacted in an earlier launch. The decline was an in-memory Set, so every launch re-judged
// them, and a successful compaction was not remembered at all. The host's phys swung 1.7 to
// 3.9 GB every minute under `durability-pass` while it did.
//
// Three parts, none of which changes what a real pass decides:
//
// 1. ``HydrangeaCompactionLedger``: every decision about a chain head is recorded, in a file, and
//    honoured until the chain moves past that head (see `standingJudgement`).
// 2. ``HydrangeaCompactionEstimator``: declines a chain *without staging* when the manifests alone
//    prove, or the project's own history strongly suggests, that no pass could clear the floor.
// 3. ``HydrangeaCompactionPacing`` and ``HydrangeaCompactionSweepTally``: how much of the backlog
//    one sweep pass may attempt, and the one summary line it prints.

// MARK: - Judgement record

/// Why a head was left as it was, for the ledger. Distinct from
/// ``HydrangeaSnapshotter/HistoryCompactionDecline``, which also names transient refusals
/// (in flight, not the projected head, unwalkable) that must never be remembered.
public enum HydrangeaCompactionJudgementReason: String, Codable, Sendable, Equatable, CaseIterable {
    /// This device re-cut the chain and this is the head it wrote: thin against the lane by
    /// construction, so re-packing it yields the same shards.
    case compacted
    /// The whole chain is under the size floor. A function of the head alone.
    case belowMinimum
    case noTip
    case foreignLink
    case retired
    /// Neither origin nor the lane supplied a negative. A function of the lane.
    case noNegatives
    /// A real pass found the re-cut would not save enough. A function of the lane.
    case insufficientSavings
    /// ``HydrangeaCompactionEstimator`` declined it without staging. A function of the lane (the
    /// statistical rule) or of the head alone (the exact rule); recorded as the former.
    case estimated

    /// Whether the verdict depends on the project lane as well as on the chain, so a later lane
    /// (one that comes to hold a merged branch's objects) can overturn it with the head unchanged.
    public var isLaneDependent: Bool {
        switch self {
        case .noNegatives, .insufficientSavings, .estimated: true
        case .compacted, .belowMinimum, .noTip, .foreignLink, .retired: false
        }
    }
}

public struct HydrangeaCompactionJudgementRecord: Codable, Sendable, Equatable {
    /// The chain head (manifest ID) this was judged at.
    public var head: String
    /// That head's `snapshotSeq`.
    public var seq: UInt64
    public var reason: HydrangeaCompactionJudgementReason
    public var judgedAtMs: UInt64
    /// Distinct shard bytes of the chain at `head`.
    public var chainBytes: UInt64
    /// What the real pass measured, when one ran.
    public var freedBytes: UInt64?
    public var addedBytes: UInt64?

    public init(
        head: String, seq: UInt64, reason: HydrangeaCompactionJudgementReason,
        judgedAtMs: UInt64, chainBytes: UInt64, freedBytes: UInt64? = nil,
        addedBytes: UInt64? = nil
    ) {
        self.head = head
        self.seq = seq
        self.reason = reason
        self.judgedAtMs = judgedAtMs
        self.chainBytes = chainBytes
        self.freedBytes = freedBytes
        self.addedBytes = addedBytes
    }
}

// MARK: - Estimator

/// The shape of a chain, which is what the observed dedupe ratio is keyed by: a single link is a
/// chain a previous compaction (or a first capture) already cut as one pack, so re-cutting it
/// yields nearly the same shards; a longer chain still carries thin links a merge would fold.
public enum HydrangeaCompactionShape: String, Codable, Sendable, Equatable, CaseIterable {
    case singleLink
    case multiLink

    public init(depth: Int) { self = depth <= 1 ? .singleLink : .multiLink }
}

/// What a project's real passes have measured for one chain shape.
public struct HydrangeaCompactionBucketStats: Codable, Sendable, Equatable {
    /// Real passes (compacted, or declined after staging) recorded.
    public var samples: Int = 0
    /// The best net saving, as a fraction of the chain's distinct shard bytes,
    /// `max(0, freed - added) / chainBytes`, any of them achieved.
    public var maxNetRatio: Double = 0
    /// Estimates that declined since the last probe (see ``HydrangeaCompactionEstimator/probeEvery``).
    public var declinedSinceProbe: Int = 0

    public init(samples: Int = 0, maxNetRatio: Double = 0, declinedSinceProbe: Int = 0) {
        self.samples = samples
        self.maxNetRatio = maxNetRatio
        self.declinedSinceProbe = declinedSinceProbe
    }
}

/// The estimate made before any chain object is staged.
///
/// **Exact rule.** What a compaction frees is a subset of the chain's *distinct* shards, so a chain
/// whose distinct shard bytes are under `minimumSavings` cannot clear it: `addedBytes + minimumSavings
/// <= freedBytes <= chainDistinctBytes` is unsatisfiable. No error margin: it never declines a chain
/// the real pass would accept. (Rechunked chains have a different acceptance test and are exempt.)
///
/// **Statistical rule.** For each project and chain shape the ledger keeps the best net saving ratio
/// any real pass achieved. A chain is declined without staging only when that bucket has at least
/// ``minimumSamples`` samples and `chainDistinctBytes * (marginFactor * maxNetRatio + ratioFloor)`
/// is still under the floor: the chain would need to beat twice the best of eight or more real
/// results, plus a 2% allowance, to be wrongly declined. It biases toward running when unsure:
/// - fewer than ``minimumSamples`` samples, or a rechunked chain: run;
/// - a single accepted compaction sets `maxNetRatio`, which raises the bar for every later chain;
/// - every ``probeEvery``-th statistical decline runs the real pass anyway, so a bucket whose
///   chains started to pay (a lane that grew) re-learns instead of locking itself shut.
///
/// The error is bounded rather than zero: an outlier chain more than `marginFactor` above the best
/// ever seen is declined until a probe or the seven-day expiry
/// (``HydrangeaCompactionLedger/laneDependentLifetimeMs``) re-runs it. Canary 1034's declines
/// (`freed=2707809 added=2707811` on chains of 64 MiB and up) have `maxNetRatio` 0, so the
/// statistical rule declines every chain under `minimumSavings / 0.02` (3.2 GiB at the 64 MiB
/// floor).
public enum HydrangeaCompactionEstimator {
    /// Real passes a bucket needs before its ratio is trusted. Eight: one outlier cannot make a
    /// bucket, and a launch's first batch of real passes cannot make one by itself.
    public static let minimumSamples = 8
    /// How far above the best observed ratio a chain must sit to be wrongly declined. Two: the
    /// observed maximum of a handful of samples understates the population's, and 2x is the
    /// usual safety factor for that.
    public static let marginFactor = 2.0
    /// A flat allowance added to the margined ratio, so a bucket whose best sample is exactly 0
    /// still leaves room for a chain that saves a little (2% of chain bytes).
    public static let ratioFloor = 0.02
    /// Run one real pass in this many statistical declines (the first `probeEvery - 1` decline).
    public static let probeEvery = 8
    /// The probe interval once a bucket is settled: at least twice ``minimumSamples`` real results
    /// and not one of them netted anything. Canary 1036: 15 passes on 0.6 to 1.4 GB chains netted
    /// -2 to -210 bytes each, and every probe was a multi-GB staging for the same answer.
    public static let settledProbeEvery = 32

    /// Statistical declines between two probes of this bucket: ``probeEvery``, stretched to
    /// ``settledProbeEvery`` for a bucket that has never seen a net saving across at least
    /// `2 * minimumSamples` real passes. A bucket that has saved anything keeps the short interval.
    public static func probeInterval(for stats: HydrangeaCompactionBucketStats) -> Int {
        stats.samples >= 2 * minimumSamples && stats.maxNetRatio <= 0 ? settledProbeEvery : probeEvery
    }

    public enum Decision: Sendable, Equatable {
        /// Stage and pack: the real pass decides.
        case run
        /// Stage and pack although the estimate said decline, to re-learn the bucket.
        case probe
        /// Decline without staging.
        case decline(exact: Bool, expectedMaxNetBytes: UInt64)
    }

    /// The exact rule alone; needs nothing from the ledger.
    public static func exactBound(
        chainDistinctBytes: UInt64, minimumSavings: UInt64, rechunk: Bool
    ) -> Decision? {
        guard !rechunk, chainDistinctBytes < minimumSavings else { return nil }
        return .decline(exact: true, expectedMaxNetBytes: chainDistinctBytes)
    }

    /// The statistical rule: the most a chain of `chainDistinctBytes` could be expected to net,
    /// or nil when the bucket has too few samples to say.
    public static func expectedMaxNetBytes(
        chainDistinctBytes: UInt64, stats: HydrangeaCompactionBucketStats?
    ) -> UInt64? {
        guard let stats, stats.samples >= minimumSamples else { return nil }
        let ratio = min(1, marginFactor * max(0, stats.maxNetRatio) + ratioFloor)
        return UInt64((Double(chainDistinctBytes) * ratio).rounded(.up))
    }
}

// MARK: - Ledger

/// The persisted judgements of a project's session chains and the dedupe results that drive the
/// estimator. A value type owned by one actor (the snapshotter); the file is read once and
/// written, durably, after each decision.
///
/// Fails toward running: a missing, unreadable, truncated or newer-version file is an empty ledger,
/// so the worst case of any storage fault is the pre-ledger behaviour (judge everything again).
public struct HydrangeaCompactionLedger: Codable, Sendable, Equatable {
    public static let version = 1
    public static let fileName = "compaction-judgements.json"
    /// Entries kept. 8,192 chains is far above the sessions a Mac owns (the canary's backlog was 658
    /// in one project set); past it the oldest judgements are dropped, which only re-judges them.
    public static let maxEntries = 8192
    /// How long a lane-dependent judgement stands with the head unchanged. Seven days: the lane
    /// can come to hold a merged branch's objects, which is the only thing that overturns such a
    /// verdict, and a merge usually lands within days or not at all; the cost of a lapse is one
    /// paced re-judgement per chain per week.
    public static let laneDependentLifetimeMs: UInt64 = 7 * 24 * 3600 * 1000

    public var v: Int = HydrangeaCompactionLedger.version
    /// Keyed `"<PROJECT-UUID>/<sessionID>"`.
    public var entries: [String: HydrangeaCompactionJudgementRecord] = [:]
    /// Keyed `"<PROJECT-UUID>/<shape>"`.
    public var buckets: [String: HydrangeaCompactionBucketStats] = [:]

    public init() {}

    static func entryKey(projectUUID: UUID, sessionID: String) -> String {
        "\(projectUUID.uuidString)/\(sessionID)"
    }

    static func bucketKey(projectUUID: UUID, shape: HydrangeaCompactionShape) -> String {
        "\(projectUUID.uuidString)/\(shape.rawValue)"
    }

    /// The judgement that still stands for this session at `head`, or nil when it must be judged
    /// again: none recorded, the chain has moved to another head, or the verdict depends on the lane
    /// and has outlived ``laneDependentLifetimeMs``.
    public func standingJudgement(
        projectUUID: UUID, sessionID: String, head: String, nowMs: UInt64
    ) -> HydrangeaCompactionJudgementRecord? {
        guard let record = entries[Self.entryKey(projectUUID: projectUUID, sessionID: sessionID)],
            record.head == head
        else { return nil }
        if record.reason.isLaneDependent {
            // A clock that went backwards must not keep a record alive forever.
            guard nowMs >= record.judgedAtMs,
                nowMs - record.judgedAtMs < Self.laneDependentLifetimeMs
            else { return nil }
        }
        return record
    }

    public mutating func record(
        _ record: HydrangeaCompactionJudgementRecord, projectUUID: UUID, sessionID: String
    ) {
        entries[Self.entryKey(projectUUID: projectUUID, sessionID: sessionID)] = record
        if entries.count > Self.maxEntries {
            let excess = entries.count - Self.maxEntries
            for key in entries.sorted(by: { $0.value.judgedAtMs < $1.value.judgedAtMs })
                .prefix(excess).map(\.key)
            {
                entries[key] = nil
            }
        }
    }

    /// Record what a real pass measured, for the estimator.
    public mutating func recordSample(
        projectUUID: UUID, shape: HydrangeaCompactionShape, chainDistinctBytes: UInt64,
        freedBytes: UInt64, addedBytes: UInt64
    ) {
        guard chainDistinctBytes > 0 else { return }
        let key = Self.bucketKey(projectUUID: projectUUID, shape: shape)
        var stats = buckets[key] ?? HydrangeaCompactionBucketStats()
        let net = freedBytes > addedBytes ? freedBytes - addedBytes : 0
        stats.samples += 1
        stats.maxNetRatio = max(
            stats.maxNetRatio, min(1, Double(net) / Double(chainDistinctBytes)))
        buckets[key] = stats
    }

    /// The estimator's verdict on a chain, counting a statistical decline toward the next probe.
    public mutating func estimate(
        projectUUID: UUID, shape: HydrangeaCompactionShape, chainDistinctBytes: UInt64,
        minimumSavings: UInt64, rechunk: Bool
    ) -> HydrangeaCompactionEstimator.Decision {
        if let exact = HydrangeaCompactionEstimator.exactBound(
            chainDistinctBytes: chainDistinctBytes, minimumSavings: minimumSavings,
            rechunk: rechunk)
        {
            return exact
        }
        guard !rechunk else { return .run }
        let key = Self.bucketKey(projectUUID: projectUUID, shape: shape)
        guard
            let expected = HydrangeaCompactionEstimator.expectedMaxNetBytes(
                chainDistinctBytes: chainDistinctBytes, stats: buckets[key]),
            expected < minimumSavings
        else { return .run }
        var stats = buckets[key] ?? HydrangeaCompactionBucketStats()
        stats.declinedSinceProbe += 1
        if stats.declinedSinceProbe >= HydrangeaCompactionEstimator.probeInterval(for: stats) {
            stats.declinedSinceProbe = 0
            buckets[key] = stats
            return .probe
        }
        buckets[key] = stats
        return .decline(exact: false, expectedMaxNetBytes: expected)
    }

    // MARK: Persistence

    /// The ledger at `url`; empty when the file is absent, unreadable, undecodable or from a newer
    /// version (never an error: see the type comment).
    public static func load(from url: URL) -> HydrangeaCompactionLedger {
        guard let data = try? Data(contentsOf: url),
            let ledger = try? JSONDecoder().decode(HydrangeaCompactionLedger.self, from: data),
            ledger.v == version
        else { return HydrangeaCompactionLedger() }
        return ledger
    }

    /// Replace the file atomically and durably (`HydrangeaDurableFileWriter`). Best effort: a
    /// failure is returned, never thrown, because losing a judgement only repeats work.
    @discardableResult
    public func save(to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return false }
        return (try? HydrangeaDurableFileWriter.write(data, to: url)) != nil
    }
}

// MARK: - Why a judgement came out as it did

/// The reason a sweep pass tallies one judgement under, so the next soak can tell the size floor
/// from the statistical rule from a refusal (canary 1036: 1,045 sessions were `skipped` for a
/// reason the log never named). Raw values are the names the reasons line prints.
///
/// **`skipped` is not "already judged".** A ledger hit is `declined` (`ledgerHit`); `skipped` is
/// only ever a chain that was *not* judged: a refusal that says nothing about the chain.
public enum HydrangeaCompactionSweepReason: String, Sendable, Equatable, CaseIterable, Hashable {
    // Judged: `compacted` or `declined`.
    case compacted
    case belowMinimum
    case estimated
    case insufficientSavings
    case noNegatives
    case noTip
    case foreignLink
    case retired
    /// The ledger already holds a standing judgement for this head: answered without a walk.
    case ledgerHit
    // Not judged: `skipped`.
    /// This device wrote no history chain for the session (or this owner's head is not there).
    case noOwnedHead
    case notAdmitted
    case notEnrolled
    case noCustodyKey
    case noOwner
    case inFlight
    case notProjectedHead
    case unwalkable
    /// A claim on the session's streams was held by another pass.
    case claimHeld
    /// The project's mutation fence refused the reader lease (a project mutation is in progress).
    case fenceHeld
    /// Staging was held off (`allowStaging == false`).
    case deferred
    case failed
    /// A judgement that named no reason.
    case other

    /// The reason a judgement with none stated is tallied under.
    public static func derived(from judgement: HydrangeaCompactionJudgement) -> Self {
        switch judgement.verdict {
        case .compacted: .compacted
        case .declined: judgement.estimated ? .estimated : .other
        case .skipped: judgement.deferred ? .deferred : .other
        }
    }

    /// Whether this verdict tells the sweep something it did not know: a chain judged at this head
    /// for the first time (and recorded in the ledger), not a repeat or a refusal. The backoff
    /// treats a pass that learned nothing new and compacted nothing as idle
    /// (``HydrangeaCompactionSweepPolicy``).
    public var isNewInformation: Bool {
        switch self {
        case .compacted, .belowMinimum, .estimated, .insufficientSavings, .noNegatives, .noTip,
            .foreignLink, .retired:
            true
        case .ledgerHit, .noOwnedHead, .notAdmitted, .notEnrolled, .noCustodyKey, .noOwner,
            .inFlight, .notProjectedHead, .unwalkable, .claimHeld, .fenceHeld, .deferred, .failed, .other:
            false
        }
    }
}

// MARK: - Result of one judgement

/// What one compaction attempt did, as the sweep counts it.
public struct HydrangeaCompactionJudgement: Sendable, Equatable {
    public enum Verdict: Sendable, Equatable {
        /// The chain was re-cut; the bytes its old chain held.
        case compacted(supersededBytes: UInt64)
        /// Judged and left as it was (including a ledger hit and an estimate).
        case declined
        /// Not judged: a refusal that is not a property of the chain (admission, owner, in flight,
        /// not the projected head, unwalkable, a failure) or staging held off by the pacing gate.
        case skipped
    }

    public var verdict: Verdict
    /// Declined by the estimator, without staging.
    public var estimated: Bool
    /// A real pass ran (the chain was staged or packed), so this attempt was expensive; also set for
    /// a failure, which may have happened after staging.
    public var ranRealPass: Bool
    /// Skipped only because staging was held off (`allowStaging == false`): worth retrying.
    public var deferred: Bool
    /// Why, for the sweep's per-pass reasons line. nil is derived from the verdict (see
    /// ``HydrangeaCompactionSweepReason/derived(from:)``).
    public var reason: HydrangeaCompactionSweepReason?

    public init(
        verdict: Verdict, estimated: Bool = false, ranRealPass: Bool = false,
        deferred: Bool = false, reason: HydrangeaCompactionSweepReason? = nil
    ) {
        self.verdict = verdict
        self.estimated = estimated
        self.ranRealPass = ranRealPass
        self.deferred = deferred
        self.reason = reason
    }

    public static let skipped = HydrangeaCompactionJudgement(verdict: .skipped)
}

// MARK: - Pacing

public enum HydrangeaCompactionPacing {
    /// Candidates a sweep pass takes. Sixteen, up from four: most judgements cost a manifest walk
    /// (or nothing, with a ledger hit), so a backlog of hundreds drains in minutes; the expense is
    /// bounded by ``realPassesPerSweep`` instead.
    public static let candidatesPerPass = 16
    /// Judgements per sweep pass allowed to run a real pass (stage, index-pack, pack-objects). One:
    /// each is up to a core and gigabytes for tens of seconds, and canary 1034's host peaked at 4 GB
    /// footprint under them.
    public static let realPassesPerSweep = 1
    /// Footprint above which a pass judges but does not stage. 2.5 GiB: the host's steady phys was
    /// 1.5 to 2 GB and its swings to 3.9 GB came with staging on top of `durability-pass`; staging
    /// above this adds to a peak jetsam counts.
    public static let footprintCeilingBytes: UInt64 = 5 << 29

    public enum Gate: Sendable, Equatable {
        /// The launch window is busy: do nothing this pass.
        case deferPass
        /// Judge from the ledger, the estimator and the size floor, but do not stage.
        case judgeOnly
        case full
    }

    /// `footprintBytes` nil (unreadable, or not Darwin) is allowed.
    public static func gate(launchWindowQuiet: Bool, footprintBytes: UInt64?) -> Gate {
        guard launchWindowQuiet else { return .deferPass }
        if let footprintBytes, footprintBytes > footprintCeilingBytes { return .judgeOnly }
        return .full
    }
}

/// One sweep pass's bookkeeping: whether the next candidate may stage, and the tally.
public struct HydrangeaCompactionPassBudget: Sendable {
    public let gate: HydrangeaCompactionPacing.Gate
    public private(set) var realPasses = 0
    public private(set) var tally = HydrangeaCompactionSweepTally()

    public init(gate: HydrangeaCompactionPacing.Gate) { self.gate = gate }

    /// The real-pass allowance is spent: remaining candidates are left for the next pass.
    public var exhausted: Bool { realPasses >= HydrangeaCompactionPacing.realPassesPerSweep }

    /// Whether the next judgement may stage and pack.
    public var allowsStaging: Bool { gate == .full && !exhausted }

    public mutating func note(_ judgement: HydrangeaCompactionJudgement) {
        tally.add(judgement)
        if judgement.ranRealPass { realPasses += 1 }
    }
}

// MARK: - Summary

/// `compaction sweep: judged=<n> compacted=<n> declined=<n> (estimated=<n>) skipped=<n>
/// freedBytes=<n>`: the one line a sweep pass prints instead of one per session.
public struct HydrangeaCompactionSweepTally: Sendable, Equatable {
    public var compacted = 0
    public var declined = 0
    public var estimated = 0
    public var skipped = 0
    public var freedBytes: UInt64 = 0
    /// Judgements by reason (see ``HydrangeaCompactionSweepReason``).
    public private(set) var reasons: [HydrangeaCompactionSweepReason: Int] = [:]

    public init() {}

    public var judged: Int { compacted + declined + skipped }

    /// Judgements that told the sweep something new (see
    /// ``HydrangeaCompactionSweepReason/isNewInformation``).
    public var newInformation: Int {
        reasons.reduce(0) { $0 + ($1.key.isNewInformation ? $1.value : 0) }
    }

    /// `compaction sweep reasons: belowMinimum=12 ledgerHit=3 ...`, largest first (ties by name):
    /// one line a pass, never one per session. nil when the pass judged nothing.
    public var reasonsLine: String? {
        guard !reasons.isEmpty else { return nil }
        let parts = reasons.sorted {
            $0.value != $1.value ? $0.value > $1.value : $0.key.rawValue < $1.key.rawValue
        }.map { "\($0.key.rawValue)=\($0.value)" }
        return "compaction sweep reasons: " + parts.joined(separator: " ")
    }

    public mutating func add(_ judgement: HydrangeaCompactionJudgement) {
        reasons[judgement.reason ?? .derived(from: judgement), default: 0] += 1
        switch judgement.verdict {
        case .compacted(let superseded):
            compacted += 1
            freedBytes &+= superseded
        case .declined:
            declined += 1
            if judgement.estimated { estimated += 1 }
        case .skipped:
            skipped += 1
        }
    }

    public var line: String {
        "compaction sweep: judged=\(judged) compacted=\(compacted) declined=\(declined) "
            + "(estimated=\(estimated)) skipped=\(skipped) freedBytes=\(freedBytes)"
    }
}
