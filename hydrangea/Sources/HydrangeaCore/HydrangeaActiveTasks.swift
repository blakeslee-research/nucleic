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

    public init() {}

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
    /// The periodic `durability-pass` is deliberately **not** among them (canary 1033): it is
    /// registered for the whole of every producer turn, which on the host came due every ~10 s, so
    /// gating on it paused the host's nucleic usage walk for most of its 120 s cap and stretched a
    /// walk that takes ~25 s into 61 s with a 540 MB footprint delta. What is heavy inside a pass
    /// registers itself under its own name (`durability-gc`, `gc project=`, `transcript-fetch`,
    /// `lane-seed`, `lane-capture`), and those still pause the walk.
    public static let launchWindowPrefixes = [
        "durability-install", "node-start", "durability-gc", "gc project=",
        "transcript-fetch", "lane-seed", "lane-git-seed", "lane-capture", "settled-backfill",
        "render-index", "sidebar-index",
    ]

    /// Whether none of the ``launchWindowPrefixes`` tasks is running: the quiet the deferred usage
    /// re-measure waits for (canary 1032).
    public var isLaunchWindowQuiet: Bool { !hasActive(prefixes: Self.launchWindowPrefixes) }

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
public enum HydrangeaMallocPressureRelief {
    /// What one relief did, for tests and callers that want the figures.
    public struct Result: Sendable, Equatable {
        public var reason: String
        public var footprintBeforeBytes: UInt64?
        public var footprintAfterBytes: UInt64?

        public init(reason: String, footprintBeforeBytes: UInt64?, footprintAfterBytes: UInt64?) {
            self.reason = reason
            self.footprintBeforeBytes = footprintBeforeBytes
            self.footprintAfterBytes = footprintAfterBytes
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
        }
    }

    #if canImport(Darwin)
    public static let isSupported = true
    #else
    public static let isSupported = false
    #endif

    /// Releases free malloc pages back to the system and logs the footprint before and after.
    /// - Parameters:
    ///   - footprint / relieve / emit: the process reads, the relief and the log; replaced by tests.
    ///   - enabled: false makes the call a no-op returning nil; tests that inject the closures
    ///     pass true so they run on Linux too.
    @discardableResult
    public static func run(
        reason: String,
        enabled: Bool = isSupported,
        footprint: () -> UInt64? = { HydrangeaProcessMemory.current()?.physFootprintBytes },
        relieve: (() -> Void)? = nil,
        emit: ((String) -> Void)? = nil
    ) -> Result? {
        guard enabled else { return nil }
        let before = footprint()
        if let relieve { relieve() } else { systemRelieve() }
        let result = Result(reason: reason, footprintBeforeBytes: before, footprintAfterBytes: footprint())
        if let emit { emit(result.line) } else { footprintLog.notice("\(result.line, privacy: .public)") }
        return result
    }

    private static func systemRelieve() {
        #if canImport(Darwin)
        _ = malloc_zone_pressure_relief(nil, 0)
        #endif
    }
}
