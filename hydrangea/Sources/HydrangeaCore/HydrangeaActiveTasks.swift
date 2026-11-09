import Foundation
#if canImport(Darwin)
import Darwin
#endif
// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

private let footprintLog = Logger(subsystem: "com.nucleic", category: "footprint")

// MARK: - Active task registry

/// The named, in-flight memory-heavy tasks of this process, so a footprint peak can say what was
/// running when it happened (`footprint peak: … active=[…]`, and `highWaterBy=` on the minute
/// line of the process footprint reporter). It changes nothing it names: a task registers on
/// entry and clears on exit, and the registry only reads back.
///
/// Registered today: the durability GC pass (`gc project=…`), `ConnectionHandler.streamTranscript`
/// (`transcript-fetch session=…`), the embedding app's launch hydration of its sessions (the app
/// registers it under a name of its own), a lane capture (`lane-capture …`), the lane seed, replica
/// open and apply (`lane-seed <label>`, `lane-replica-open <label>`, `lane-apply <label>`), the
/// durability pass and its GC run (`durability-pass`, `durability-gc`) and node start
/// (`node-start`), and the launch-time durability install, which runs before node start
/// (`durability-install`, with `warm-owner-index` and `usage-walk project=…` inside it, and the
/// latter again every reconcile interval), and the embedding app's launch-time transcript work:
/// the settled-sidecar seed load and repair (`settled-seed session=<8>`), the settled-history
/// backfill rebuild (`settled-backfill session=<8>`), the render-index rebuild
/// (`render-index session=<8>`), and the sidebar pool index build (`sidebar-index`). Each `begin` is its own entry, so two concurrent transcript fetches both show; a
/// token's `end` is idempotent.
public final class HydrangeaActiveTasks: @unchecked Sendable {
    public static let shared = HydrangeaActiveTasks()

    /// What `begin` hands back; pass it to `end`.
    public struct Token: Hashable, Sendable {
        let id: UInt64
    }

    /// The names listed by `summary` before it folds the rest into `+N more`.
    public static let summaryLimit = 8

    private let lock = NSLock()
    private var nextID: UInt64 = 0
    /// Begin order is the entry order: ids only grow.
    private var entries: [UInt64: String] = [:]

    /// When this registry was created: the launch the ``launchPassWindow`` counts from. The
    /// process-wide ``shared`` registry is created in the first moments of the launch.
    private let launchedAt: Date
    private let clock: @Sendable () -> Date

    public init() {
        self.clock = { Date() }
        self.launchedAt = Date()
    }

    /// A registry on an injected `clock`, whose launch is `clock()` now. Tests.
    public init(clock: @escaping @Sendable () -> Date) {
        self.clock = clock
        self.launchedAt = clock()
    }

    /// Registers `name` and returns the token that clears it.
    public func begin(_ name: String) -> Token {
        lock.withLock {
            nextID += 1
            entries[nextID] = name
            return Token(id: nextID)
        }
    }

    /// Clears the entry; a second `end` of the same token does nothing.
    public func end(_ token: Token) {
        lock.withLock { _ = entries.removeValue(forKey: token.id) }
    }

    /// Runs `body` with `name` registered, cleared on every exit (return, throw, cancellation).
    public func scoped<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        let token = begin(name)
        defer { end(token) }
        return try await body()
    }

    /// Whether any active task's name starts with one of `prefixes`.
    public func hasActive(prefixes: [String]) -> Bool {
        lock.withLock {
            entries.values.contains { name in prefixes.contains { name.hasPrefix($0) } }
        }
    }

    /// The launch-window work whose disk and CPU a background walk must not compete with: the
    /// durability install and the pass's GC, node start, transcript fetches, lane seeds and
    /// captures, and the transcript sidecar rebuilds. A walk's own `usage-walk` is not among them.
    ///
    /// The periodic `durability-pass` is **not** among them, but it holds the window busy for the
    /// first ``launchPassWindow`` after launch (see ``isLaunchWindowQuiet``). Canary 1033: a pass
    /// is registered for the whole of every producer turn, which on the host came due every ~10 s,
    /// so gating on it for good paused the host's nucleic usage walk for most of its 120 s cap and
    /// stretched a walk that takes ~25 s into 61 s with a 540 MB footprint delta. 1036, the other
    /// way: the host's walk started at T+27 s inside the first durability pass (the launch one,
    /// which reads the same disk) and took 68.7 s. So the pass counts while the launch is young
    /// and not after. What is heavy inside a pass registers itself under its own name
    /// (`durability-gc`, `gc project=`, `transcript-fetch`, `lane-seed`, `lane-capture`), and those
    /// pause the walk at any age.
    public static let launchWindowPrefixes = [
        "durability-install", "node-start", "durability-gc", "gc project=",
        "transcript-fetch", "lane-seed", "lane-git-seed", "lane-capture", "settled-backfill",
        "render-index", "sidebar-index",
    ]

    /// The periodic producer turn, which holds the launch window busy only while the launch is young.
    public static let launchPassPrefix = "durability-pass"

    /// How long after launch a `durability-pass` holds the window busy: 5 minutes, the same bound
    /// the usage walk's quiet cap has.
    public static let launchPassWindow: TimeInterval = 300

    /// Whether the launch is still young enough for a `durability-pass` to hold the window.
    public var isWithinLaunchPassWindow: Bool {
        clock().timeIntervalSince(launchedAt) < Self.launchPassWindow
    }

    /// Whether none of the ``launchWindowPrefixes`` tasks is running — and no `durability-pass`
    /// either, in the first ``launchPassWindow`` after launch: the quiet the deferred usage
    /// re-measure and the compaction sweep wait for (canary 1032, 1036).
    public var isLaunchWindowQuiet: Bool { launchWindowBusyNames.isEmpty }

    /// The active tasks holding the launch window busy, oldest first: the fragment of the
    /// `usage walk: deferred` and `compaction sweep: deferred` lines. Empty when it is quiet.
    public var launchWindowBusyNames: [String] {
        var prefixes = Self.launchWindowPrefixes
        if isWithinLaunchPassWindow { prefixes.append(Self.launchPassPrefix) }
        return lock.withLock {
            entries.keys.sorted().compactMap { entries[$0] }.filter { name in
                prefixes.contains { name.hasPrefix($0) }
            }
        }
    }

    /// ``launchWindowBusyNames`` as one fragment for a log line, `none` when quiet.
    public var launchWindowBusySummary: String { Self.summary(of: launchWindowBusyNames) }

    /// A lane replica applying a batch (`lane-apply <label>`).
    public static let laneApplyPrefix = "lane-apply"

    /// Whether a lane apply is running: the disk and CPU a large project's usage verification walk
    /// does not start beside, and pauses for.
    public var isLaneApplyActive: Bool { hasActive(prefixes: [Self.laneApplyPrefix]) }

    /// Whether the usage verification walk should hold between chunks: a durability pass (at any
    /// age — unlike ``isLaunchWindowQuiet``, which counts it only while the launch is young) or a
    /// lane apply is running. The walk's pause is bounded, so this never starves it for good.
    public var isUsageWalkPauseBusy: Bool {
        hasActive(prefixes: [Self.launchPassPrefix, Self.laneApplyPrefix])
    }

    /// Every active task's name, oldest first.
    public var names: [String] {
        lock.withLock { entries.keys.sorted().compactMap { entries[$0] } }
    }

    /// The names as one fragment for a log line: `gc project=39E59D6F, transcript-fetch session=AB12`,
    /// `none` when idle, and `, +N more` past `summaryLimit`.
    public var summary: String { Self.summary(of: names) }

    static func summary(of names: [String]) -> String {
        guard !names.isEmpty else { return "none" }
        let shown = names.prefix(summaryLimit).joined(separator: ", ")
        return names.count > summaryLimit ? "\(shown), +\(names.count - summaryLimit) more" : shown
    }
}

// MARK: - Process memory

/// `task_vm_info`: the figures that explain the gap between RSS and footprint. Darwin only; every
/// other platform has no equivalent and reads nil.
public struct HydrangeaProcessMemory: Sendable, Equatable {
    /// `phys_footprint`: the figure jetsam and Activity Monitor count.
    public var physFootprintBytes: UInt64
    /// `resident_size`: footprint plus clean file-backed and shared pages.
    public var residentBytes: UInt64
    /// `internal`: anonymous (heap, stack) pages the process owns.
    public var internalBytes: UInt64
    /// `external`: file-backed pages.
    public var externalBytes: UInt64
    /// `reusable`: pages malloc marked reusable that are still resident.
    public var reusableBytes: UInt64
    /// `compressed`: pages held in the compressor.
    public var compressedBytes: UInt64

    public init(
        physFootprintBytes: UInt64, residentBytes: UInt64, internalBytes: UInt64,
        externalBytes: UInt64, reusableBytes: UInt64, compressedBytes: UInt64
    ) {
        self.physFootprintBytes = physFootprintBytes
        self.residentBytes = residentBytes
        self.internalBytes = internalBytes
        self.externalBytes = externalBytes
        self.reusableBytes = reusableBytes
        self.compressedBytes = compressedBytes
    }

    #if canImport(Darwin)
    /// One `task_info(TASK_VM_INFO)` call; nil when it fails.
    public static func current() -> HydrangeaProcessMemory? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        return HydrangeaProcessMemory(
            physFootprintBytes: UInt64(info.phys_footprint), residentBytes: UInt64(info.resident_size),
            internalBytes: UInt64(info.`internal`), externalBytes: UInt64(info.external),
            reusableBytes: UInt64(info.reusable), compressedBytes: UInt64(info.compressed))
    }
    #else
    public static func current() -> HydrangeaProcessMemory? { nil }
    #endif
}

// MARK: - Malloc pressure relief

/// `malloc_zone_pressure_relief(nil, 0)` after a burst of large transient allocations (the
/// durability GC pass, the launch hydration), logged with the footprint either side. It is the
/// cheap test of the allocator-retention hypothesis: if footprint falls here, freed heap was
/// held by malloc, not owned by data. A no-op on every platform but Darwin.
///
/// The answer from the field is no: on the 1034 soak 36 of 36 reliefs (27 host, 9 atlas, in 3 h;
/// `reason=gc` and `reason=hydration`) reclaimed 0 bytes, and 1027's trace-root passes did the same.
/// So the call is backed off once it has stopped paying (``HydrangeaMallocReliefBackoff``) and its
/// line is logged only when it says something new.
public enum HydrangeaMallocPressureRelief {
    /// What one relief did, for tests and callers that want the figures.
    public struct Result: Sendable, Equatable {
        public var reason: String
        public var footprintBeforeBytes: UInt64?
        public var footprintAfterBytes: UInt64?
        /// What `malloc_zone_pressure_relief` itself returned (the bytes it says it released),
        /// when the relief ran for real. Printed only when known: it is the allocator's own
        /// claim, against the footprint delta the process measured.
        public var zoneReleasedBytes: UInt64?

        public init(
            reason: String, footprintBeforeBytes: UInt64?, footprintAfterBytes: UInt64?,
            zoneReleasedBytes: UInt64? = nil
        ) {
            self.reason = reason
            self.footprintBeforeBytes = footprintBeforeBytes
            self.footprintAfterBytes = footprintAfterBytes
            self.zoneReleasedBytes = zoneReleasedBytes
        }

        public var reclaimedBytes: UInt64 {
            guard let before = footprintBeforeBytes, let after = footprintAfterBytes, before > after
            else { return 0 }
            return before - after
        }

        /// `malloc pressure relief: reason=… footprintBeforeBytes=… footprintAfterBytes=…
        /// reclaimedBytes=…`; an unreadable footprint prints `n/a`.
        public var line: String {
            func value(_ bytes: UInt64?) -> String { bytes.map { "\($0)" } ?? "n/a" }
            return "malloc pressure relief: reason=\(reason) "
                + "footprintBeforeBytes=\(value(footprintBeforeBytes)) "
                + "footprintAfterBytes=\(value(footprintAfterBytes)) reclaimedBytes=\(reclaimedBytes)"
                + (zoneReleasedBytes.map { " zoneReleasedBytes=\($0)" } ?? "")
        }
    }

    #if canImport(Darwin)
    public static let isSupported = true
    #else
    public static let isSupported = false
    #endif

    /// Releases free malloc pages back to the system and logs the footprint before and after, unless
    /// `gate` says the relief has stopped paying (then nil, like a disabled call) or the outcome
    /// is a repeat of a zero already logged (the relief runs, the line is not printed).
    /// - Parameters:
    ///   - footprint / relieve / emit: the process reads, the relief and the log; replaced by tests.
    ///   - enabled: false makes the call a no-op returning nil; tests that inject the closures
    ///     pass true so they run on Linux too.
    ///   - gate / now: the back-off state and the clock it reads; tests pass their own.
    @discardableResult
    public static func run(
        reason: String,
        enabled: Bool = isSupported,
        footprint: () -> UInt64? = { HydrangeaProcessMemory.current()?.physFootprintBytes },
        relieve: (() -> Void)? = nil,
        emit: ((String) -> Void)? = nil,
        gate: HydrangeaMallocReliefBackoff = .shared,
        now: () -> Date = { Date() }
    ) -> Result? {
        guard enabled, gate.shouldRun(now: now()) else { return nil }
        let before = footprint()
        var zoneReleased: UInt64?
        if let relieve { relieve() } else { zoneReleased = systemRelieve() }
        let result = Result(
            reason: reason, footprintBeforeBytes: before, footprintAfterBytes: footprint(),
            zoneReleasedBytes: zoneReleased)
        guard gate.record(reclaimedBytes: result.reclaimedBytes, now: now()) else { return result }
        if let emit { emit(result.line) } else { footprintLog.notice("\(result.line, privacy: .public)") }
        return result
    }

    private static func systemRelieve() -> UInt64? {
        #if canImport(Darwin)
        return UInt64(clamping: malloc_zone_pressure_relief(nil, 0))
        #else
        return nil
        #endif
    }
}

/// When ``HydrangeaMallocPressureRelief`` stops being worth calling, and which of its results are
/// worth a log line.
///
/// - Back-off: after ``consecutiveZeroLimit`` consecutive runs that reclaimed nothing, the relief
///   is skipped until ``backoffInterval`` has passed since the last run that happened; one run
///   then decides (a non-zero result ends the back-off, a zero keeps it). The relief walks every
///   malloc zone and is, on the 1034 soak's evidence (36 of 36 zero), a cost with no return;
///   it is not removed because a burst that really does leave allocator-held heap (a different
///   allocator, a larger decode) should still be found by the hourly probe.
/// - Logging: a line when a run reclaimed anything, and for the first zero after a non-zero (the
///   very first zero of a process counts), so a quiet log means "still nothing", not "not run".
public final class HydrangeaMallocReliefBackoff: @unchecked Sendable {
    /// Three tries before backing off: every one of the 1034 soak's 36 lines was zero, so more
    /// than a few confirmations buys nothing, while a single zero could still be a footprint read
    /// racing a concurrent allocation (the delta is process-wide, and a growing footprint counts
    /// as zero reclaimed).
    public static let consecutiveZeroLimit = 3
    /// Hourly once backed off: the cadence of the GC rounds that triggered most of the calls, so
    /// the probe costs at most one relief per round.
    public static let backoffInterval: TimeInterval = 3600

    /// The process's one gate, shared by every caller (the durability GC and the launch hydration).
    public static let shared = HydrangeaMallocReliefBackoff()

    private let lock = NSLock()
    private var consecutiveZeros = 0
    private var lastRunAt: Date?
    private var zeroLogged = false

    public init() {}

    /// The consecutive zero-reclaim runs so far. Test observability.
    public var zeroStreak: Int { lock.withLock { consecutiveZeros } }

    /// Whether a relief may run at `now`.
    func shouldRun(now: Date) -> Bool {
        lock.withLock {
            guard consecutiveZeros >= Self.consecutiveZeroLimit, let last = lastRunAt else {
                return true
            }
            return now.timeIntervalSince(last) >= Self.backoffInterval
        }
    }

    /// Records a run and says whether its line should be logged.
    func record(reclaimedBytes: UInt64, now: Date) -> Bool {
        lock.withLock {
            lastRunAt = now
            if reclaimedBytes > 0 {
                consecutiveZeros = 0
                zeroLogged = false
                return true
            }
            consecutiveZeros += 1
            guard !zeroLogged else { return false }
            zeroLogged = true
            return true
        }
    }
}
