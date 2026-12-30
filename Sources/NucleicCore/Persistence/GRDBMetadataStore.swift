import Foundation
import GRDB
import HydrangeaCore
import HydrangeaTransfer
import HydrangeaNode
#if canImport(os)
import os
#endif

// MARK: - Read bookkeeping, the instrumented writer, the dedicated launch reader and the reserved lane

/// Which of the store's read paths served a read: the `DatabasePool`'s readers, or the reserved
/// lane (dedicated read-only connections outside the pool, `ReservedReadLane`).
enum StoreReadLane: String, Sendable {
    case pool
    case reserved
}

/// How a read picks its lane (`InstrumentedWriter.read(label:lane:_:)`).
enum StoreReadLanePreference: Sendable {
    /// The pool, unless the read's task runs at user-initiated priority or higher, the pool has no
    /// free reader (`poolReaderCount` reads already asked for and not finished) *and* some of those
    /// were asked for below user-initiated priority: then the reserved lane. An interactive read
    /// never queues behind a burst of utility/background reads, reads of equal priority stay
    /// first-in-first-out, and an ordinary launch keeps the five-reader fast path.
    case automatic
    /// Always the reserved lane: the small launch-critical reads node start and the project-key
    /// quarantine pass await (`allActiveTransfers()`, `hydrangeaNamespaceBindings()`, …).
    case reserved
    /// Always the pool.
    case pool
}

/// Who holds the store's pool readers, and the aggregated notice for reads that waited too long.
///
/// The 1037/1039 host launches showed the runner-presence seed's read starting ~17.4 s after it was
/// requested (`acquire=17375 ms`, SQL 0 ms): something kept GRDB's reader pool from handing out a
/// reader. Each labelled read registers here when its closure starts holding a reader and
/// unregisters when it stops. A read still waiting `thresholdMilliseconds` after it was asked for
/// has the holders captured, and when it finally starts it counts as slow.
///
/// Canary 1040 then logged 7,821 notices in 22 s, one per read, while a launch sweep's ~2,200 queued
/// `loadSessions(projectID:)` reads drained: one line per read is a flood, not a notice. So per
/// (label, lane) the first slow read of a window (10 s) logs the detailed line at once:
/// `db read waited <n> ms for a reader (label=<label>, inFlight=<up to 5 holders>) lane=<lane>`;
/// the rest of the window is only counted, and when it closes, if more than one read was slow, one
/// summary line follows: `db read waited: label=<label> lane=<lane> count=<n> max=<ms> window=10s`
/// (`count` includes the first read).
///
/// One GCD timer (so a saturated cooperative pool cannot delay it) captures the holders for every
/// waiting read, armed for the oldest uncaptured waiter's threshold. 1040 armed a `DispatchWorkItem`
/// per read, and GCD keeps even a cancelled item's timer until its deadline.
final class StoreReadMonitor: @unchecked Sendable {
    typealias Sink = @Sendable (String) -> Void

    /// One read, from the moment it was asked for until it stops holding a reader.
    final class Ticket: @unchecked Sendable {
        fileprivate let id: UInt64
        fileprivate let label: String
        fileprivate let lane: StoreReadLane
        fileprivate let asked = ContinuousClock.now
        // Everything below is guarded by the monitor's lock.
        fileprivate var holdersAtThreshold: [String]?
        fileprivate var waitOver = false
        fileprivate var holdsPoolReader = false
        /// Counted in `poolReadsOutstanding` until `finished`/`abandoned`.
        fileprivate var countsTowardPool: Bool
        /// Issued below user-initiated priority (counted in `lowPriorityPoolReadsOutstanding`).
        fileprivate let lowPriority: Bool

        fileprivate init(
            id: UInt64, label: String, lane: StoreReadLane, countsTowardPool: Bool,
            lowPriority: Bool
        ) {
            self.id = id
            self.label = label
            self.lane = lane
            self.countsTowardPool = countsTowardPool
            self.lowPriority = lowPriority
        }
    }

    /// The most holders a notice names.
    static let maxNamedHolders = 5
    /// The threshold timer never re-arms sooner than this: a steady stream of waiters is captured
    /// at most this late, and the timer cannot spin once per waiter.
    static let timerGranularityMilliseconds = 50

    /// One (label, lane)'s open aggregation window.
    private struct Window {
        let label: String
        let lane: StoreReadLane
        var count: Int
        var maxWaited: Int
    }

    private let lock = NSLock()
    private var nextID: UInt64 = 0
    private var holders: [(id: UInt64, label: String)] = []
    private var waiting: [UInt64: Ticket] = [:]
    private var timerArmed = false
    private var poolOutstanding = 0
    private var lowPriorityPoolOutstanding = 0
    private var windows: [String: Window] = [:]
    private var thresholdMilliseconds: Int
    private var windowMilliseconds: Int
    private var sink: Sink

    init(
        thresholdMilliseconds: Int = 1_000, windowMilliseconds: Int = 10_000,
        sink: @escaping Sink = StoreReadMonitor.logNotice
    ) {
        self.thresholdMilliseconds = thresholdMilliseconds
        self.windowMilliseconds = windowMilliseconds
        self.sink = sink
    }

    /// Replaces the threshold, the aggregation window and the notice sink (the tests capture the
    /// notice and use short ones; the app keeps the 1 s / 10 s / `Logger` defaults).
    func configure(
        thresholdMilliseconds: Int? = nil, windowMilliseconds: Int? = nil, sink: Sink? = nil
    ) {
        locked {
            if let thresholdMilliseconds { self.thresholdMilliseconds = thresholdMilliseconds }
            if let windowMilliseconds { self.windowMilliseconds = windowMilliseconds }
            if let sink { self.sink = sink }
        }
    }

    /// Labels of the reads currently holding a pool reader, oldest first.
    func inFlightLabels() -> [String] {
        locked { holders.map(\.label) }
    }

    /// Pool reads asked for and not yet finished: holding a reader or queued for one. At the pool's
    /// reader count, the next pool read waits.
    var poolReadsOutstanding: Int {
        locked { poolOutstanding }
    }

    /// Of `poolReadsOutstanding`, those issued below user-initiated priority.
    var lowPriorityPoolReadsOutstanding: Int {
        locked { lowPriorityPoolOutstanding }
    }

    /// Both counts under one lock acquisition (the lane choice reads them together).
    func poolOccupancy() -> (outstanding: Int, lowPriority: Int) {
        locked { (poolOutstanding, lowPriorityPoolOutstanding) }
    }

    /// A read was asked for. Arms the shared threshold timer if none is armed. Callers outside
    /// `InstrumentedWriter` (the presence seed on the dedicated connection) take the defaults.
    func begin(
        label: String, lane: StoreReadLane = .reserved, countsTowardPool: Bool = false,
        lowPriority: Bool = false
    ) -> Ticket {
        let (ticket, armDelay): (Ticket, Int?) = locked {
            nextID += 1
            let ticket = Ticket(
                id: nextID, label: label, lane: lane, countsTowardPool: countsTowardPool,
                lowPriority: lowPriority)
            waiting[ticket.id] = ticket
            if countsTowardPool {
                poolOutstanding += 1
                if lowPriority { lowPriorityPoolOutstanding += 1 }
            }
            if timerArmed { return (ticket, nil) }
            timerArmed = true
            return (ticket, thresholdMilliseconds)
        }
        if let armDelay { armTimer(afterMilliseconds: armDelay) }
        return ticket
    }

    /// The read's closure started: the wait is over. A slow wait opens its (label, lane) window
    /// and logs the detailed line, or is counted in the open one. Then (for a pool read) the read
    /// counts as holding a reader until `finished`.
    func entered(_ ticket: Ticket, holdsPoolReader: Bool = true) {
        let waited = Self.milliseconds(ticket.asked.duration(to: ContinuousClock.now))
        var notice: (message: String, sink: Sink, key: String, window: Int)?
        locked {
            waiting[ticket.id] = nil
            ticket.waitOver = true
            if waited > thresholdMilliseconds {
                let key = Self.windowKey(label: ticket.label, lane: ticket.lane)
                if var window = windows[key] {
                    window.count += 1
                    window.maxWaited = max(window.maxWaited, waited)
                    windows[key] = window
                } else {
                    windows[key] = Window(
                        label: ticket.label, lane: ticket.lane, count: 1, maxWaited: waited)
                    notice = (
                        Self.noticeText(
                            waited: waited, label: ticket.label,
                            inFlight: ticket.holdersAtThreshold ?? holders.map(\.label),
                            lane: ticket.lane),
                        sink, key, windowMilliseconds)
                }
            }
            if holdsPoolReader {
                ticket.holdsPoolReader = true
                holders.append((ticket.id, ticket.label))
            }
        }
        if let notice {
            notice.sink(notice.message)
            let key = notice.key
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .milliseconds(max(1, notice.window))
            ) { [weak self] in self?.closeWindow(key) }
        }
    }

    /// The read stopped holding its reader.
    func finished(_ ticket: Ticket) {
        locked {
            releaseOutstanding(ticket)
            guard ticket.holdsPoolReader else { return }
            ticket.holdsPoolReader = false
            holders.removeAll { $0.id == ticket.id }
        }
    }

    /// The read will never start (no reader could be opened, or it failed first).
    func abandoned(_ ticket: Ticket) {
        locked {
            waiting[ticket.id] = nil
            ticket.waitOver = true
            releaseOutstanding(ticket)
        }
    }

    /// The detailed notice text (the 1040 format the soak greps for; no lane).
    static func noticeText(waited: Int, label: String, inFlight: [String]) -> String {
        var named = inFlight.prefix(maxNamedHolders).joined(separator: ", ")
        if named.isEmpty { named = "none" }
        if inFlight.count > maxNamedHolders { named += " (+\(inFlight.count - maxNamedHolders) more)" }
        return "db read waited \(waited) ms for a reader (label=\(label), inFlight=\(named))"
    }

    /// The detailed notice text with the lane that served the read.
    static func noticeText(
        waited: Int, label: String, inFlight: [String], lane: StoreReadLane
    ) -> String {
        noticeText(waited: waited, label: label, inFlight: inFlight) + " lane=\(lane.rawValue)"
    }

    /// The window's summary line.
    static func summaryText(
        label: String, lane: StoreReadLane, count: Int, maxWaited: Int, windowMilliseconds: Int
    ) -> String {
        let window = windowMilliseconds % 1_000 == 0
            ? "\(windowMilliseconds / 1_000)s" : "\(windowMilliseconds)ms"
        return "db read waited: label=\(label) lane=\(lane.rawValue) count=\(count) "
            + "max=\(maxWaited) window=\(window)"
    }

    @Sendable static func logNotice(_ message: String) {
        Logger(subsystem: "com.nucleic", category: "db").notice("\(message, privacy: .public)")
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    private static func windowKey(label: String, lane: StoreReadLane) -> String {
        "\(lane.rawValue)\u{1F}\(label)"
    }

    /// Lock held.
    private func releaseOutstanding(_ ticket: Ticket) {
        guard ticket.countsTowardPool else { return }
        ticket.countsTowardPool = false
        poolOutstanding = max(0, poolOutstanding - 1)
        if ticket.lowPriority { lowPriorityPoolOutstanding = max(0, lowPriorityPoolOutstanding - 1) }
    }

    private func closeWindow(_ key: String) {
        let summary: (message: String, sink: Sink)? = locked {
            guard let window = windows.removeValue(forKey: key), window.count > 1 else { return nil }
            return (
                Self.summaryText(
                    label: window.label, lane: window.lane, count: window.count,
                    maxWaited: window.maxWaited, windowMilliseconds: windowMilliseconds),
                sink)
        }
        if let summary { summary.sink(summary.message) }
    }

    private func armTimer(afterMilliseconds delay: Int) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + .milliseconds(max(1, delay))
        ) { [weak self] in self?.thresholdTimerFired() }
    }

    /// Captures the holders for every waiter past the threshold, then re-arms for the oldest
    /// uncaptured one, or disarms (the next `begin` arms again).
    private func thresholdTimerFired() {
        let next: Int? = locked {
            let now = ContinuousClock.now
            let threshold = thresholdMilliseconds
            let current = holders.map(\.label)
            var earliest: Int?
            for ticket in waiting.values where ticket.holdersAtThreshold == nil && !ticket.waitOver {
                let age = Self.milliseconds(ticket.asked.duration(to: now))
                if age >= threshold {
                    ticket.holdersAtThreshold = current
                } else {
                    earliest = min(earliest ?? (threshold - age), threshold - age)
                }
            }
            guard let earliest else {
                timerArmed = false
                return nil
            }
            return max(earliest, Self.timerGranularityMilliseconds)
        }
        if let next { armTimer(afterMilliseconds: next) }
    }

    private func locked<R>(_ body: () -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// The store's connection, with every read labelled and timed (`StoreReadMonitor`). A drop-in for
/// the `DatabaseWriter` the store's methods call (`read`, `write`, `path`): `label` defaults to the
/// calling function's name (`#function`), so the ~50 existing call sites are labelled without an
/// edit; anything else GRDB offers is reached through `base`.
///
/// A pool `read` is GRDB's async read re-expressed over `asyncRead`. GRDB's own async `read` takes a
/// pool reader on a dispatch queue, hops back onto the Swift cooperative pool to run the closure's
/// `await`, and hands the reader back only when the caller resumes — also on the cooperative pool.
/// `asyncRead` acquires, runs and releases the reader on GCD queues only; the result then crosses to
/// the caller through a continuation, after the reader is already back.
///
/// Both paths acquire the reader through the same serial `GRDB.Pool.wait` queue (GRDB's async
/// `Pool.get()` runs on a `DispatchQueueActor` whose executor `queue.async`s each job onto it), so
/// both are strictly first-in-first-out, whatever the caller's priority. That is how a burst of
/// background reads held node start's one read for 17.5 s (Canary 1040), and why the lane choice
/// (`StoreReadLanePreference`) is made here, before the read joins that queue: a launch-critical or
/// overflowing interactive read sent to the reserved lane never joins it.
struct InstrumentedWriter: Sendable {
    let base: any DatabaseWriter
    let monitor: StoreReadMonitor
    /// The reserved lane; nil for an in-memory store (every read then takes the pool).
    var reserved: ReservedReadLane? = nil
    /// The pool's reader count, the saturation point `automatic` compares against.
    var poolReaderLimit: Int = GRDBMetadataStore.poolReaderCount

    var path: String { base.path }

    /// Whether the current task runs below user-initiated priority (utility, background).
    static var currentTaskIsLowPriority: Bool {
        Task.currentPriority.rawValue < TaskPriority.userInitiated.rawValue
    }

    /// The lane a read with `preference`, issued from a task of the given priority, takes.
    /// `automatic` overtakes only *lower*-priority work: a user-initiated read goes to the reserved
    /// lane when the pool has no free reader and some of what fills or queues for it was asked for
    /// below user-initiated priority. Among reads of equal priority the pool stays first-in-first-out
    /// (five same-priority holders do not push a sixth onto the lane).
    func lane(
        for preference: StoreReadLanePreference,
        lowPriority: Bool = InstrumentedWriter.currentTaskIsLowPriority
    ) -> StoreReadLane {
        guard reserved != nil else { return .pool }
        switch preference {
        case .pool: return .pool
        case .reserved: return .reserved
        case .automatic:
            guard !lowPriority else { return .pool }
            let occupancy = monitor.poolOccupancy()
            return occupancy.outstanding >= poolReaderLimit && occupancy.lowPriority > 0
                ? .reserved : .pool
        }
    }

    func read<T: Sendable>(
        label: String = #function,
        lane preference: StoreReadLanePreference = .automatic,
        _ value: @Sendable (Database) throws -> T
    ) async throws -> T {
        let lowPriority = Self.currentTaskIsLowPriority
        let chosenLane = lane(for: preference, lowPriority: lowPriority)
        let ticket = monitor.begin(
            label: label, lane: chosenLane, countsTowardPool: chosenLane == .pool, lowPriority: lowPriority)
        let cancelled = ReadCancelFlag()
        let monitor = monitor
        let base = base
        let reserved = chosenLane == .reserved ? self.reserved : nil
        return try await withoutActuallyEscaping(value) { run in
            // GRDB's callback closure outlives the continuation's resume by a moment, so it must
            // not own `run` (`withoutActuallyEscaping` traps if the escaped closure is still
            // referenced when this block ends): the slot owns it and is emptied before resuming.
            let slot = ReadBodySlot<T>(run)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                    guard let reserved else {
                        Self.poolRead(
                            base: base, monitor: monitor, ticket: ticket, slot: slot,
                            cancelled: cancelled, continuation: continuation)
                        return
                    }
                    reserved.read({ db -> Result<T, Error> in
                        monitor.entered(ticket, holdsPoolReader: false)
                        if cancelled.isCancelled {
                            slot.discard()
                            return .failure(CancellationError())
                        }
                        return slot.runAndDiscard(db)
                    }, completion: { result in
                        switch result {
                        case .success(let outcome):
                            monitor.finished(ticket)
                            continuation.resume(with: outcome)
                        case .failure(let error) where error is LaunchReader.Unavailable:
                            // No dedicated connection could be opened: the pool serves it.
                            Self.poolRead(
                                base: base, monitor: monitor, ticket: ticket, slot: slot,
                                cancelled: cancelled, continuation: continuation)
                        case .failure(let error):
                            slot.discard()
                            monitor.abandoned(ticket)
                            continuation.resume(throwing: error)
                        }
                    })
                }
            } onCancel: {
                cancelled.cancel()
            }
        }
    }

    /// The pool path: a reader through GRDB's `asyncRead`, released on GCD before the resume.
    private static func poolRead<T: Sendable>(
        base: any DatabaseWriter, monitor: StoreReadMonitor, ticket: StoreReadMonitor.Ticket,
        slot: ReadBodySlot<T>, cancelled: ReadCancelFlag,
        continuation: CheckedContinuation<T, Error>
    ) {
        base.asyncRead { dbResult in
            switch dbResult {
            case .failure(let error):
                slot.discard()
                monitor.abandoned(ticket)
                continuation.resume(throwing: error)
            case .success(let db):
                monitor.entered(ticket)
                let outcome: Result<T, Error>
                if cancelled.isCancelled {
                    slot.discard()
                    outcome = .failure(CancellationError())
                } else {
                    outcome = slot.runAndDiscard(db)
                }
                monitor.finished(ticket)
                continuation.resume(with: outcome)
            }
        }
    }

    func write<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        try await base.write(updates)
    }
}

/// Owns a read's closure from the caller's `await` until the read body has run (or been skipped).
/// Touched only from the reader's callback, once.
private final class ReadBodySlot<T: Sendable>: @unchecked Sendable {
    private var body: (@Sendable (Database) throws -> T)?

    init(_ body: @escaping @Sendable (Database) throws -> T) { self.body = body }

    func discard() { body = nil }

    func runAndDiscard(_ db: Database) -> Result<T, Error> {
        guard let body else { return .failure(CancellationError()) }
        self.body = nil
        return Result { try body(db) }
    }
}

/// A task cancelled while its read is still queued for a reader skips the read (GRDB's own async
/// read throws `CancellationError` before running the closure).
private final class ReadCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

/// The launch-critical small reads' own connection: a second, read-only `DatabaseQueue` on the same
/// WAL file, opened on first use and closed with the store. It shares nothing with the
/// `DatabasePool` — no reader semaphore, no reader dispatch queues, no cooperative-pool hop — so
/// five pool readers parked in long reads, or a starved cooperative pool, cannot delay it, and
/// (WAL) neither can a write transaction: readers read the last committed snapshot and never take
/// the writer's lock. Reads run one at a time on a private serial queue and complete outside the
/// read transaction.
final class LaunchReader: @unchecked Sendable {
    struct Unavailable: Error {}

    private let path: String?
    private let queue = DispatchQueue(label: "com.nucleic.metadata.launch-reader", qos: .userInitiated)
    private let lock = NSLock()
    private var connection: DatabaseQueue?
    private var isClosed = false

    /// `path == nil` (an in-memory store) has no file to open a second connection on; every read
    /// then reports `Unavailable`.
    init(path: String?) {
        self.path = path
    }

    /// Runs `work` in a read transaction on the dedicated connection and calls `completion` with
    /// its result from the reader's own queue. Completes with `Unavailable` — without having run
    /// `work` — when there is no file or the connection cannot be opened, so the caller falls back
    /// to the pool.
    func read<T: Sendable>(
        _ work: @escaping @Sendable (Database) throws -> T,
        completion: @escaping @Sendable (Result<T, Error>) -> Void
    ) {
        guard path != nil else {
            completion(.failure(Unavailable()))
            return
        }
        queue.async {
            guard let connection = self.openIfNeeded() else {
                completion(.failure(Unavailable()))
                return
            }
            completion(Result { try connection.read(work) })
        }
    }

    /// Closes the connection (after any read already running on it); later reads are
    /// `Unavailable`.
    func close() {
        let connection: DatabaseQueue? = {
            lock.lock()
            defer { lock.unlock() }
            isClosed = true
            defer { self.connection = nil }
            return self.connection
        }()
        try? connection?.close()
    }

    private func openIfNeeded() -> DatabaseQueue? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, let path else { return nil }
        if let connection { return connection }
        var config = Configuration()
        config.readonly = true
        config.label = "com.nucleic.metadata.launch-reader"
        config.qos = .userInitiated
        // A WAL reader is only ever busy while the file is being recovered or its last connection
        // closes; wait that out briefly rather than failing the seed.
        config.busyMode = .timeout(2)
        guard let opened = try? DatabaseQueue(path: path, configuration: config) else { return nil }
        connection = opened
        return opened
    }
}

/// The reserved read lane: a few dedicated read-only connections (`LaunchReader`s) outside the
/// `DatabasePool`, for the reads that must not queue behind the pool's first-in-first-out reader
/// wait — the launch-critical ones (`StoreReadLanePreference.reserved`) and interactive ones that
/// find the pool saturated (`.automatic`). Each read goes to the connection with the fewest reads
/// in flight; ties go to the first, so the presence seed's connection (listed last) is used only
/// when the others are busy.
///
/// Two connections, not one and not five: the explicit reads are tiny (a handful of rows), so one
/// connection would do for them, but an interactive overflow read can be a whole-table decode
/// (`loadAllSessions`, ~2,900 rows on the soak host) and must not serialise node start's
/// `allActiveTransfers()` behind it; a second connection covers that. More would only shadow the
/// pool, which stays the main path.
final class ReservedReadLane: @unchecked Sendable {
    /// Dedicated connections the store opens for the lane, the presence seed's included.
    static let connectionCount = 2

    private let connections: [LaunchReader]
    private let lock = NSLock()
    private var inFlight: [Int]

    init(connections: [LaunchReader]) {
        precondition(!connections.isEmpty, "a reserved lane needs at least one connection")
        self.connections = connections
        self.inFlight = Array(repeating: 0, count: connections.count)
    }

    /// Runs `work` in a read transaction on the least busy connection; `completion` as
    /// `LaunchReader.read` (`Unavailable` when no connection could be opened).
    func read<T: Sendable>(
        _ work: @escaping @Sendable (Database) throws -> T,
        completion: @escaping @Sendable (Result<T, Error>) -> Void
    ) {
        lock.lock()
        var leastBusy = 0
        for candidate in inFlight.indices where inFlight[candidate] < inFlight[leastBusy] {
            leastBusy = candidate
        }
        inFlight[leastBusy] += 1
        lock.unlock()
        let index = leastBusy
        connections[index].read(work) { [self] result in
            lock.lock()
            inFlight[index] -= 1
            lock.unlock()
            completion(result)
        }
    }

    func close() {
        for connection in connections { connection.close() }
    }
}

/// GRDB-backed `SessionMetadataStore` (RUNTIME §4). WAL-mode SQLite on disk;
/// an in-memory queue for tests. Named to avoid clashing with GRDB's own
/// `Database` type used inside the read/write closures.
public final class GRDBMetadataStore: SessionMetadataStore, HydrangeaTransferPersistence {
    /// Internal (not private) so same-module extensions in sibling files — e.g. the cast table
    /// (`GRDBMetadataStore+Cast.swift`) — share the one connection/migration lifecycle. Every
    /// `read` through it is labelled and timed (`StoreReadMonitor`); the raw GRDB connection is
    /// `writer.base`.
    let writer: InstrumentedWriter
    /// Who holds the pool's readers, and the slow-acquire notice (`db read waited …`).
    let readMonitor: StoreReadMonitor
    /// The dedicated read-only connection for launch-critical small reads (the presence seed).
    let launchReader: LaunchReader
    /// The reserved read lane (`launchReader` plus one more dedicated connection); nil for an
    /// in-memory store.
    let reservedLane: ReservedReadLane?

    /// The pool's reader count: GRDB's default, now stated, because the lane choice compares
    /// against it. The Canary 1040 stall was one burst of ~2,200 queued reads; a bigger pool would
    /// only have drained it a little sooner, while the reserved lane takes node start out of it.
    static let poolReaderCount = 5

    /// Opens (and migrates) the store. `path == nil` → an in-memory queue (tests);
    /// a path → a WAL-mode `DatabasePool` under `Application Support/Nucleic`.
    /// Read-only disk opens skip migrations, including the newer-schema migration check.
    public init(path: String?, readOnly: Bool = false) throws {
        let base: any DatabaseWriter
        if let path {
            if !readOnly {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                    withIntermediateDirectories: true)
            }
            var config = Configuration()
            config.readonly = readOnly
            config.maximumReaderCount = Self.poolReaderCount
            config.prepareDatabase { try $0.execute(sql: "PRAGMA foreign_keys = ON") }
            base = try DatabasePool(path: path, configuration: config)
        } else {
            base = try DatabaseQueue()
        }
        let monitor = StoreReadMonitor()
        readMonitor = monitor
        launchReader = LaunchReader(path: path)
        var lane: ReservedReadLane?
        if path != nil {
            var connections = (1..<ReservedReadLane.connectionCount).map { _ in
                LaunchReader(path: path)
            }
            connections.append(launchReader)
            lane = ReservedReadLane(connections: connections)
        }
        reservedLane = lane
        writer = InstrumentedWriter(
            base: base, monitor: monitor, reserved: lane, poolReaderLimit: Self.poolReaderCount)
        if !readOnly { try Self.migrator.migrate(base) }
    }

    deinit {
        launchReader.close()
        reservedLane?.close()
    }

    // MARK: - Schema (RUNTIME §4; device table deferred to M4)

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE project (
                  id TEXT PRIMARY KEY,
                  name TEXT NOT NULL,
                  root_path TEXT NOT NULL,
                  default_branch TEXT NOT NULL,
                  default_backend TEXT,
                  worktree_base TEXT,
                  setup_script TEXT,
                  setup_policy TEXT NOT NULL DEFAULT 'block',
                  created_at DATETIME NOT NULL
                );
                """)
            try db.execute(sql: """
                CREATE TABLE session (
                  id TEXT PRIMARY KEY,
                  project_id TEXT NOT NULL,
                  backend TEXT NOT NULL,
                  backend_session_id TEXT,
                  title TEXT NOT NULL,
                  status TEXT NOT NULL,
                  worktree_path TEXT,
                  branch TEXT,
                  base_sha TEXT,
                  model TEXT,
                  last_seq INTEGER NOT NULL DEFAULT 0,
                  transcript_path TEXT NOT NULL,
                  native_transcript_path TEXT,
                  diff_files INTEGER, diff_added INTEGER, diff_removed INTEGER,
                  ahead INTEGER, behind INTEGER,
                  created_at DATETIME NOT NULL,
                  updated_at DATETIME NOT NULL
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_session_project ON session(project_id, updated_at);")
            try db.execute(sql: """
                CREATE TABLE approval (
                  id TEXT PRIMARY KEY,
                  session_id TEXT NOT NULL,
                  tool_call_id TEXT,
                  tool_name TEXT NOT NULL,
                  title TEXT NOT NULL,
                  risk TEXT NOT NULL,
                  input TEXT NOT NULL,
                  created_at DATETIME NOT NULL,
                  resolved_at DATETIME,
                  decision TEXT, decided_by TEXT
                );
                """)
            try db.execute(sql:
                "CREATE INDEX idx_approval_pending ON approval(session_id) WHERE resolved_at IS NULL;")
        }
        migrator.registerMigration("v2-effort") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN effort TEXT;")
        }
        migrator.registerMigration("v3-flags") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN auto INTEGER NOT NULL DEFAULT 0;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN favorite INTEGER NOT NULL DEFAULT 0;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v4-summary") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN summary TEXT;")
        }
        migrator.registerMigration("v5-todos") { db in
            try db.execute(sql: """
                CREATE TABLE todo (
                  id TEXT PRIMARY KEY,
                  text TEXT NOT NULL,
                  project_id TEXT,
                  status TEXT NOT NULL DEFAULT 'open',
                  dispatched_session_id TEXT,
                  created_at DATETIME NOT NULL,
                  updated_at DATETIME NOT NULL
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_todo_updated ON todo(updated_at);")
        }
        migrator.registerMigration("v6-todo-summary") { db in
            try db.execute(sql: "ALTER TABLE todo ADD COLUMN summary TEXT;")
        }
        migrator.registerMigration("v7-sandbox") { db in
            try db.execute(sql: "ALTER TABLE project ADD COLUMN sandbox_config TEXT;")
        }
        migrator.registerMigration("v8-disposition") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN last_turn_disposition TEXT;")
        }
        migrator.registerMigration("v9-todo-triage") { db in
            try db.execute(sql: "ALTER TABLE todo ADD COLUMN triage_level TEXT;")
            try db.execute(sql: "ALTER TABLE todo ADD COLUMN triage_rank INTEGER;")
            try db.execute(sql: "ALTER TABLE todo ADD COLUMN triage_reason TEXT;")
        }
        migrator.registerMigration("v10-autoship") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN auto_ship INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v11-unseen-completion") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN unseen_completion INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v12-last-event-autoship") { db in
            try db.execute(
                sql: "ALTER TABLE session ADD COLUMN last_event_was_autoship INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v13-autoship-failed") { db in
            try db.execute(
                sql: "ALTER TABLE session ADD COLUMN auto_ship_failed INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v14-parent-refs") { db in
            // Parent/root pointers for the lock domain (LOCKING §3.5). parent_ref = release
            // target; root_ref = lock domain (the tree's top-level branch); parent_session_id
            // links a nested child to its parent session.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN parent_ref TEXT;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN root_ref TEXT;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN parent_session_id TEXT;")
        }
        migrator.registerMigration("v15-last-user-message") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN last_user_message_at DATETIME;")
        }
        migrator.registerMigration("v16-archived-at") { db in
            try db.execute(sql: "ALTER TABLE session ADD COLUMN archived_at DATETIME;")
        }
        migrator.registerMigration("v17-autoship-branch") { db in
            // Per-project autoship destination override; NULL → the project's default branch.
            try db.execute(sql: "ALTER TABLE project ADD COLUMN auto_ship_branch TEXT;")
            // Per-session autoship destination override; NULL → inherit the project's.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN ship_branch TEXT;")
        }
        migrator.registerMigration("v18-project-archived") { db in
            // When the project was archived; NULL → active.
            try db.execute(sql: "ALTER TABLE project ADD COLUMN archived_at DATETIME;")
        }
        migrator.registerMigration("v19-autoship-conflict") { db in
            // Sticky "autoship hit a merge conflict but stayed armed" marker; 0 → no conflict.
            try db.execute(
                sql: "ALTER TABLE session ADD COLUMN auto_ship_conflict INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v20-nvrsion") { db in
            // Per-project nvrsion (Beta) config, JSON-encoded like sandbox_config; NULL → off
            // (NVRSION §8, §10). New fields are additive within the JSON, no further migration.
            try db.execute(sql: "ALTER TABLE project ADD COLUMN nvrsion_config TEXT;")
        }
        migrator.registerMigration("v21-activity-cache") { db in
            // Derived per-session rollup powering the home dashboard (message count + per-day
            // histogram), so it renders from a query instead of re-scanning every transcript on
            // the main thread. Pure cache — rebuildable from the transcript; `last_seq` is the
            // cursor it was computed at (recompute when the session's live lastSeq advances).
            // CASCADE so a deleted session drops its cache row.
            try db.execute(sql: """
                CREATE TABLE session_activity (
                  session_id TEXT PRIMARY KEY REFERENCES session(id) ON DELETE CASCADE,
                  last_seq INTEGER NOT NULL,
                  message_count INTEGER NOT NULL,
                  activity_json TEXT NOT NULL
                );
                """)
        }
        migrator.registerMigration("v22-activity-tokens") { db in
            // Extend the per-session rollup with token usage: a grand total and a per-day
            // histogram (same shape as activity_json), so the dashboard can show total tokens and
            // the activity grid can shade by tokens-per-day.
            try db.execute(sql: """
                ALTER TABLE session_activity ADD COLUMN token_count INTEGER NOT NULL DEFAULT 0;
                """)
            try db.execute(sql: """
                ALTER TABLE session_activity ADD COLUMN tokens_json TEXT NOT NULL DEFAULT '{}';
                """)
            // Existing rows carry no token data but still match their session's last_seq, so they'd
            // be served as "fresh" and never rescanned — leaving historical tokens permanently 0
            // for idle sessions. The rollup is a pure cache, so clear it: the next dashboard load
            // treats every session as stale and rebuilds it (off-main) with token data folded in.
            try db.execute(sql: "DELETE FROM session_activity;")
        }
        migrator.registerMigration("v23-transfer") { db in
            // Session transfer Mac→Mac (mesh P5). Tombstone columns on `session`: a moved session
            // is `archived = true` PLUS these, so it rides the existing archived read/sweep path
            // (NOT a new SessionStatus case, which would break shipped iPhones' strict decode).
            try db.execute(sql: "ALTER TABLE session ADD COLUMN moved_to_device_id TEXT;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN moved_at DATETIME;")
            // The in-flight transfer lock — one row per active transfer. Visible to sweeps/reconcile
            // so a mid-transfer session is never pruned, and scanned on relaunch to reconcile
            // deterministically (a `tombstoned` source re-sends commit; a `ready` dest awaits it).
            // No FK to session(id): the destination stages a transfer BEFORE the session row exists.
            try db.execute(sql: """
                CREATE TABLE session_transfer (
                  transfer_id TEXT PRIMARY KEY,
                  session_id TEXT NOT NULL,
                  direction TEXT NOT NULL,
                  peer_device_id TEXT NOT NULL,
                  state TEXT NOT NULL,
                  created_at DATETIME NOT NULL,
                  updated_at DATETIME NOT NULL
                );
                """)
            // A session may have at most one active transfer at a time (quiesce/2-phase-commit
            // safety). Terminal states (committed/activated) are excluded so a completed transfer
            // doesn't block a future one; the lock row is cleared on completion anyway.
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_session_transfer_active
                  ON session_transfer(session_id)
                  WHERE state NOT IN ('committed', 'activated');
                """)
        }
        migrator.registerMigration("v24-transfer-provenance") { db in
            // Where a transferred session arrived from (mesh P5): the source Mac's `HostID`, set by
            // the importer at staging. Drives a "Arrived from <Mac>" note. Nullable — nil for a
            // session created here — so existing rows migrate untouched.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN arrived_from_device_id TEXT;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN arrived_at DATETIME;")
        }
        // Migration ids are recorded in every existing database, so they keep the pre-Workers-rename
        // "subagent" spelling — renaming one would make an already-migrated database re-run it.
        migrator.registerMigration("v25-subagent-parent") { db in
            // The spawning session's id when this session is a machine-spawned worker (Orchestra's
            // `nucleic_worker` tool). Nullable — nil for a user-started chat — so existing rows
            // migrate untouched. Drives hiding the worker from the sidebar and listing it under its
            // parent's Workers panel. See `Session.spawnedBySessionID`.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN spawned_by_session_id TEXT;")
        }
        migrator.registerMigration("v26-subagent-root") { db in
            // The *root* of a worker's spawn lineage — the top-level chat the whole worker tree
            // descends from. A worker can itself spawn workers (Orchestra nesting); this rolls
            // every descendant up under the one root chat, while `spawned_by_session_id` keeps the
            // direct spawner. Nullable — nil for a user-started chat and for a worker spawned
            // before this column existed (its direct-parent tag still lists it) — so existing rows
            // migrate untouched. See `Session.rootSpawnedBySessionID`.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN root_spawned_by_session_id TEXT;")
        }
        migrator.registerMigration("v27-cast") { db in
            // Mesh casting (CastMessages.swift): one table for casts this host published
            // (origin_host_id == its own HostID) AND casts mirrored from peers. The PRIMARY KEY
            // *is* the mesh-wide cast identity, so idempotent ingest is INSERT OR IGNORE and
            // dedup needs no extra bookkeeping. State channels are compacted at write time
            // (older rows with the same key deleted); stream channels are retention-swept.
            try db.execute(sql: """
                CREATE TABLE cast_event (
                  origin_host_id TEXT NOT NULL,
                  channel        TEXT NOT NULL,
                  cast_seq       INTEGER NOT NULL,
                  mode           TEXT NOT NULL,
                  key            TEXT,
                  type_id        TEXT NOT NULL,
                  payload        BLOB NOT NULL,
                  deleted        INTEGER NOT NULL DEFAULT 0,
                  sent_at        DATETIME NOT NULL,
                  received_at    DATETIME NOT NULL,
                  PRIMARY KEY (origin_host_id, channel, cast_seq)
                );
                """)
            try db.execute(sql:
                "CREATE INDEX idx_cast_state_key ON cast_event(origin_host_id, channel, key);")
        }
        migrator.registerMigration("v28-mesh-dispatch") { db in
            // Durable mesh-dispatch queue (mesh dispatch): a chat the user asked to run on the
            // mesh when no runner was free is parked here on the DISPATCHING host and retried
            // when one comes online. The dispatching host is the single driver (no cross-device
            // claim race). `project_id` is this host's own project id; `id` is the row/dispatch id.
            try db.execute(sql: """
                CREATE TABLE mesh_dispatch (
                  id         TEXT PRIMARY KEY,
                  project_id TEXT NOT NULL,
                  message    TEXT NOT NULL,
                  model      TEXT,
                  effort     TEXT,
                  auto       INTEGER,
                  created_at DATETIME NOT NULL
                );
                """)
        }
        migrator.registerMigration("v29-carbon") { db in
            // HISTORICAL — do not edit. Originally the "Hydrangea" (mesh work queue) origin marker.
            // The column is renamed to `covalence_origin_device_id` in v30 (branding: the network
            // layer is now "Hydrangea"). This migration's identifier and SQL are frozen so existing
            // databases replay identically before the v30 rename runs.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN carbon_origin_device_id TEXT;")
        }
        migrator.registerMigration("v30-covalence-rename") { db in
            // Hydrangea (mesh work queue): the device a Hydrangea-dispatched chat was issued from.
            // Non-null ⇒ the session is Hydrangea-managed (between-turn rebalancing; the origin
            // device is never a destination). Renames the v29 column to the Hydrangea brand; the
            // value is preserved for every existing row. See `Session.hydrangeaOriginDeviceID`.
            try db.execute(
                sql: "ALTER TABLE session RENAME COLUMN carbon_origin_device_id TO covalence_origin_device_id;")
        }
        migrator.registerMigration("v31-session-keywords") { db in
            // Cached search keywords for the sidebar's session index (see `Session.keywords`),
            // generated as background AFM work and persisted so relaunch reuses them.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN keywords TEXT;")
        }
        migrator.registerMigration("v32-session-revert-epoch") { db in
            // Monotonic count of transcript reverts (undo), bumped alongside the seq-counter
            // reset so mirrors/caches can detect a revert they missed (see
            // `Session.revertEpoch`). Existing rows start at 0 = never reverted.
            try db.execute(
                sql: "ALTER TABLE session ADD COLUMN revert_epoch INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v33-activity-revert-epoch") { db in
            // The revert epoch the dashboard activity rollup was computed at (see
            // `ActivityCacheEntry.revertEpoch`): a revert-then-regrow can return a transcript to
            // the exact `last_seq` an entry was keyed to with different content, so freshness
            // needs both cursors. Existing entries default to 0 — an ever-reverted session's
            // entry reads stale once and recomputes.
            try db.execute(
                sql: "ALTER TABLE session_activity ADD COLUMN revert_epoch INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v34-tool-summary") { db in
            // Cached AI tool-call summary lines (see `ToolSummaryCacheEntry`), so reopening a
            // chat renders the headlines the on-device model already wrote instead of
            // re-running the whole map→reduce over its transcript. Pure cache — rebuildable by
            // re-summarizing; CASCADE so a deleted session drops its lines. Keyed by
            // `tool_call_id` (backend-assigned, stable across runs), never by a per-process hash.
            try db.execute(sql: """
                CREATE TABLE tool_summary (
                  session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
                  tool_call_id TEXT NOT NULL,
                  kind TEXT NOT NULL,
                  line TEXT NOT NULL,
                  inputs TEXT NOT NULL DEFAULT '',
                  PRIMARY KEY (session_id, tool_call_id, kind)
                );
                """)
        }
        // Frozen: this migration identifier is persisted in existing databases.
        migrator.registerMigration("v35-nash-event") { db in
            // The Hydrashell Viewer's durable feed (docs/HYDRASHELL.md §9.4, locked decision): every hydrashell
            // emission — redacted previews included — so a session's shell history survives a
            // relaunch instead of dying with the in-memory ring. Deliberately **no** foreign key
            // to `session`: app-scoped emissions are keyed by a synthetic origin id
            // (`buildrun:<projectID>`, §7.7.3) that no session row exists for, and an FK would
            // reject them outright. Session deletion drops these rows explicitly instead.
            //
            // `AUTOINCREMENT` rather than a bare rowid: retention deletes oldest-first, and a
            // reused rowid would file a new row in front of history it postdates.
            // Frozen: the pre-rename table name below is part of the persisted schema.
            try db.execute(sql: """
                CREATE TABLE nash_event (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  session_id TEXT NOT NULL,
                  launch_id TEXT NOT NULL,
                  at DATETIME NOT NULL,
                  env_kind TEXT NOT NULL,
                  env_id TEXT NOT NULL,
                  env_label TEXT NOT NULL,
                  shell_id TEXT NOT NULL,
                  kind TEXT NOT NULL,
                  summary TEXT NOT NULL,
                  detail TEXT,
                  details TEXT NOT NULL,
                  preview TEXT,
                  bytes INTEGER,
                  truncated INTEGER NOT NULL DEFAULT 0,
                  hash TEXT
                );
                """)
            // Both reads are "this session, newest first", and so is the per-session trim.
            // Frozen: the pre-rename index and table names are part of the persisted schema.
            try db.execute(sql: "CREATE INDEX idx_nash_event_session ON nash_event(session_id, id);")
        }
        migrator.registerMigration("v36-intelligence-routing") { db in
            // Intelligence-routing provenance (see `Session.routedPurpose`): which classified
            // purpose + slider level produced the session's model/effort, and the router's
            // one-line rationale. Transparency only — never read back into a run.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN routed_purpose TEXT;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN routed_level INTEGER;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN routed_reason TEXT;")
        }
        migrator.registerMigration("v37-context-switch-muted") { db in
            // Durable per-chat opt-out for Context Switch offers. Existing chats remain eligible.
            try db.execute(
                sql: "ALTER TABLE session ADD COLUMN context_switch_muted INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v38-pull-request-link") { db in
            // Session→PR linkage (`AppStore.openPullRequest`): the opened PR's URL/number/base,
            // so the sidebar/ship sheet can show and reopen it without re-querying GitHub.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN pull_request_url TEXT;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN pull_request_number INTEGER;")
            try db.execute(sql: "ALTER TABLE session ADD COLUMN pull_request_base TEXT;")
        }
        migrator.registerMigration("v39-orchestra-sequences") { db in
            // Durable placement of a worker inside an ordered delegation-plan chain. JSON keeps
            // the small, UI-facing shape additive without spreading a transient orchestration
            // concern across several nullable columns. Existing workers remain ordinary rows.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN orchestra_sequence TEXT;")
        }
        migrator.registerMigration("v40-orchestra-batches") { db in
            // Durable placement of a worker inside an independent delegation-plan batch. JSON
            // keeps the small, UI-facing shape additive without splitting it across nullable
            // columns. Existing workers stay as ungrouped rows.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN orchestra_batch TEXT;")
        }
        migrator.registerMigration("v41-orchestra-task") { db in
            // The exact task label an Orchestra worker was dispatched with — the identity a
            // re-bind must match (LOCKING §11.6). Durable because re-binding exists to survive a
            // crash or chat restart, so the check has to outlive the in-memory coordinator.
            // Workers spawned before this column exists read NULL and fall back to their title,
            // which the same label produced.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN orchestra_task TEXT;")
        }
        migrator.registerMigration("v42-suppress-push-pr-prompt") { db in
            // Durable per-project opt-out for the composer suggestion shown after an Autoship push.
            // Existing projects remain eligible.
            try db.execute(
                sql: "ALTER TABLE project ADD COLUMN suppress_push_pr_prompt INTEGER NOT NULL DEFAULT 0;")
        }
        migrator.registerMigration("v43-pending-handover") { db in
            // Context Switch brief held for the user's next message. Durable so quitting between
            // an accepted switch and that message doesn't hand the new engine an empty context.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN pending_handover TEXT;")
        }
        migrator.registerMigration("v44-pull-request-handoff") { db in
            // The pull request a chat was opened *for* (`Session.pullRequestHandoff`). Durable
            // because it is read on every turn, not just the first: it gates
            // `nucleic_pull_request_review`, supplies that turn's briefing, and is one of the facts
            // `PullRequestChatLinks` joins on — all three of which silently went missing across a
            // relaunch while this lived only in memory. JSON keeps the shape additive. Chats
            // created before this column exists read NULL, exactly as an ordinary chat does.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN pull_request_handoff TEXT;")
        }
        migrator.registerMigration("v45-obsidian") { db in
            // Per-project Obsidian choices, JSON-encoded like sandbox/nvrsion. NULL inherits the
            // app-wide preferences without materializing a project-specific configuration.
            try db.execute(sql: "ALTER TABLE project ADD COLUMN obsidian_config TEXT;")
        }
        migrator.registerMigration("v46-completion-acknowledgement") { db in
            // Starts the collapsed-sidebar Done grace period when the user actually sees the
            // completion. NULL means unseen, not completed, or a legacy row with no known ack.
            try db.execute(
                sql: "ALTER TABLE session ADD COLUMN completion_acknowledged_at DATETIME;")
        }
        migrator.registerMigration("v47-mcp-servers") { db in
            try db.execute(sql: """
                CREATE TABLE mcp_servers (
                  id TEXT PRIMARY KEY,
                  json TEXT NOT NULL
                );
                """)
            try db.execute(sql: """
                CREATE TABLE mcp_server_overrides (
                  server_id TEXT PRIMARY KEY,
                  json TEXT NOT NULL
                );
                """)
            try db.execute(sql: "ALTER TABLE project ADD COLUMN mcp_config TEXT;")
        }
        migrator.registerMigration("v48-hydrangea-materialization") { db in
            // Which local project a foreign namespace landed in. Composite key because one local
            // project may hold several origins' namespaces, and one origin project may have been
            // materialized from more than one writer. Cascade: a deleted project's binding is a
            // pointer to nothing.
            try db.execute(sql: """
                CREATE TABLE hydrangea_materialized_namespace_binding (
                  local_project_id TEXT NOT NULL
                    REFERENCES project(id) ON DELETE CASCADE,
                  source_project_uuid TEXT NOT NULL,
                  source_device_id TEXT NOT NULL,
                  created_at DATETIME NOT NULL,
                  PRIMARY KEY (local_project_id, source_project_uuid, source_device_id)
                );
                """)
            // The acquisition journal. `payload_digest` is immutable for the life of the key: a
            // retry carrying a different digest is a different request wearing an old name, and
            // is rejected before any side effect. No foreign key to `project` — the journal
            // exists precisely for the window in which the project row does not yet.
            try db.execute(sql: """
                CREATE TABLE hydrangea_project_acquisition (
                  source_device_id TEXT NOT NULL,
                  acquisition_request_id TEXT NOT NULL,
                  payload_digest TEXT NOT NULL,
                  phase TEXT NOT NULL,
                  staging_path TEXT NOT NULL,
                  -- Whether `staging_path` is an adopted project's own repository rather than a
                  -- directory this request built. Durable because adoption is decided before the
                  -- first phase advance, so the phase ladder alone cannot tell the two apart and
                  -- boot recovery would delete the user's checkout.
                  adopted_existing_project INTEGER NOT NULL DEFAULT 0,
                  final_path TEXT,
                  local_project_id TEXT,
                  origin_project_id TEXT NOT NULL,
                  source_project_uuid TEXT NOT NULL,
                  pin_json TEXT NOT NULL,
                  terminal_acquisition TEXT,
                  terminal_error TEXT,
                  created_at DATETIME NOT NULL,
                  updated_at DATETIME NOT NULL,
                  PRIMARY KEY (source_device_id, acquisition_request_id)
                );
                """)
            // Applied-holder proof. Keyed by both manifest IDs so one project can prove several
            // exact lane pairs, and carrying the common object directory because the proof is
            // about objects in a specific database, not about a project row.
            try db.execute(sql: """
                CREATE TABLE hydrangea_applied_project_pin (
                  local_project_id TEXT NOT NULL,
                  source_project_uuid TEXT NOT NULL,
                  source_device_id TEXT NOT NULL,
                  history_manifest_id TEXT NOT NULL,
                  root_manifest_id TEXT NOT NULL,
                  pin_json TEXT NOT NULL,
                  common_git_dir TEXT NOT NULL,
                  promised_commits TEXT NOT NULL,
                  promised_trees TEXT NOT NULL,
                  verified_at DATETIME NOT NULL,
                  PRIMARY KEY (
                    local_project_id, source_project_uuid, source_device_id,
                    history_manifest_id, root_manifest_id)
                );
                """)
            // Start receipts. A row with neither session nor error is a start that began and did
            // not finish: it must be reconciled, never re-run into a second session.
            try db.execute(sql: """
                CREATE TABLE hydrangea_dispatch_start_receipt (
                  source_device_id TEXT NOT NULL,
                  dispatch_intent_id TEXT NOT NULL,
                  payload_digest TEXT NOT NULL,
                  session_id TEXT,
                  terminal_error TEXT,
                  -- Whether `terminal_error` is this host's final answer or a "not yet". A
                  -- transiently refused row is deliberately *not* complete: the sender's same
                  -- dispatch ID re-attempts against it, instead of the key being poisoned by one
                  -- unlucky moment. NULL reads as terminal, which is the fail-closed answer.
                  refusal_class TEXT,
                  created_at DATETIME NOT NULL,
                  updated_at DATETIME NOT NULL,
                  PRIMARY KEY (source_device_id, dispatch_intent_id)
                );
                """)
        }
        migrator.registerMigration("v49-project-key-cleanup-obligation") { db in
            // A singleton write-ahead obligation in the metadata database, deliberately separate
            // from Hydrangea custody's control directory. Only verified aggregate + custody
            // deletion clears it; a restart reads it before materialization admission opens.
            try db.execute(sql: """
                CREATE TABLE hydrangea_project_key_security_state (
                  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                  material_cleanup_pending INTEGER NOT NULL DEFAULT 0
                );
                """)
            try db.execute(sql: """
                INSERT INTO hydrangea_project_key_security_state (
                  singleton, material_cleanup_pending) VALUES (1, 0);
                """)
        }
        migrator.registerMigration("v50-project-key-store-authority") { db in
            // The authority file lives with the keys and therefore disappears with removable
            // storage. Its immutable mirror stays in the boot-volume metadata database so a
            // same-path replacement cannot satisfy or clear a cleanup obligation.
            try db.execute(sql: """
                ALTER TABLE hydrangea_project_key_security_state
                ADD COLUMN store_authority_id TEXT;
                """)
        }
        migrator.registerMigration("v51-root-keyed-project-key-store-authority") { db in
            // v50 could name only one authority globally, which made a copied authority file at
            // an old root indistinguishable from the active relocated store. Keep v50 solely as
            // a migration seed; all current authority is root-keyed and explicitly retired.
            try db.execute(sql: """
                CREATE TABLE hydrangea_project_key_store_authority (
                  canonical_root TEXT PRIMARY KEY NOT NULL,
                  authority_id TEXT NOT NULL,
                  epoch INTEGER NOT NULL CHECK (epoch >= 0),
                  state TEXT NOT NULL CHECK (state IN ('active', 'retired'))
                );
                """)
            try db.execute(sql: """
                CREATE UNIQUE INDEX hydrangea_project_key_store_one_active
                ON hydrangea_project_key_store_authority(state)
                WHERE state = 'active';
                """)
        }
        migrator.registerMigration("v52-project-key-tombstone-retry") { db in
            // The exact absorbed whole-kind deletion survives every crash window between gate
            // closure, physical purge, and the node-owned tombstone ledger commit. Absence is the
            // clean state; when present this is one strict, typed singleton row.
            try db.execute(sql: """
                CREATE TABLE hydrangea_project_key_tombstone_retry (
                  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                  kind TEXT NOT NULL,
                  deleted_at REAL NOT NULL,
                  origin_device_id TEXT NOT NULL
                );
                """)
        }
        migrator.registerMigration("v53-hydrangea-pending-retirement") { db in
            // A deleted chat's Hydrangea streams still to be tombstoned, inserted in the
            // transaction that deletes its session row and removed once the retire lands. No
            // foreign key: the row this names is gone by design, and so may be its project.
            try db.execute(sql: """
                CREATE TABLE hydrangea_pending_retirement (
                  session_id TEXT PRIMARY KEY NOT NULL,
                  project_uuid TEXT NOT NULL,
                  project_json TEXT NOT NULL,
                  created_at REAL NOT NULL
                );
                """)
        }
        migrator.registerMigration("v54-session-owner-fence") { db in
            // The session owner-generation fence (AGENT_RESUSCITATION §4.3). A NULL owner means
            // this host: the database does not know its own device ID, and every existing row is
            // a session this host created or received. Generation 1 matches the placeholder the
            // shard heads already carry. `SessionRow` never names these columns, so an ordinary
            // session save cannot overwrite a claim.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN owner_device_id TEXT;")
            try db.execute(sql: """
                ALTER TABLE session
                ADD COLUMN owner_generation INTEGER NOT NULL DEFAULT 1;
                """)
        }
        migrator.registerMigration("v55-resuscitation-candidates") { db in
            // Peer sessions this Mac could rebuild if their owner died (AGENT_RESUSCITATION §10
            // item 2): the owner's last stamped summary, kept after the peer disconnects. No
            // foreign key: these name another Mac's sessions, which have no row here.
            try db.execute(sql: """
                CREATE TABLE resuscitation_candidate (
                  session_id TEXT PRIMARY KEY NOT NULL,
                  owner_device_id TEXT NOT NULL,
                  candidate_json BLOB NOT NULL
                );
                """)
        }
        migrator.registerMigration("v56-resuscitation-opt-out-and-provenance") { db in
            // The per-project opt-out (AGENT_RESUSCITATION decision 5): rescuable unless set.
            try db.execute(sql: """
                ALTER TABLE project
                ADD COLUMN resuscitation_opt_out BOOLEAN NOT NULL DEFAULT 0;
                """)
            // Whether a session arrived here by resuscitation rather than a cooperative
            // transfer, so the destination can say "Resuscitated from <Mac>".
            try db.execute(sql: """
                ALTER TABLE session
                ADD COLUMN arrived_by_resuscitation BOOLEAN NOT NULL DEFAULT 0;
                """)
        }
        migrator.registerMigration("v57-cast-channel-index") { db in
            // The launch-time runner-presence seed reads one channel across origins
            // (`castStateSnapshot(channel:)`); the existing cast indexes all lead with
            // origin_host_id, so that read was a table scan. Additive: an older build ignores an
            // extra index, so no data-root format bump.
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_cast_channel
                ON cast_event(channel, origin_host_id, cast_seq);
                """)
        }
        migrator.registerMigration("v58-project-remote-pin") { db in
            // H3 landing 1b (the origin pin, pin rule P-1): where the app pushes and fetches for a project whose
            // repository an agent can write. Read and written only by the app on this Mac; never synced, never in the
            // repository. `ON DELETE CASCADE`: a deleted project loses its pins. One `push-and-fetch` row per project
            // (the partial unique index); `fetch-only` rows are admitted for later. Additive: an older build ignores
            // an extra table, so no data-root format bump.
            try db.execute(sql: """
                CREATE TABLE project_remote_pin (
                    project_id TEXT NOT NULL REFERENCES project(id) ON DELETE CASCADE,
                    name TEXT NOT NULL,
                    role TEXT NOT NULL CHECK (role IN ('push-and-fetch', 'fetch-only')),
                    fetch_url TEXT NOT NULL,
                    push_url TEXT,
                    lfs_url TEXT,
                    lfs_push_url TEXT,
                    source TEXT NOT NULL,
                    source_device_id TEXT,
                    confirmed_at DOUBLE NOT NULL,
                    confirmed_on_device_id TEXT NOT NULL,
                    PRIMARY KEY (project_id, name)
                );
                CREATE UNIQUE INDEX idx_project_remote_pin_push
                ON project_remote_pin(project_id) WHERE role = 'push-and-fetch';
                """)
        }
        migrator.registerMigration("v59-fast-mode") { db in
            // Per-chat Claude fast mode (`Session.fastMode`). Additive with a default: an older build
            // ignores the column and its inserts read back as standard speed, so no data-root format bump.
            try db.execute(sql: "ALTER TABLE session ADD COLUMN fast_mode INTEGER NOT NULL DEFAULT 0;")
        }
        return migrator
    }

    // MARK: - Projects

    public func saveProject(_ project: Project) async throws {
        try await writer.write { db in
            try ProjectRow(project).upsert(db)
        }
    }

    /// H3 round 6d (delta review 9 F5): one conditional `UPDATE` of the sandbox column alone, only where it is still NULL,
    /// so a settings save that stored a value (or changed any other column) between the caller's read and this write is
    /// never overwritten. The value is encoded by `ProjectRow` itself (the row's own encoding of `sandbox_config`).
    public func storeProjectSandboxIfUnset(id: ProjectID, sandbox: ProjectSandbox) async throws -> Bool {
        try await writer.write { db in
            guard var project = try ProjectRow.fetchOne(db, key: id.rawValue)?.toProject() else { return false }
            project.sandbox = sandbox
            guard let encoded = ProjectRow(project).sandbox_config else { return false }
            try db.execute(
                sql: "UPDATE project SET sandbox_config = ? WHERE id = ? AND sandbox_config IS NULL",
                arguments: [encoded, id.rawValue])
            return db.changesCount > 0
        }
    }

    /// H3 round 6e (review C-3): the project upsert in one write transaction, with the sandbox column written as the new
    /// value when one is given and otherwise the value the row already holds: a save never writes NULL over a stored
    /// sandbox value (a peer's, the conditional marking's, another window's), whatever copy the caller started from.
    /// The column is encoded by `ProjectRow` itself. Returns the project as stored.
    public func saveProjectKeepingSandbox(_ project: Project) async throws -> Project {
        try await writer.write { db in
            var row = ProjectRow(project)
            var stored = project
            if row.sandbox_config == nil,
               let existing = try ProjectRow.fetchOne(db, key: project.id.rawValue),
               let kept = existing.sandbox_config
            {
                row.sandbox_config = kept
                stored.sandbox = existing.toProject().sandbox
            }
            try row.upsert(db)
            return stored
        }
    }

    /// Round 6g (review RD, RD6f-5; H3-D144): one `UPDATE` of the two location columns alone, so whatever else a
    /// concurrent save wrote to the row (its name, sandbox value, settings) is kept.
    /// Round 6h (review Z, Z6g-16; H3-D165): ONE conditional statement: the row is written only while its `root_path` is
    /// one of `expectedRoots` (the old place), and its `worktree_base` only while it IS `previousWorktreeBase` (SQL `IS`:
    /// NULL matches only NULL); both comparisons by bytes (the columns have SQLite's default BINARY collation: `v1`'s
    /// `CREATE TABLE project`, never altered). A row that names a third place, or a base changed meanwhile, is never
    /// overwritten. When nothing was written, the row's place is read in the same write transaction: `.rowMissing`
    /// or `.rowElsewhere(<root_path>)`.
    public func setProjectLocation(
        id: ProjectID, expectedRoots: [String], rootPath: String, worktreeBase: String?, previousWorktreeBase: String?
    ) async throws -> ProjectLocationUpdate {
        let expectedMarks = Array(repeating: "?", count: expectedRoots.count).joined(separator: ", ")
        let statement = "UPDATE project SET root_path = ?, "
            + "worktree_base = CASE WHEN worktree_base IS ? THEN ? ELSE worktree_base END "
            + "WHERE id = ? AND root_path IN (\(expectedMarks))"
        return try await writer.write { db in
            // Built inside the closure, which then captures only strings.
            var values: [(any DatabaseValueConvertible)?] = [rootPath, previousWorktreeBase, worktreeBase, id.rawValue]
            values += expectedRoots.map { $0 as (any DatabaseValueConvertible)? }
            try db.execute(sql: statement, arguments: StatementArguments(values))
            if db.changesCount > 0 { return .changed }
            guard let place = try String.fetchOne(
                db, sql: "SELECT root_path FROM project WHERE id = ?", arguments: [id.rawValue])
            else { return .rowMissing }
            return .rowElsewhere(place)
        }
    }

    public func loadProjects() async throws -> [Project] {
        try await writer.read { db in
            try ProjectRow.order(Column("name")).fetchAll(db).map { $0.toProject() }
        }
    }

    public func deleteProject(id: ProjectID) async throws {
        _ = try await writer.write { db in
            try ProjectRow.deleteOne(db, key: id.rawValue)
            // The host deletes the project's sessions it loaded one by one first; a row naming a
            // backend this build does not know was never loaded, so it goes with the project here.
            let unknown = try Row.fetchAll(
                db, sql: "SELECT id, backend FROM session WHERE project_id = ?",
                arguments: [id.rawValue]
            ).compactMap { row -> String? in
                let backend: String = row["backend"]
                return BackendID(rawValue: backend) == nil ? row["id"] : nil
            }
            for sessionID in unknown {
                try SessionRow.deleteOne(db, key: sessionID)
            }
        }
    }

    // MARK: - MCP servers

    public func saveMCPServer(_ server: MCPServerConfig) async throws {
        let json = String(decoding: try JSONEncoder().encode(server), as: UTF8.self)
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO mcp_servers (id, json) VALUES (?, ?)
                    ON CONFLICT(id) DO UPDATE SET json = excluded.json
                    """,
                arguments: [server.id, json])
        }
    }

    public func loadMCPServers() async throws -> [MCPServerConfig] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT json FROM mcp_servers ORDER BY id ASC").map { row in
                let json: String = row["json"]
                return try JSONDecoder().decode(MCPServerConfig.self, from: Data(json.utf8))
            }
        }
    }

    public func deleteMCPServer(id: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM mcp_servers WHERE id = ?", arguments: [id])
        }
    }

    public func saveMCPServerOverride(_ override: MCPServerOverride) async throws {
        let json = String(decoding: try JSONEncoder().encode(override), as: UTF8.self)
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO mcp_server_overrides (server_id, json) VALUES (?, ?)
                    ON CONFLICT(server_id) DO UPDATE SET json = excluded.json
                    """,
                arguments: [override.serverID, json])
        }
    }

    public func loadMCPServerOverrides() async throws -> [MCPServerOverride] {
        try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT json FROM mcp_server_overrides ORDER BY server_id ASC"
            ).map { row in
                let json: String = row["json"]
                return try JSONDecoder().decode(MCPServerOverride.self, from: Data(json.utf8))
            }
        }
    }

    public func deleteMCPServerOverride(serverID: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM mcp_server_overrides WHERE server_id = ?",
                arguments: [serverID])
        }
    }

    // MARK: - Sessions

    public func saveSession(_ session: Session) async throws {
        try await writer.write { db in
            try SessionRow(session).upsert(db)
        }
    }

    /// A row whose stored backend id this build does not know is not a `Session` (the loaders below
    /// skip it; see ``UnavailableBackendSession``), so this answers nil for it.
    public func loadSession(id: SessionID) async throws -> Session? {
        try await writer.read { db in
            try SessionRow.fetchOne(db, key: id.rawValue)?.toSession()
        }
    }

    /// The reader holds only the row copy; the `Codable` decode — the whole cost of the read in the
    /// Canary 1040 sample — runs after the reader is back in the pool.
    public func loadSessions(projectID: ProjectID) async throws -> [Session] {
        let columns = try await writer.read { db in
            try Row.fetchAll(
                db,
                SessionRow
                    .filter(Column("project_id") == projectID.rawValue)
                    .order(Column("updated_at").desc)
            ).map(Self.detachedColumns)
        }
        return try columns.compactMap { try SessionRow(row: Self.row(from: $0)).toSession() }
    }

    /// As `loadSessions(projectID:)`: rows inside the read, decode outside it.
    public func loadAllSessions() async throws -> [Session] {
        let columns = try await writer.read { db in
            try Row.fetchAll(db, SessionRow.order(Column("updated_at").desc))
                .map(Self.detachedColumns)
        }
        return try columns.compactMap { try SessionRow(row: Self.row(from: $0)).toSession() }
    }

    /// A fetched row's column values as plain data: `Row` is not `Sendable` (GRDB ties it to the
    /// reader), `DatabaseValue` is, so this is what crosses out of the read.
    private static func detachedColumns(_ row: Row) -> [String: DatabaseValue] {
        var columns: [String: DatabaseValue] = [:]
        for (name, value) in row { columns[name] = value }
        return columns
    }

    /// The row `detachedColumns` was taken from, rebuilt outside the read for the `Codable` decode.
    private static func row(from columns: [String: DatabaseValue]) -> Row {
        let values: [String: (any DatabaseValueConvertible)?] = columns.mapValues { $0 }
        return Row(values)
    }

    /// A stored session naming a backend id this build does not know (written by a newer build, or
    /// arrived from a peer that links a plugin this one lacks). `BackendID` is a closed enum carried
    /// on the wire, so such a row cannot become a `Session`; the loaders skip it instead of
    /// retargeting it at another backend, and since nothing loads it nothing re-saves it, so its row
    /// (the raw id included) survives byte for byte until a build that knows the id reads it
    /// (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md §4.1, slice P10). The host surfaces each one as
    /// "<raw id> is not installed on this host" at restore; deleting its project deletes it.
    public struct UnavailableBackendSession: Sendable, Equatable {
        public let id: SessionID
        public let projectID: ProjectID
        public let title: String
        /// The stored backend id, verbatim.
        public let backend: String
    }

    /// Every stored session whose backend id this build does not know, newest first.
    public func loadUnavailableBackendSessions() async throws -> [UnavailableBackendSession] {
        try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT id, project_id, title, backend FROM session ORDER BY updated_at DESC"
            ).compactMap { row -> UnavailableBackendSession? in
                let backend: String = row["backend"]
                guard BackendID(rawValue: backend) == nil else { return nil }
                return UnavailableBackendSession(
                    id: SessionID(rawValue: row["id"]),
                    projectID: ProjectID(rawValue: row["project_id"]),
                    title: row["title"], backend: backend)
            }
        }
    }

    /// One transaction; each row is a compare-and-set on both stored paths (`IS` so a NULL native
    /// path compares too), so a row saved by anyone since it was planned is left alone, and
    /// `updated_at` is untouched: the chat did not change, only where its files are found.
    public func rebaseSessionTranscriptPaths(
        _ rebases: [SessionTranscriptPathRepair.Rebase]
    ) async throws -> Int {
        guard !rebases.isEmpty else { return 0 }
        return try await writer.write { db in
            var changed = 0
            for rebase in rebases {
                try db.execute(
                    sql: """
                        UPDATE session
                        SET transcript_path = ?, native_transcript_path = ?
                        WHERE id = ? AND transcript_path = ? AND native_transcript_path IS ?
                        """,
                    arguments: [
                        rebase.transcriptPath, rebase.nativeTranscriptPath,
                        rebase.sessionID.rawValue, rebase.storedTranscriptPath,
                        rebase.storedNativeTranscriptPath,
                    ])
                changed += db.changesCount
            }
            return changed
        }
    }

    /// The path repair's candidates, by byte range on the stored path (the column's BINARY
    /// collation, so case counts, unlike `LIKE`): `p + "/" < path < p + "0"` is exactly "starts
    /// with `p/`". Always two exclusion ranges (the root's spelling and its `/private` twin; the
    /// first repeated when there is no twin) so the statement has one shape. Reads four columns
    /// and decodes nothing else; a row naming an unknown backend is skipped as the loaders skip it
    /// (A2 P10: such a row is kept byte for byte until a build that knows it reads it).
    public func loadSessionTranscriptPathRepairCandidates(
        outside sessionsRoot: URL
    ) async throws -> [SessionTranscriptPathRepair.Row] {
        let ranges = SessionTranscriptPathRepair.candidateExclusionRanges(for: sessionsRoot)
        let bounds: [String] = ranges.isEmpty
            ? []
            : [ranges[0].lower, ranges[0].upper,
               ranges[ranges.count > 1 ? 1 : 0].lower, ranges[ranges.count > 1 ? 1 : 0].upper]
        return try await writer.read { db in
            let base = """
                SELECT id, backend, transcript_path, native_transcript_path FROM session
                WHERE transcript_path != '' AND moved_to_device_id IS NULL
                """
            let rows: [Row]
            if bounds.count == 4 {
                rows = try Row.fetchAll(
                    db,
                    sql: base + """

                        AND NOT (transcript_path > ? AND transcript_path < ?)
                        AND NOT (transcript_path > ? AND transcript_path < ?)
                        """,
                    arguments: [bounds[0], bounds[1], bounds[2], bounds[3]])
            } else {
                rows = try Row.fetchAll(db, sql: base)
            }
            return rows.compactMap { row -> SessionTranscriptPathRepair.Row? in
                let backend: String = row["backend"]
                guard BackendID(rawValue: backend) != nil else { return nil }
                return SessionTranscriptPathRepair.Row(
                    id: SessionID(rawValue: row["id"]), transcriptPath: row["transcript_path"],
                    nativeTranscriptPath: row["native_transcript_path"], isTombstone: false)
            }
        }
    }

    public func deleteSession(id: SessionID) async throws {
        try await deleteSession(id: id, retiring: nil)
    }

    public func deleteSession(id: SessionID, retiring: HydrangeaPendingRetirement?) async throws {
        let projectJSON = try retiring.map {
            String(decoding: try JSONEncoder().encode($0.project), as: UTF8.self)
        }
        try await writer.write { db in
            try SessionRow.deleteOne(db, key: id.rawValue)
            guard let retiring, let projectJSON else { return }
            try db.execute(
                sql: """
                    INSERT INTO hydrangea_pending_retirement (
                      session_id, project_uuid, project_json, created_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(session_id) DO UPDATE SET
                      project_uuid = excluded.project_uuid,
                      project_json = excluded.project_json
                    """,
                arguments: [
                    retiring.sessionID.rawValue, retiring.project.uuid.uuidString, projectJSON,
                    retiring.createdAt.timeIntervalSince1970,
                ])
        }
    }

    public func pendingHydrangeaRetirements() async throws -> [HydrangeaPendingRetirement] {
        try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT session_id, project_json, created_at
                    FROM hydrangea_pending_retirement
                    ORDER BY created_at ASC, session_id ASC
                    """
            ).map { row in
                let json: String = row["project_json"]
                let createdAt: Double = row["created_at"]
                return HydrangeaPendingRetirement(
                    sessionID: SessionID(rawValue: row["session_id"]),
                    project: try JSONDecoder().decode(
                        HydrangeaService.ProjectInput.self, from: Data(json.utf8)),
                    createdAt: Date(timeIntervalSince1970: createdAt))
            }
        }
    }

    public func clearHydrangeaRetirement(sessionID: SessionID) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM hydrangea_pending_retirement WHERE session_id = ?",
                arguments: [sessionID.rawValue])
        }
    }

    public func hydrangeaSessionAttributions() async throws -> [HydrangeaLegacySessionAttribution] {
        try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT id, covalence_origin_device_id
                    FROM session
                    ORDER BY id ASC
                    """)
                .map {
                    HydrangeaLegacySessionAttribution(
                        sessionID: $0["id"], originDeviceID: $0["covalence_origin_device_id"])
                }
        }
    }

    public func upsertHydrangeaSessionAttribution(
        _ attribution: HydrangeaLegacySessionAttribution
    ) async throws {
        try await writer.write { db in
            try Self.writeHydrangeaSessionAttribution(attribution, in: db)
        }
    }

    public func deleteHydrangeaSessionAttribution(sessionID: String) async throws {
        try await writer.write { db in
            try Self.writeHydrangeaSessionAttribution(
                HydrangeaLegacySessionAttribution(sessionID: sessionID, originDeviceID: nil),
                in: db)
        }
    }

    private static func writeHydrangeaSessionAttribution(
        _ attribution: HydrangeaLegacySessionAttribution, in db: Database
    ) throws {
        try db.execute(
            sql: "UPDATE session SET covalence_origin_device_id = ? WHERE id = ?",
            arguments: [attribution.originDeviceID, attribution.sessionID])
    }

    // MARK: - Activity cache (derived dashboard rollup)

    public func loadActivityCache() async throws -> [SessionID: ActivityCacheEntry] {
        try await writer.read { db in
            try ActivityRow.fetchAll(db).reduce(into: [:]) { acc, row in
                acc[SessionID(rawValue: row.session_id)] = row.toEntry()
            }
        }
    }

    public func saveActivityCache(_ sessionID: SessionID, _ entry: ActivityCacheEntry) async throws {
        let row = ActivityRow(sessionID: sessionID, entry: entry)
        try await writer.write { db in try row.upsert(db) }
    }

    // MARK: - Tool summary cache (derived AI headlines)

    public func loadToolSummaries(sessionID: SessionID) async throws -> [ToolSummaryCacheEntry] {
        let id = sessionID.rawValue
        return try await writer.read { db in
            try ToolSummaryRow
                .filter(Column("session_id") == id)
                .fetchAll(db)
                .compactMap { $0.toEntry() }
        }
    }

    public func saveToolSummaries(
        _ entries: [ToolSummaryCacheEntry], sessionID: SessionID
    ) async throws {
        guard !entries.isEmpty else { return }
        let rows = entries.map { ToolSummaryRow(sessionID: sessionID, entry: $0) }
        try await writer.write { db in
            for row in rows { try row.upsert(db) }
        }
    }

    // MARK: - Approvals

    public func saveApproval(_ request: ApprovalRequest) async throws {
        try await writer.write { db in
            try ApprovalRow(request).upsert(db)
        }
    }

    public func resolveApproval(_ resolved: ApprovalResolved) async throws {
        let decisionJSON = try Self.encodeDecision(resolved.decision)
        let id = resolved.id.rawValue
        let decidedBy = resolved.decidedBy
        let decidedAt = resolved.decidedAt
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE approval SET resolved_at = :at, decision = :decision, decided_by = :by
                    WHERE id = :id
                    """,
                arguments: ["at": decidedAt, "decision": decisionJSON, "by": decidedBy, "id": id])
        }
    }

    public func pendingApprovals(sessionID: SessionID) async throws -> [ApprovalRequest] {
        let sid = sessionID.rawValue
        return try await writer.read { db in
            try ApprovalRow
                .filter(Column("session_id") == sid && Column("resolved_at") == nil)
                .order(Column("created_at"))
                .fetchAll(db)
                .compactMap { try? $0.toRequest() }
        }
    }

    public func loadPendingApprovals() async throws -> [SessionID: [ApprovalRequest]] {
        try await writer.read { db in
            try ApprovalRow
                .filter(Column("resolved_at") == nil)
                .order(Column("created_at"))
                .fetchAll(db)
                .compactMap { try? $0.toRequest() }
                .reduce(into: [:]) { approvals, request in
                    approvals[request.sessionID, default: []].append(request)
                }
        }
    }

    // MARK: - Todos

    public func saveTodo(_ todo: Todo) async throws {
        try await writer.write { db in
            try TodoRow(todo).upsert(db)
        }
    }

    public func loadTodos() async throws -> [Todo] {
        try await writer.read { db in
            try TodoRow.order(Column("updated_at").desc).fetchAll(db).map { $0.toTodo() }
        }
    }

    public func deleteTodo(id: TodoID) async throws {
        _ = try await writer.write { db in
            try TodoRow.deleteOne(db, key: id.rawValue)
        }
    }

    // MARK: - Decision JSON helpers

    static func encodeDecision(_ decision: Decision) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(decision), as: UTF8.self)
    }

    // MARK: - Session transfer (mesh P5)

    public func beginTransfer(_ lock: SessionTransferLock) async throws {
        do {
            try await writer.write { db in try TransferRow(lock).insert(db) }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
            // The UNIQUE-while-active index rejected a second active transfer for this session.
            throw SessionTransferConflict(sessionID: lock.sessionID)
        }
    }

    public func updateTransferState(transferID: String, to state: SessionTransferState, at: Date) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE session_transfer SET state = ?, updated_at = ? WHERE transfer_id = ?",
                arguments: [state.rawValue, at, transferID])
        }
    }

    public func clearTransfer(transferID: String) async throws {
        _ = try await writer.write { db in
            try TransferRow.deleteOne(db, key: transferID)
        }
    }

    public func transfer(transferID: String) async throws -> SessionTransferLock? {
        try await writer.read { db in
            try TransferRow.fetchOne(db, key: transferID).map { try $0.toLock() }
        }
    }

    public func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? {
        try await writer.read { db in
            try TransferRow
                .filter(Column("session_id") == sessionID.rawValue)
                .fetchAll(db)
                .map { try $0.toLock() }
                .first { $0.state.isActive }
        }
    }

    public func allActiveTransfers() async throws -> [SessionTransferLock] {
        try await writer.read(lane: .reserved) { db in
            try TransferRow.fetchAll(db).map { try $0.toLock() }.filter { $0.state.isActive }
        }
    }

    public func sourceRecoveryFacts(
        transferID: String
    ) async throws -> TransferSourceRecoveryFacts? {
        try await writer.read { db in
            guard let transferRow = try TransferRow.fetchOne(db, key: transferID) else { return nil }
            let lock = try transferRow.toLock()
            guard lock.direction == .outbound, lock.state == .tombstoned,
                  let session = try SessionRow.fetchOne(db, key: lock.sessionID.rawValue),
                  let project = try ProjectRow.fetchOne(db, key: session.project_id),
                  let worktreePath = session.worktree_path,
                  let branch = session.branch,
                  let baseSHA = session.base_sha
            else { return nil }
            return TransferSourceRecoveryFacts(
                transferID: lock.transferID, sessionID: lock.sessionID,
                destinationDeviceID: lock.peerDeviceID,
                originProjectID: ProjectID(rawValue: session.project_id),
                projectRoot: URL(fileURLWithPath: project.root_path),
                worktree: TransferStagedWorktree(
                    path: URL(fileURLWithPath: worktreePath), branch: branch, baseSHA: baseSHA),
                tombstonedAt: lock.updatedAt)
        }
    }

    public func tombstoneSession(id: SessionID, movedToDeviceID: String, at: Date) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE session
                    SET archived = 1, archived_at = ?, moved_to_device_id = ?, moved_at = ?,
                        updated_at = ?, owner_device_id = NULL
                    WHERE id = ?
                    """,
                arguments: [at, movedToDeviceID, at, at, id.rawValue])
        }
    }

    // MARK: - Session owner fence (AGENT_RESUSCITATION §4.3)

    public func sessionOwnership(
        id: SessionID, localDeviceID: String
    ) async throws -> SessionOwnership? {
        try await writer.read { db in
            try Self.storedOwnership(id: id, localDeviceID: localDeviceID, in: db)
        }
    }

    public func claimSession(
        id: SessionID, _ claim: SessionOwnership, localDeviceID: String, at: Date
    ) async throws -> SessionOwnership? {
        try await writer.write { db in
            guard let current = try Self.storedOwnership(
                id: id, localDeviceID: localDeviceID, in: db)
            else { return nil }
            guard claim.outranks(current) else { return current }
            // This host's own claim stores the local marker, never its device ID, so any other
            // non-NULL owner means another device and launch can check without knowing its ID.
            let storedOwner =
                claim.ownerDeviceID == localDeviceID ? Self.localOwnerMarker : claim.ownerDeviceID
            try db.execute(
                sql: "UPDATE session SET owner_device_id = ?, owner_generation = ? WHERE id = ?",
                arguments: [storedOwner, Int64(claim.generation), id.rawValue])
            if current.ownerDeviceID == localDeviceID, claim.ownerDeviceID != localDeviceID {
                // Superseded: tombstone in the same write, so a relaunch after a crash here
                // already sees "Moved to <winner>". The explicit owner stays set, which keeps the
                // stamp right even if a still-running controller's save rewrites the moved columns.
                try db.execute(
                    sql: """
                        UPDATE session
                        SET archived = 1, archived_at = ?, moved_to_device_id = ?, moved_at = ?,
                            updated_at = ?
                        WHERE id = ?
                        """,
                    arguments: [at, claim.ownerDeviceID, at, at, id.rawValue])
            }
            return claim
        }
    }

    // MARK: - Resuscitation candidates (AGENT_RESUSCITATION §10 item 2)

    public func resuscitationCandidates() async throws -> [HydrangeaResuscitationCandidate] {
        try await writer.read { db in
            try Data.fetchAll(db, sql: "SELECT candidate_json FROM resuscitation_candidate")
                // A row an older build wrote in another shape is skipped, not fatal.
                .compactMap { try? JSONDecoder().decode(HydrangeaResuscitationCandidate.self, from: $0) }
        }
    }

    public func applyResuscitationCandidateChanges(
        _ changes: HydrangeaResuscitationLedger.Changes
    ) async throws {
        guard !changes.isEmpty else { return }
        let encoded = try changes.upserts.map { ($0, try JSONEncoder().encode($0)) }
        try await writer.write { db in
            for id in changes.removals {
                try db.execute(
                    sql: "DELETE FROM resuscitation_candidate WHERE session_id = ?",
                    arguments: [id.rawValue])
            }
            for (candidate, json) in encoded {
                try db.execute(
                    sql: """
                        INSERT INTO resuscitation_candidate (session_id, owner_device_id, candidate_json)
                        VALUES (?, ?, ?)
                        ON CONFLICT(session_id) DO UPDATE SET
                          owner_device_id = excluded.owner_device_id,
                          candidate_json = excluded.candidate_json
                        """,
                    arguments: [candidate.sessionID.rawValue, candidate.ownerDeviceID, json])
            }
        }
    }

    public func sessionOwnerGenerations() async throws -> [SessionID: UInt64] {
        try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, owner_generation FROM session")
            return Dictionary(uniqueKeysWithValues: rows.map {
                (SessionID(rawValue: $0["id"]), UInt64(max($0["owner_generation"] as Int64, 0)))
            })
        }
    }

    /// Every session another device owns, mapped to that device. A relaunch must not rebuild
    /// them, even when a controller's late save rewrote the "Moved to" columns of a superseded row.
    public func sessionsOwnedElsewhere() async throws -> [SessionID: String] {
        try await writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, COALESCE(owner_device_id, moved_to_device_id) AS owner
                    FROM session
                    WHERE COALESCE(owner_device_id, moved_to_device_id, ?) != ?
                    """,
                arguments: [Self.localOwnerMarker, Self.localOwnerMarker])
            return Dictionary(uniqueKeysWithValues: rows.map {
                (SessionID(rawValue: $0["id"]), $0["owner"] as String)
            })
        }
    }

    /// `owner_device_id` for "this host, by a fence claim". It overrides a stale "Moved to" column
    /// when this host takes back a session it once moved away.
    static let localOwnerMarker = ""

    /// A row's stamp. An explicit owner is a fence claim (the local marker is this host). Without
    /// one, a "Moved to" tombstone belongs to the Mac it moved to (tombstoning clears the explicit
    /// owner), and any other row is this host's.
    static func storedOwnership(
        id: SessionID, localDeviceID: String, in db: Database
    ) throws -> SessionOwnership? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT owner_device_id, owner_generation, moved_to_device_id
                FROM session WHERE id = ?
                """,
            arguments: [id.rawValue])
        else { return nil }
        let owner: String? = row["owner_device_id"]
        let movedTo: String? = row["moved_to_device_id"]
        let generation: Int64 = row["owner_generation"]
        let resolved = owner ?? movedTo ?? localOwnerMarker
        return SessionOwnership(
            ownerDeviceID: resolved == localOwnerMarker ? localDeviceID : resolved,
            generation: UInt64(max(generation, 0)))
    }

    public func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE session
                    SET archived = 1, archived_at = ?, moved_to_device_id = ?, moved_at = ?,
                        updated_at = ?, owner_device_id = NULL
                    WHERE id = ?
                    """,
                arguments: [
                    request.tombstonedAt,
                    request.destinationDeviceID,
                    request.tombstonedAt,
                    request.tombstonedAt,
                    request.sessionID.rawValue,
                ])
            try db.execute(
                sql: "UPDATE session_transfer SET state = ?, updated_at = ? WHERE transfer_id = ?",
                arguments: [
                    SessionTransferState.tombstoned.rawValue,
                    request.tombstonedAt,
                    request.transferID,
                ])
        }
    }

    public func activateTransferredSession(_ session: Session, transferID: String) async throws {
        try await writer.write { db in
            try Self.writeArrivedSession(session, in: db)
            try db.execute(
                sql: "UPDATE session_transfer SET state = ?, updated_at = ? WHERE transfer_id = ?",
                arguments: [SessionTransferState.activated.rawValue, session.updatedAt, transferID])
        }
    }

    public func activateDestination(_ activation: TransferDestinationActivation) async throws {
        let session = Self.session(from: activation)
        try await writer.write { db in
            try Self.writeArrivedSession(
                session, carriedGeneration: activation.manifest.record.ownerGeneration, in: db)
            try db.execute(
                sql: "UPDATE session_transfer SET state = ?, updated_at = ? WHERE transfer_id = ?",
                arguments: [
                    SessionTransferState.activated.rawValue,
                    activation.activatedAt,
                    activation.manifest.transferID,
                ])
        }
    }

    /// Persist a session a transfer just activated here. A row that already exists is kept as it
    /// is — a re-delivered commit — unless it is this Mac's own "Moved to" tombstone: then the
    /// session is coming back to a Mac it once left, the tombstone is the stale half of that round
    /// trip, and the arriving record replaces it. Keeping it would land the session archived and
    /// still "moved", while the source tombstones its copy too — gone from both Macs.
    ///
    /// `carriedGeneration` is the source's fence generation. The arrival takes one above it (and
    /// never below what this row already held), so every stamp the source published is outranked.
    /// A re-delivered commit was already raised by its first delivery.
    static func writeArrivedSession(
        _ session: Session, carriedGeneration: UInt64? = nil, in db: Database
    ) throws {
        if let existing = try SessionRow.fetchOne(db, key: session.id.rawValue) {
            guard existing.moved_to_device_id != nil else { return }
            try SessionRow(session).update(db)
            // Back on this Mac: drop any owner a fence claim recorded while it was away, so the
            // row is this host's again. The generation is kept, so it never moves backwards.
            try db.execute(
                sql: "UPDATE session SET owner_device_id = NULL WHERE id = ?",
                arguments: [session.id.rawValue])
        } else {
            try SessionRow(session).insert(db)
        }
        if let carriedGeneration {
            try db.execute(
                sql: "UPDATE session SET owner_generation = MAX(owner_generation, ?) WHERE id = ?",
                arguments: [Int64(carriedGeneration) + 1, session.id.rawValue])
        }
        try writeHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: session.id.rawValue,
                originDeviceID: session.hydrangeaOriginDeviceID),
            in: db)
    }

    static func session(from activation: TransferDestinationActivation) -> Session {
        let manifest = activation.manifest
        return Session(
            id: manifest.record.sessionID,
            projectID: manifest.project.projectID,
            backend: manifest.record.backend,
            backendSessionID: manifest.effectiveBackendSessionID,
            title: manifest.record.title,
            status: activation.status == .awaitingInput ? .awaitingInput : .idle,
            worktreePath: manifest.worktree.path.path,
            branch: manifest.worktree.branch,
            // No base: the session shares a worktree another session owns (one lane per
            // worktree, a resuscitated worker), and gets no worktree handle that could remove it.
            baseSHA: manifest.worktree.baseSHA.isEmpty ? nil : manifest.worktree.baseSHA,
            model: manifest.record.model,
            effort: manifest.record.effort,
            lastSeq: manifest.record.lastSeq,
            revertEpoch: manifest.revertEpoch,
            transcriptPath: manifest.transcriptURL.path,
            nativeTranscriptPath: manifest.nativeTranscriptPath,
            arrivedFromDeviceID: manifest.sourceDeviceID,
            arrivedAt: activation.activatedAt,
            arrivedByResuscitation: ResuscitationProvenance.isResuscitation(
                transferID: manifest.transferID),
            hydrangeaOriginDeviceID: manifest.record.hydrangeaOriginDeviceID,
            createdAt: manifest.record.createdAt,
            updatedAt: activation.activatedAt)
    }

    // MARK: - Hydrangea project materialization (slice 3)

    private enum ProjectKeySecurityStateError: Error, CustomStringConvertible {
        case invalidSingleton(rowCount: Int)
        case invalidPendingValue(Int64)
        case invalidStoreAuthorityID(String)
        case invalidStoreAuthorityRoot(String)
        case invalidStoreAuthorityEpoch(Int64)
        case invalidStoreAuthorityState(String)
        case multipleActiveStoreAuthorities(Int)
        case storeAuthorityConflict(String)
        case writeDidNotCommit(expected: Bool, actual: Bool)
        case storeAuthorityWriteDidNotCommit(String)

        var description: String {
            switch self {
            case .invalidSingleton(let rowCount):
                return "project-key security state must contain exactly one singleton row; found \(rowCount)"
            case .invalidPendingValue(let value):
                return "project-key security state has invalid cleanup value \(value)"
            case .invalidStoreAuthorityID(let value):
                return "project-key security state has invalid store-authority identifier \(value)"
            case .invalidStoreAuthorityRoot(let value):
                return "project-key store authority has invalid canonical root \(value)"
            case .invalidStoreAuthorityEpoch(let value):
                return "project-key store authority has invalid epoch \(value)"
            case .invalidStoreAuthorityState(let value):
                return "project-key store authority has invalid state \(value)"
            case .multipleActiveStoreAuthorities(let count):
                return "project-key store authority has \(count) active roots"
            case .storeAuthorityConflict(let detail):
                return "project-key store-authority conflict: \(detail)"
            case .writeDidNotCommit(let expected, let actual):
                return "project-key cleanup obligation write did not commit (expected \(expected), read \(actual))"
            case .storeAuthorityWriteDidNotCommit(let detail):
                return "project-key store-authority write did not commit: \(detail)"
            }
        }
    }

    private static func readProjectKeyMaterialCleanupPending(_ db: Database) throws -> Bool {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT singleton, material_cleanup_pending
                FROM hydrangea_project_key_security_state
                ORDER BY singleton
                """)
        guard rows.count == 1,
              (rows[0]["singleton"] as Int64) == 1
        else {
            throw ProjectKeySecurityStateError.invalidSingleton(rowCount: rows.count)
        }
        let value: Int64 = rows[0]["material_cleanup_pending"]
        guard value == 0 || value == 1 else {
            throw ProjectKeySecurityStateError.invalidPendingValue(value)
        }
        return value == 1
    }

    public func projectKeyMaterialCleanupPending() async throws -> Bool {
        try await writer.read(lane: .reserved) { db in
            try Self.readProjectKeyMaterialCleanupPending(db)
        }
    }

    public func setProjectKeyMaterialCleanupPending(_ pending: Bool) async throws {
        try await writer.write { db in
            if pending {
                // Setting the write-ahead obligation repairs a missing row: the secure answer is
                // still "cleanup required". Clearing never inserts, because manufacturing a
                // clean row would turn damaged security state into an admission-open answer.
                try db.execute(
                    sql: """
                        INSERT INTO hydrangea_project_key_security_state (
                          singleton, material_cleanup_pending
                        ) VALUES (1, 1)
                        ON CONFLICT(singleton) DO UPDATE SET material_cleanup_pending = 1
                        """)
            } else {
                try db.execute(
                    sql: """
                        UPDATE hydrangea_project_key_security_state
                        SET material_cleanup_pending = 0 WHERE singleton = 1
                        """)
            }
            let actual = try Self.readProjectKeyMaterialCleanupPending(db)
            guard actual == pending else {
                throw ProjectKeySecurityStateError.writeDidNotCommit(
                    expected: pending, actual: actual)
            }
        }
    }

    private static func readPendingProjectKeyCredentialTombstone(
        _ db: Database
    ) throws -> CredentialTombstone? {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT singleton, kind, deleted_at, origin_device_id
                FROM hydrangea_project_key_tombstone_retry
                ORDER BY singleton
                """)
        guard !rows.isEmpty else { return nil }
        guard rows.count == 1 else {
            throw ProjectKeyTombstoneRetryPersistenceError.malformedState
        }
        let row = rows[0]
        let singleton: Int64? = row["singleton"]
        let rawKind: String? = row["kind"]
        let deletedAt: Double? = row["deleted_at"]
        let originDeviceID: String? = row["origin_device_id"]
        guard singleton == 1, let rawKind, let deletedAt, deletedAt.isFinite,
              let originDeviceID
        else {
            throw ProjectKeyTombstoneRetryPersistenceError.malformedState
        }
        guard rawKind == CredentialKind.hydrangeaProjectKeyBundle.rawValue else {
            throw ProjectKeyTombstoneRetryPersistenceError.unexpectedKind(rawKind)
        }
        return CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: Date(timeIntervalSinceReferenceDate: deletedAt),
            originDeviceID: originDeviceID)
    }

    public func pendingProjectKeyCredentialTombstone() async throws
        -> CredentialTombstone?
    {
        try await writer.read(lane: .reserved) { db in
            try Self.readPendingProjectKeyCredentialTombstone(db)
        }
    }

    public func setPendingProjectKeyCredentialTombstone(
        _ tombstone: CredentialTombstone?
    ) async throws {
        try await writer.write { db in
            let existing = try Self.readPendingProjectKeyCredentialTombstone(db)
            let expected: CredentialTombstone?
            if let tombstone {
                guard tombstone.kind == .hydrangeaProjectKeyBundle else {
                    throw ProjectKeyTombstoneRetryPersistenceError.unexpectedKind(
                        tombstone.kind.rawValue)
                }
                guard tombstone.deletedAt.timeIntervalSinceReferenceDate.isFinite else {
                    throw ProjectKeyTombstoneRetryPersistenceError.malformedState
                }
                expected = CredentialTombstone.merged(existing, tombstone)
                guard let expected else {
                    throw ProjectKeyTombstoneRetryPersistenceError.malformedState
                }
                try db.execute(
                    sql: """
                        INSERT INTO hydrangea_project_key_tombstone_retry (
                          singleton, kind, deleted_at, origin_device_id
                        ) VALUES (1, ?, ?, ?)
                        ON CONFLICT(singleton) DO UPDATE SET
                          kind = excluded.kind,
                          deleted_at = excluded.deleted_at,
                          origin_device_id = excluded.origin_device_id
                        """,
                    arguments: [
                        expected.kind.rawValue,
                        expected.deletedAt.timeIntervalSinceReferenceDate,
                        expected.originDeviceID,
                    ])
            } else {
                expected = nil
                try db.execute(sql: "DELETE FROM hydrangea_project_key_tombstone_retry")
            }
            guard try Self.readPendingProjectKeyCredentialTombstone(db) == expected else {
                throw ProjectKeyTombstoneRetryPersistenceError.verificationFailed
            }
        }
    }

    private static func readLegacyProjectKeyStoreAuthorityID(_ db: Database) throws -> UUID? {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT singleton, store_authority_id
                FROM hydrangea_project_key_security_state
                ORDER BY singleton
                """)
        guard rows.count == 1,
              (rows[0]["singleton"] as Int64) == 1
        else {
            throw ProjectKeySecurityStateError.invalidSingleton(rowCount: rows.count)
        }
        guard let raw: String = rows[0]["store_authority_id"] else { return nil }
        guard raw == raw.lowercased(), let identifier = UUID(uuidString: raw),
              raw == identifier.uuidString.lowercased()
        else { throw ProjectKeySecurityStateError.invalidStoreAuthorityID(raw) }
        return identifier
    }

    private static func readProjectKeyStoreAuthorityBindings(
        _ db: Database
    ) throws -> [ProjectKeyStoreAuthorityBinding] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT canonical_root, authority_id, epoch, state
                FROM hydrangea_project_key_store_authority
                ORDER BY canonical_root
                """)
        var result: [ProjectKeyStoreAuthorityBinding] = []
        result.reserveCapacity(rows.count)
        for row in rows {
            let canonicalRoot: String = row["canonical_root"]
            guard !canonicalRoot.isEmpty else {
                throw ProjectKeySecurityStateError.invalidStoreAuthorityRoot(canonicalRoot)
            }
            let rawIdentifier: String = row["authority_id"]
            guard rawIdentifier == rawIdentifier.lowercased(),
                  let identifier = UUID(uuidString: rawIdentifier),
                  rawIdentifier == identifier.uuidString.lowercased()
            else {
                throw ProjectKeySecurityStateError.invalidStoreAuthorityID(rawIdentifier)
            }
            let rawEpoch: Int64 = row["epoch"]
            guard rawEpoch >= 0 else {
                throw ProjectKeySecurityStateError.invalidStoreAuthorityEpoch(rawEpoch)
            }
            let rawState: String = row["state"]
            guard let state = ProjectKeyStoreAuthorityBinding.State(rawValue: rawState) else {
                throw ProjectKeySecurityStateError.invalidStoreAuthorityState(rawState)
            }
            result.append(ProjectKeyStoreAuthorityBinding(
                canonicalRoot: canonicalRoot, authorityID: identifier,
                epoch: UInt64(rawEpoch), state: state))
        }
        let activeCount = result.count { $0.state == .active }
        guard activeCount <= 1 else {
            throw ProjectKeySecurityStateError.multipleActiveStoreAuthorities(activeCount)
        }
        return result
    }

    private static func writeProjectKeyStoreAuthorityBinding(
        _ binding: ProjectKeyStoreAuthorityBinding, in db: Database
    ) throws {
        guard binding.epoch <= UInt64(Int64.max) else {
            throw ProjectKeySecurityStateError.storeAuthorityConflict("epoch overflow")
        }
        try db.execute(
            sql: """
                INSERT INTO hydrangea_project_key_store_authority (
                  canonical_root, authority_id, epoch, state
                ) VALUES (?, ?, ?, ?)
                ON CONFLICT(canonical_root) DO UPDATE SET
                  authority_id = excluded.authority_id,
                  epoch = excluded.epoch,
                  state = excluded.state
                """,
            arguments: [
                binding.canonicalRoot, binding.authorityID.uuidString.lowercased(),
                Int64(binding.epoch), binding.state.rawValue,
            ])
    }

    public func projectKeyStoreAuthorityBindings() async throws
        -> [ProjectKeyStoreAuthorityBinding]
    {
        try await writer.read { db in
            try Self.readProjectKeyStoreAuthorityBindings(db)
        }
    }

    public func initializeProjectKeyStoreAuthority(
        canonicalRoot: String, authorityID: UUID
    ) async throws -> ProjectKeyStoreAuthorityBinding {
        try await writer.write { db in
            guard !canonicalRoot.isEmpty else {
                throw ProjectKeySecurityStateError.invalidStoreAuthorityRoot(canonicalRoot)
            }
            let existing = try Self.readProjectKeyStoreAuthorityBindings(db)
            if existing.isEmpty {
                if let legacy = try Self.readLegacyProjectKeyStoreAuthorityID(db),
                   legacy != authorityID
                {
                    throw ProjectKeySecurityStateError.storeAuthorityConflict(
                        "the v50 authority does not match this root")
                }
                let binding = ProjectKeyStoreAuthorityBinding(
                    canonicalRoot: canonicalRoot, authorityID: authorityID,
                    epoch: 0, state: .active)
                try Self.writeProjectKeyStoreAuthorityBinding(binding, in: db)
                let readBack = try Self.readProjectKeyStoreAuthorityBindings(db)
                guard readBack == [binding] else {
                    throw ProjectKeySecurityStateError.storeAuthorityWriteDidNotCommit(
                        "fresh binding did not read back exactly")
                }
                return binding
            }
            guard let binding = existing.first(where: { $0.canonicalRoot == canonicalRoot }),
                  binding.authorityID == authorityID, binding.state == .active
            else {
                throw ProjectKeySecurityStateError.storeAuthorityConflict(
                    "an initialized mirror does not actively bind this root and identifier")
            }
            return binding
        }
    }

    public func reactivateProjectKeyStoreAuthorityAfterVerifiedPurge(
        canonicalRoot: String, authorityID: UUID
    ) async throws -> ProjectKeyStoreAuthorityBinding {
        try await writer.write { db in
            var existing = try Self.readProjectKeyStoreAuthorityBindings(db)
            if let sameRoot = existing.first(where: { $0.canonicalRoot == canonicalRoot }),
               sameRoot.authorityID != authorityID
            {
                throw ProjectKeySecurityStateError.storeAuthorityConflict(
                    "the retired root's authority identifier changed")
            }
            for binding in existing where binding.state == .active {
                try Self.writeProjectKeyStoreAuthorityBinding(
                    ProjectKeyStoreAuthorityBinding(
                        canonicalRoot: binding.canonicalRoot,
                        authorityID: binding.authorityID,
                        epoch: binding.epoch, state: .retired),
                    in: db)
            }
            let prior = existing.first { $0.canonicalRoot == canonicalRoot }
            guard prior?.epoch != UInt64(Int64.max) else {
                throw ProjectKeySecurityStateError.storeAuthorityConflict("epoch overflow")
            }
            let activated = ProjectKeyStoreAuthorityBinding(
                canonicalRoot: canonicalRoot, authorityID: authorityID,
                epoch: prior.map { $0.epoch + 1 } ?? 0, state: .active)
            try Self.writeProjectKeyStoreAuthorityBinding(activated, in: db)
            existing = try Self.readProjectKeyStoreAuthorityBindings(db)
            guard existing.first(where: { $0.canonicalRoot == canonicalRoot }) == activated,
                  existing.filter({ $0.state == .active }) == [activated]
            else {
                throw ProjectKeySecurityStateError.storeAuthorityWriteDidNotCommit(
                    "reactivated binding did not read back exactly")
            }
            return activated
        }
    }

    public func relocateProjectKeyStoreAuthority(
        sourceCanonicalRoot: String, sourceAuthorityID: UUID,
        destinationCanonicalRoot: String, destinationAuthorityID: UUID
    ) async throws -> ProjectKeyStoreAuthorityRelocation {
        try await writer.write { db in
            guard sourceCanonicalRoot != destinationCanonicalRoot,
                  sourceAuthorityID != destinationAuthorityID
            else {
                throw ProjectKeySecurityStateError.storeAuthorityConflict(
                    "relocation requires distinct roots and a fresh destination authority")
            }
            let existing = try Self.readProjectKeyStoreAuthorityBindings(db)
            guard let source = existing.first(where: {
                $0.canonicalRoot == sourceCanonicalRoot
            }), source.authorityID == sourceAuthorityID, source.state == .active else {
                throw ProjectKeySecurityStateError.storeAuthorityConflict(
                    "relocation source is not the active bound root")
            }
            let destinationBefore = existing.first {
                $0.canonicalRoot == destinationCanonicalRoot
            }
            guard destinationBefore?.epoch != UInt64(Int64.max) else {
                throw ProjectKeySecurityStateError.storeAuthorityConflict("epoch overflow")
            }
            let sourceAfter = ProjectKeyStoreAuthorityBinding(
                canonicalRoot: source.canonicalRoot, authorityID: source.authorityID,
                epoch: source.epoch, state: .retired)
            let destinationAfter = ProjectKeyStoreAuthorityBinding(
                canonicalRoot: destinationCanonicalRoot, authorityID: destinationAuthorityID,
                epoch: destinationBefore.map { $0.epoch + 1 } ?? 0, state: .active)
            try Self.writeProjectKeyStoreAuthorityBinding(sourceAfter, in: db)
            try Self.writeProjectKeyStoreAuthorityBinding(destinationAfter, in: db)
            let transition = ProjectKeyStoreAuthorityRelocation(
                sourceBefore: source, destinationBefore: destinationBefore,
                sourceAfter: sourceAfter, destinationAfter: destinationAfter)
            let readBack = try Self.readProjectKeyStoreAuthorityBindings(db)
            guard readBack.first(where: { $0.canonicalRoot == sourceCanonicalRoot }) == sourceAfter,
                  readBack.first(where: {
                      $0.canonicalRoot == destinationCanonicalRoot
                  }) == destinationAfter,
                  readBack.filter({ $0.state == .active }) == [destinationAfter]
            else {
                throw ProjectKeySecurityStateError.storeAuthorityWriteDidNotCommit(
                    "relocation binding transition did not read back exactly")
            }
            return transition
        }
    }

    public func rollbackProjectKeyStoreAuthorityRelocation(
        _ relocation: ProjectKeyStoreAuthorityRelocation
    ) async throws {
        try await writer.write { db in
            let current = try Self.readProjectKeyStoreAuthorityBindings(db)
            guard current.first(where: {
                $0.canonicalRoot == relocation.sourceAfter.canonicalRoot
            }) == relocation.sourceAfter,
                  current.first(where: {
                      $0.canonicalRoot == relocation.destinationAfter.canonicalRoot
                  }) == relocation.destinationAfter
            else {
                throw ProjectKeySecurityStateError.storeAuthorityConflict(
                    "relocation changed before rollback")
            }
            try Self.writeProjectKeyStoreAuthorityBinding(relocation.sourceBefore, in: db)
            if let destinationBefore = relocation.destinationBefore {
                try Self.writeProjectKeyStoreAuthorityBinding(destinationBefore, in: db)
            } else {
                try db.execute(
                    sql: """
                        DELETE FROM hydrangea_project_key_store_authority
                        WHERE canonical_root = ?
                        """,
                    arguments: [relocation.destinationAfter.canonicalRoot])
            }
            let readBack = try Self.readProjectKeyStoreAuthorityBindings(db)
            guard readBack.first(where: {
                $0.canonicalRoot == relocation.sourceBefore.canonicalRoot
            }) == relocation.sourceBefore,
                  readBack.first(where: {
                      $0.canonicalRoot == relocation.destinationAfter.canonicalRoot
                  }) == relocation.destinationBefore
            else {
                throw ProjectKeySecurityStateError.storeAuthorityWriteDidNotCommit(
                    "relocation rollback did not read back exactly")
            }
        }
    }

    private enum MaterializationRowDecodeError: Error {
        case unknownPhase(String)
        case unknownAcquisition(String)
        case undecodablePin(String)
    }

    /// Insert-only project registration. Deliberately not `saveProject`: that one upserts, and a
    /// materialized registration that lost a race must leave the winner's name, root path,
    /// sandbox, and nvrsion settings exactly as they are.
    public func insertProjectIfAbsent(_ project: Project) async throws -> Bool {
        try await writer.write { db in
            let taken = try Int.fetchOne(
                db, sql: "SELECT 1 FROM project WHERE id = ?",
                arguments: [project.id.rawValue]) != nil
            if taken { return false }
            try ProjectRow(project).insert(db)
            return true
        }
    }

    public func hydrangeaAcquisition(
        sourceDeviceID: String, acquisitionRequestID: String
    ) async throws -> HydrangeaProjectAcquisitionRecord? {
        try await writer.read { db in
            try Self.fetchAcquisition(db, sourceDeviceID, acquisitionRequestID)
        }
    }

    public func unfinishedHydrangeaAcquisitions() async throws
        -> [HydrangeaProjectAcquisitionRecord]
    {
        try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM hydrangea_project_acquisition
                    WHERE phase NOT IN (?, ?) ORDER BY created_at
                    """,
                arguments: [
                    HydrangeaAcquisitionJournalPhase.registered.rawValue,
                    HydrangeaAcquisitionJournalPhase.failed.rawValue,
                ]
            ).map { try Self.decodeAcquisition($0) }
        }
    }

    public func reserveHydrangeaAcquisition(
        _ record: HydrangeaProjectAcquisitionRecord
    ) async throws -> HydrangeaProjectAcquisitionRecord {
        try await writer.write { db in
            if let existing = try Self.fetchAcquisition(
                db, record.sourceDeviceID, record.acquisitionRequestID)
            {
                guard existing.payloadDigest == record.payloadDigest else {
                    throw HydrangeaDurableRequestError.digestConflict(
                        key: "\(record.sourceDeviceID)/\(record.acquisitionRequestID)",
                        stored: existing.payloadDigest, offered: record.payloadDigest)
                }
                return existing
            }
            try db.execute(
                sql: """
                    INSERT INTO hydrangea_project_acquisition (
                      source_device_id, acquisition_request_id, payload_digest, phase,
                      staging_path, adopted_existing_project, final_path, local_project_id,
                      origin_project_id, source_project_uuid, pin_json, terminal_acquisition,
                      terminal_error, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    record.sourceDeviceID, record.acquisitionRequestID, record.payloadDigest,
                    record.phase.rawValue, record.stagingPath, record.adoptedExistingProject,
                    record.finalPath,
                    record.localProjectID?.rawValue, record.originProjectID.rawValue,
                    record.sourceProjectUUID.uuidString, try Self.encodePin(record.pin),
                    record.terminalAcquisition?.rawValue, record.terminalError,
                    record.createdAt, record.updatedAt,
                ])
            return record
        }
    }

    public func advanceHydrangeaAcquisition(
        sourceDeviceID: String, acquisitionRequestID: String,
        to phase: HydrangeaAcquisitionJournalPhase, stagingPath: String?, finalPath: String?,
        localProjectID: ProjectID?, at: Date
    ) async throws -> HydrangeaProjectAcquisitionRecord {
        try await writer.write { db in
            guard
                let existing = try Self.fetchAcquisition(
                    db, sourceDeviceID, acquisitionRequestID)
            else {
                throw HydrangeaDurableRequestError.unknownAcquisition(
                    sourceDeviceID: sourceDeviceID, acquisitionRequestID: acquisitionRequestID)
            }
            if existing.phase == phase, stagingPath == nil, finalPath == nil,
                localProjectID == nil
            {
                return existing  // idempotent re-advance
            }
            guard existing.phase.canAdvance(to: phase) else {
                throw HydrangeaDurableRequestError.nonMonotonicPhase(
                    from: existing.phase, to: phase)
            }
            // Coalesced, never cleared: a later phase must not erase the staging directory or
            // final path an earlier one reserved, or recovery loses the only path it may delete.
            try db.execute(
                sql: """
                    UPDATE hydrangea_project_acquisition
                    SET phase = ?, staging_path = ?, final_path = ?, local_project_id = ?,
                        updated_at = ?
                    WHERE source_device_id = ? AND acquisition_request_id = ?
                    """,
                arguments: [
                    phase.rawValue, stagingPath ?? existing.stagingPath,
                    finalPath ?? existing.finalPath,
                    (localProjectID ?? existing.localProjectID)?.rawValue, at,
                    sourceDeviceID, acquisitionRequestID,
                ])
            return try Self.requireAcquisition(db, sourceDeviceID, acquisitionRequestID)
        }
    }

    public func finishHydrangeaAcquisition(
        sourceDeviceID: String, acquisitionRequestID: String,
        acquisition: HydrangeaProjectAcquisition?, localProjectID: ProjectID?,
        finalPath: String?, terminalError: String?, at: Date
    ) async throws -> HydrangeaProjectAcquisitionRecord {
        try await writer.write { db in
            guard
                let existing = try Self.fetchAcquisition(
                    db, sourceDeviceID, acquisitionRequestID)
            else {
                throw HydrangeaDurableRequestError.unknownAcquisition(
                    sourceDeviceID: sourceDeviceID, acquisitionRequestID: acquisitionRequestID)
            }
            // A terminal row is the answer, not a starting point: a second finish reads back what
            // the first one decided rather than relabelling it.
            if existing.phase.isTerminal { return existing }
            let phase: HydrangeaAcquisitionJournalPhase =
                acquisition != nil ? .registered : .failed
            try db.execute(
                sql: """
                    UPDATE hydrangea_project_acquisition
                    SET phase = ?, terminal_acquisition = ?, terminal_error = ?,
                        local_project_id = ?, final_path = ?, updated_at = ?
                    WHERE source_device_id = ? AND acquisition_request_id = ?
                    """,
                arguments: [
                    phase.rawValue, acquisition?.rawValue, terminalError,
                    (localProjectID ?? existing.localProjectID)?.rawValue,
                    finalPath ?? existing.finalPath, at,
                    sourceDeviceID, acquisitionRequestID,
                ])
            return try Self.requireAcquisition(db, sourceDeviceID, acquisitionRequestID)
        }
    }

    /// Project insert, binding, applied marker, and the journal's `registered` transition in one
    /// transaction. A destination that is registered but unprovable — or provable but
    /// unregistered — has no honest way back, so none of the four may land without the others.
    public func registerMaterializedProject(
        _ registration: HydrangeaMaterializedRegistration
    ) async throws -> HydrangeaMaterializedRegistrationOutcome {
        try await writer.write { db in
            let existing = try Self.requireAcquisition(
                db, registration.sourceDeviceID, registration.acquisitionRequestID)
            if existing.phase.isTerminal {
                // Already settled — by an earlier delivery of this same request, or by a concurrent
                // one that got there first. Commit nothing and say so: the caller's answer is the
                // stored result, and the directory it promoted is an orphan rather than a loss.
                return HydrangeaMaterializedRegistrationOutcome(
                    insertedProject: false, record: existing, disposition: .journalTerminal)
            }
            var inserted = false
            if let project = registration.project {
                let taken = try Int.fetchOne(
                    db, sql: "SELECT 1 FROM project WHERE id = ?",
                    arguments: [project.id.rawValue]) != nil
                if taken {
                    // Lost the race. Commit nothing: the caller must reread that row and accept
                    // it only on an exact strict-identity match, then register into it. Reported
                    // distinctly from the terminal-journal exit above, because only here does
                    // another *live* row now own this project ID.
                    return HydrangeaMaterializedRegistrationOutcome(
                        insertedProject: false, record: existing,
                        disposition: .projectIDTaken)
                }
                try ProjectRow(project).insert(db)
                inserted = true
            }
            try Self.upsertBinding(db, registration.binding)
            try Self.upsertAppliedPin(db, registration.appliedPin)
            try db.execute(
                sql: """
                    UPDATE hydrangea_project_acquisition
                    SET phase = ?, terminal_acquisition = ?, local_project_id = ?,
                        final_path = ?, updated_at = ?
                    WHERE source_device_id = ? AND acquisition_request_id = ?
                    """,
                arguments: [
                    HydrangeaAcquisitionJournalPhase.registered.rawValue,
                    registration.acquisition.rawValue,
                    registration.binding.localProjectID.rawValue, registration.finalPath,
                    registration.at, registration.sourceDeviceID,
                    registration.acquisitionRequestID,
                ])
            let record = try Self.requireAcquisition(
                db, registration.sourceDeviceID, registration.acquisitionRequestID)
            return HydrangeaMaterializedRegistrationOutcome(
                insertedProject: inserted, record: record, disposition: .registered)
        }
    }

    public func hydrangeaStartReceipt(
        sourceDeviceID: String, dispatchIntentID: String
    ) async throws -> HydrangeaDispatchStartReceipt? {
        try await writer.read { db in
            try Self.fetchReceipt(db, sourceDeviceID, dispatchIntentID)
        }
    }

    public func reserveHydrangeaStartReceipt(
        _ receipt: HydrangeaDispatchStartReceipt
    ) async throws -> HydrangeaDispatchStartReceipt {
        try await writer.write { db in
            if let existing = try Self.fetchReceipt(
                db, receipt.sourceDeviceID, receipt.dispatchIntentID)
            {
                guard existing.payloadDigest == receipt.payloadDigest else {
                    throw HydrangeaDurableRequestError.digestConflict(
                        key: "\(receipt.sourceDeviceID)/\(receipt.dispatchIntentID)",
                        stored: existing.payloadDigest, offered: receipt.payloadDigest)
                }
                return existing
            }
            try db.execute(
                sql: """
                    INSERT INTO hydrangea_dispatch_start_receipt (
                      source_device_id, dispatch_intent_id, payload_digest, session_id,
                      terminal_error, refusal_class, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    receipt.sourceDeviceID, receipt.dispatchIntentID, receipt.payloadDigest,
                    receipt.sessionID?.rawValue, receipt.terminalError,
                    receipt.refusalClass?.rawValue, receipt.createdAt,
                    receipt.updatedAt,
                ])
            return receipt
        }
    }

    public func finishHydrangeaStartReceipt(
        sourceDeviceID: String, dispatchIntentID: String,
        sessionID: SessionID?, terminalError: String?,
        refusalClass: HydrangeaStartRefusalClass?, at: Date
    ) async throws -> HydrangeaDispatchStartReceipt {
        try await writer.write { db in
            guard let existing = try Self.fetchReceipt(db, sourceDeviceID, dispatchIntentID) else {
                throw HydrangeaDurableRequestError.unknownStartReceipt(
                    sourceDeviceID: sourceDeviceID, dispatchIntentID: dispatchIntentID)
            }
            // Only a terminal row is frozen. A transiently refused one is a record of an attempt,
            // and the re-attempt it invites writes its own outcome over it — a session, or the
            // next refusal, whichever this host can honestly give now.
            if existing.isTerminal { return existing }
            try db.execute(
                sql: """
                    UPDATE hydrangea_dispatch_start_receipt
                    SET session_id = ?, terminal_error = ?, refusal_class = ?, updated_at = ?
                    WHERE source_device_id = ? AND dispatch_intent_id = ?
                    """,
                arguments: [
                    sessionID?.rawValue, terminalError, refusalClass?.rawValue, at,
                    sourceDeviceID, dispatchIntentID,
                ])
            guard let updated = try Self.fetchReceipt(db, sourceDeviceID, dispatchIntentID) else {
                throw HydrangeaDurableRequestError.unknownStartReceipt(
                    sourceDeviceID: sourceDeviceID, dispatchIntentID: dispatchIntentID)
            }
            return updated
        }
    }

    public func hydrangeaNamespaceBindings() async throws
        -> [HydrangeaMaterializedNamespaceBinding]
    {
        try await writer.read(lane: .reserved) { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM hydrangea_materialized_namespace_binding
                    ORDER BY created_at
                    """
            ).compactMap { row -> HydrangeaMaterializedNamespaceBinding? in
                guard let uuid = UUID(uuidString: row["source_project_uuid"]) else { return nil }
                return HydrangeaMaterializedNamespaceBinding(
                    localProjectID: ProjectID(rawValue: row["local_project_id"]),
                    sourceProjectUUID: uuid,
                    sourceDeviceID: row["source_device_id"],
                    createdAt: row["created_at"])
            }
        }
    }

    public func upsertHydrangeaNamespaceBinding(
        _ binding: HydrangeaMaterializedNamespaceBinding
    ) async throws {
        try await writer.write { db in try Self.upsertBinding(db, binding) }
    }

    public func deleteHydrangeaNamespaceBinding(
        localProjectID: ProjectID, sourceProjectUUID: UUID, sourceDeviceID: String
    ) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    DELETE FROM hydrangea_materialized_namespace_binding
                    WHERE local_project_id = ? AND source_project_uuid = ?
                      AND source_device_id = ?
                    """,
                arguments: [
                    localProjectID.rawValue, sourceProjectUUID.uuidString, sourceDeviceID,
                ])
        }
    }

    public func hydrangeaAppliedProjectPins() async throws -> [HydrangeaAppliedProjectPinRecord] {
        try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM hydrangea_applied_project_pin ORDER BY verified_at"
            ).map { try Self.decodeAppliedPin($0) }
        }
    }

    public func upsertHydrangeaAppliedProjectPin(
        _ record: HydrangeaAppliedProjectPinRecord
    ) async throws {
        try await writer.write { db in try Self.upsertAppliedPin(db, record) }
    }

    public func deleteHydrangeaAppliedProjectPin(
        localProjectID: ProjectID, sourceProjectUUID: UUID, sourceDeviceID: String,
        historyManifestID: String, rootCheckoutManifestID: String
    ) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    DELETE FROM hydrangea_applied_project_pin
                    WHERE local_project_id = ? AND source_project_uuid = ?
                      AND source_device_id = ? AND history_manifest_id = ?
                      AND root_manifest_id = ?
                    """,
                arguments: [
                    localProjectID.rawValue, sourceProjectUUID.uuidString, sourceDeviceID,
                    historyManifestID, rootCheckoutManifestID,
                ])
        }
    }

    // MARK: Materialization row plumbing

    private static func encodePin(_ pin: HydrangeaMaterializationPin) throws -> String {
        String(decoding: try JSONEncoder().encode(pin), as: UTF8.self)
    }

    private static func decodePin(_ json: String) throws -> HydrangeaMaterializationPin {
        guard
            let pin = try? JSONDecoder().decode(
                HydrangeaMaterializationPin.self, from: Data(json.utf8))
        else { throw MaterializationRowDecodeError.undecodablePin(json) }
        return pin
    }

    private static func fetchAcquisition(
        _ db: Database, _ sourceDeviceID: String, _ acquisitionRequestID: String
    ) throws -> HydrangeaProjectAcquisitionRecord? {
        guard
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT * FROM hydrangea_project_acquisition
                    WHERE source_device_id = ? AND acquisition_request_id = ?
                    """,
                arguments: [sourceDeviceID, acquisitionRequestID])
        else { return nil }
        return try decodeAcquisition(row)
    }

    private static func requireAcquisition(
        _ db: Database, _ sourceDeviceID: String, _ acquisitionRequestID: String
    ) throws -> HydrangeaProjectAcquisitionRecord {
        guard let record = try fetchAcquisition(db, sourceDeviceID, acquisitionRequestID) else {
            throw HydrangeaDurableRequestError.unknownAcquisition(
                sourceDeviceID: sourceDeviceID, acquisitionRequestID: acquisitionRequestID)
        }
        return record
    }

    private static func decodeAcquisition(
        _ row: Row
    ) throws -> HydrangeaProjectAcquisitionRecord {
        let rawPhase: String = row["phase"]
        guard let phase = HydrangeaAcquisitionJournalPhase(rawValue: rawPhase) else {
            throw MaterializationRowDecodeError.unknownPhase(rawPhase)
        }
        var acquisition: HydrangeaProjectAcquisition?
        if let rawAcquisition: String = row["terminal_acquisition"] {
            guard let decoded = HydrangeaProjectAcquisition(rawValue: rawAcquisition) else {
                throw MaterializationRowDecodeError.unknownAcquisition(rawAcquisition)
            }
            acquisition = decoded
        }
        let rawUUID: String = row["source_project_uuid"]
        guard let uuid = UUID(uuidString: rawUUID) else {
            throw MaterializationRowDecodeError.undecodablePin(rawUUID)
        }
        let localID: String? = row["local_project_id"]
        let adoptedExisting: Bool? = row["adopted_existing_project"]
        return HydrangeaProjectAcquisitionRecord(
            sourceDeviceID: row["source_device_id"],
            acquisitionRequestID: row["acquisition_request_id"],
            payloadDigest: row["payload_digest"],
            phase: phase,
            stagingPath: row["staging_path"],
            adoptedExistingProject: adoptedExisting ?? false,
            finalPath: row["final_path"],
            localProjectID: localID.map { ProjectID(rawValue: $0) },
            originProjectID: ProjectID(rawValue: row["origin_project_id"]),
            sourceProjectUUID: uuid,
            pin: try decodePin(row["pin_json"]),
            terminalAcquisition: acquisition,
            terminalError: row["terminal_error"],
            createdAt: row["created_at"],
            updatedAt: row["updated_at"])
    }

    private static func fetchReceipt(
        _ db: Database, _ sourceDeviceID: String, _ dispatchIntentID: String
    ) throws -> HydrangeaDispatchStartReceipt? {
        guard
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT * FROM hydrangea_dispatch_start_receipt
                    WHERE source_device_id = ? AND dispatch_intent_id = ?
                    """,
                arguments: [sourceDeviceID, dispatchIntentID])
        else { return nil }
        let sessionID: String? = row["session_id"]
        // An unrecognized or absent class reads as terminal, never as "retry me".
        let refusal: String? = row["refusal_class"]
        return HydrangeaDispatchStartReceipt(
            sourceDeviceID: row["source_device_id"],
            dispatchIntentID: row["dispatch_intent_id"],
            payloadDigest: row["payload_digest"],
            sessionID: sessionID.map { SessionID(rawValue: $0) },
            terminalError: row["terminal_error"],
            refusalClass: refusal.flatMap { HydrangeaStartRefusalClass(rawValue: $0) },
            createdAt: row["created_at"],
            updatedAt: row["updated_at"])
    }

    private static func upsertBinding(
        _ db: Database, _ binding: HydrangeaMaterializedNamespaceBinding
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO hydrangea_materialized_namespace_binding (
                  local_project_id, source_project_uuid, source_device_id, created_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT (local_project_id, source_project_uuid, source_device_id)
                DO UPDATE SET created_at = excluded.created_at
                """,
            arguments: [
                binding.localProjectID.rawValue, binding.sourceProjectUUID.uuidString,
                binding.sourceDeviceID, binding.createdAt,
            ])
    }

    private static func upsertAppliedPin(
        _ db: Database, _ record: HydrangeaAppliedProjectPinRecord
    ) throws {
        let commits = String(
            decoding: try JSONEncoder().encode(record.promisedCommitSHAs), as: UTF8.self)
        let trees = String(
            decoding: try JSONEncoder().encode(record.promisedTreeSHAs), as: UTF8.self)
        try db.execute(
            sql: """
                INSERT INTO hydrangea_applied_project_pin (
                  local_project_id, source_project_uuid, source_device_id,
                  history_manifest_id, root_manifest_id, pin_json, common_git_dir,
                  promised_commits, promised_trees, verified_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (
                  local_project_id, source_project_uuid, source_device_id,
                  history_manifest_id, root_manifest_id)
                DO UPDATE SET pin_json = excluded.pin_json,
                              common_git_dir = excluded.common_git_dir,
                              promised_commits = excluded.promised_commits,
                              promised_trees = excluded.promised_trees,
                              verified_at = excluded.verified_at
                """,
            arguments: [
                record.localProjectID.rawValue, record.sourceProjectUUID.uuidString,
                record.sourceDeviceID, record.historyManifestID, record.rootCheckoutManifestID,
                try encodePin(record.pin), record.commonGitDirectory, commits, trees,
                record.verifiedAt,
            ])
    }

    private static func decodeAppliedPin(
        _ row: Row
    ) throws -> HydrangeaAppliedProjectPinRecord {
        let rawUUID: String = row["source_project_uuid"]
        guard let uuid = UUID(uuidString: rawUUID) else {
            throw MaterializationRowDecodeError.undecodablePin(rawUUID)
        }
        let commits: String = row["promised_commits"]
        let trees: String = row["promised_trees"]
        return HydrangeaAppliedProjectPinRecord(
            localProjectID: ProjectID(rawValue: row["local_project_id"]),
            sourceProjectUUID: uuid,
            sourceDeviceID: row["source_device_id"],
            historyManifestID: row["history_manifest_id"],
            rootCheckoutManifestID: row["root_manifest_id"],
            pin: try decodePin(row["pin_json"]),
            commonGitDirectory: row["common_git_dir"],
            promisedCommitSHAs: (try? JSONDecoder().decode(
                [String].self, from: Data(commits.utf8))) ?? [],
            promisedTreeSHAs: (try? JSONDecoder().decode(
                [String].self, from: Data(trees.utf8))) ?? [],
            verifiedAt: row["verified_at"])
    }
}

// MARK: - Row records (1:1 with columns; converted to/from domain types)

private enum TransferRowDecodeError: Error {
    case unknownDirection(String)
    case unknownState(String)
}

private struct TransferRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "session_transfer"
    var transfer_id: String
    var session_id: String
    var direction: String
    var peer_device_id: String
    var state: String
    var created_at: Date
    var updated_at: Date

    init(_ lock: SessionTransferLock) {
        transfer_id = lock.transferID
        session_id = lock.sessionID.rawValue
        direction = lock.direction.rawValue
        peer_device_id = lock.peerDeviceID
        state = lock.state.rawValue
        created_at = lock.createdAt
        updated_at = lock.updatedAt
    }

    func toLock() throws -> SessionTransferLock {
        guard let decodedDirection = TransferDirection(rawValue: direction) else {
            throw TransferRowDecodeError.unknownDirection(direction)
        }
        guard let decodedState = SessionTransferState(rawValue: state) else {
            throw TransferRowDecodeError.unknownState(state)
        }
        return SessionTransferLock(
            transferID: transfer_id,
            sessionID: SessionID(rawValue: session_id),
            direction: decodedDirection,
            peerDeviceID: peer_device_id,
            state: decodedState,
            createdAt: created_at,
            updatedAt: updated_at)
    }
}

private struct ProjectRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "project"
    var id: String
    var name: String
    var root_path: String
    var default_branch: String
    var auto_ship_branch: String?
    var suppress_push_pr_prompt: Bool
    var resuscitation_opt_out: Bool
    var default_backend: String?
    var worktree_base: String?
    var setup_script: String?
    var setup_policy: String
    var sandbox_config: String?
    var nvrsion_config: String?
    var obsidian_config: String?
    var mcp_config: String?
    var created_at: Date
    var archived_at: Date?

    init(_ p: Project) {
        id = p.id.rawValue
        name = p.name
        root_path = p.rootPath
        default_branch = p.defaultBranch.value
        auto_ship_branch = p.autoShipBranch?.value
        suppress_push_pr_prompt = p.suppressPushPRPrompt
        resuscitation_opt_out = p.resuscitationOptOut
        default_backend = p.defaultBackend?.rawValue
        worktree_base = p.worktreeBase
        setup_script = p.setupScript
        setup_policy = p.setupPolicy.rawValue
        sandbox_config = p.sandbox.flatMap { sandbox in
            (try? JSONEncoder().encode(sandbox)).map { String(decoding: $0, as: UTF8.self) }
        }
        nvrsion_config = p.nvrsion.flatMap { nvrsion in
            (try? JSONEncoder().encode(nvrsion)).map { String(decoding: $0, as: UTF8.self) }
        }
        obsidian_config = p.obsidian.flatMap { configuration in
            (try? JSONEncoder().encode(configuration)).map { String(decoding: $0, as: UTF8.self) }
        }
        mcp_config = p.mcp.flatMap { configuration in
            (try? JSONEncoder().encode(configuration)).map { String(decoding: $0, as: UTF8.self) }
        }
        created_at = p.createdAt
        archived_at = p.archivedAt
    }

    func toProject() -> Project {
        Project(
            id: ProjectID(rawValue: id),
            name: name,
            rootPath: root_path,
            defaultBranch: GitRef(default_branch),
            autoShipBranch: auto_ship_branch.map { GitRef($0) },
            suppressPushPRPrompt: suppress_push_pr_prompt,
            resuscitationOptOut: resuscitation_opt_out,
            defaultBackend: default_backend.flatMap(BackendID.init(rawValue:)),
            worktreeBase: worktree_base,
            setupScript: setup_script,
            setupPolicy: SetupPolicy(rawValue: setup_policy) ?? .block,
            sandbox: sandbox_config.flatMap { json in
                try? JSONDecoder().decode(ProjectSandbox.self, from: Data(json.utf8))
            },
            nvrsion: nvrsion_config.flatMap { json in
                try? JSONDecoder().decode(ProjectNvrsion.self, from: Data(json.utf8))
            },
            obsidian: obsidian_config.flatMap { json in
                try? JSONDecoder().decode(ProjectObsidianConfiguration.self, from: Data(json.utf8))
            },
            mcp: mcp_config.flatMap { json in
                try? JSONDecoder().decode(ProjectMCPConfiguration.self, from: Data(json.utf8))
            },
            createdAt: created_at,
            archivedAt: archived_at)
    }
}

private struct SessionRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "session"
    var id: String
    var project_id: String
    var backend: String
    var backend_session_id: String?
    var title: String
    var status: String
    var worktree_path: String?
    var branch: String?
    var base_sha: String?
    var parent_ref: String?
    var root_ref: String?
    var parent_session_id: String?
    var spawned_by_session_id: String?
    var root_spawned_by_session_id: String?
    var orchestra_sequence: String?
    var orchestra_batch: String?
    var orchestra_task: String?
    var model: String?
    var effort: String?
    var routed_purpose: String?
    var routed_level: Int?
    var routed_reason: String?
    var context_switch_muted: Bool
    var pending_handover: String?
    var last_seq: Int64
    var revert_epoch: Int64
    var transcript_path: String
    var native_transcript_path: String?
    var diff_files: Int?
    var diff_added: Int?
    var diff_removed: Int?
    var ahead: Int?
    var behind: Int?
    var auto: Bool
    var auto_ship: Bool
    var fast_mode: Bool
    var ship_branch: String?
    var favorite: Bool
    var archived: Bool
    var archived_at: Date?
    var moved_to_device_id: String?
    var moved_at: Date?
    var arrived_from_device_id: String?
    var arrived_at: Date?
    var arrived_by_resuscitation: Bool
    var covalence_origin_device_id: String?
    var unseen_completion: Bool
    var completion_acknowledged_at: Date?
    var last_event_was_autoship: Bool
    var auto_ship_failed: Bool
    var auto_ship_conflict: Bool
    var pull_request_url: String?
    var pull_request_number: Int?
    var pull_request_base: String?
    /// `PullRequestHandoff` as JSON (v44) — the PR this chat was opened *for*, as opposed to the
    /// three columns above, which record a PR this chat's own work opened.
    var pull_request_handoff: String?
    var summary: String?
    var keywords: String?
    var last_turn_disposition: String?
    var last_user_message_at: Date?
    var created_at: Date
    var updated_at: Date

    /// GRDB derives both INSERT columns and `DO UPDATE SET` from this container. Keeping the
    /// legacy origin column out makes the column-only methods above its structural sole writer.
    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["project_id"] = project_id
        container["backend"] = backend
        container["backend_session_id"] = backend_session_id
        container["title"] = title
        container["status"] = status
        container["worktree_path"] = worktree_path
        container["branch"] = branch
        container["base_sha"] = base_sha
        container["parent_ref"] = parent_ref
        container["root_ref"] = root_ref
        container["parent_session_id"] = parent_session_id
        container["spawned_by_session_id"] = spawned_by_session_id
        container["root_spawned_by_session_id"] = root_spawned_by_session_id
        container["orchestra_sequence"] = orchestra_sequence
        container["orchestra_batch"] = orchestra_batch
        container["orchestra_task"] = orchestra_task
        container["model"] = model
        container["effort"] = effort
        container["routed_purpose"] = routed_purpose
        container["routed_level"] = routed_level
        container["routed_reason"] = routed_reason
        container["context_switch_muted"] = context_switch_muted
        container["pending_handover"] = pending_handover
        container["last_seq"] = last_seq
        container["revert_epoch"] = revert_epoch
        container["transcript_path"] = transcript_path
        container["native_transcript_path"] = native_transcript_path
        container["diff_files"] = diff_files
        container["diff_added"] = diff_added
        container["diff_removed"] = diff_removed
        container["ahead"] = ahead
        container["behind"] = behind
        container["auto"] = auto
        container["auto_ship"] = auto_ship
        container["fast_mode"] = fast_mode
        container["ship_branch"] = ship_branch
        container["favorite"] = favorite
        container["archived"] = archived
        container["archived_at"] = archived_at
        container["moved_to_device_id"] = moved_to_device_id
        container["moved_at"] = moved_at
        container["arrived_from_device_id"] = arrived_from_device_id
        container["arrived_at"] = arrived_at
        container["arrived_by_resuscitation"] = arrived_by_resuscitation
        container["unseen_completion"] = unseen_completion
        container["completion_acknowledged_at"] = completion_acknowledged_at
        container["last_event_was_autoship"] = last_event_was_autoship
        container["auto_ship_failed"] = auto_ship_failed
        container["auto_ship_conflict"] = auto_ship_conflict
        container["pull_request_url"] = pull_request_url
        container["pull_request_number"] = pull_request_number
        container["pull_request_base"] = pull_request_base
        container["pull_request_handoff"] = pull_request_handoff
        container["summary"] = summary
        container["keywords"] = keywords
        container["last_turn_disposition"] = last_turn_disposition
        container["last_user_message_at"] = last_user_message_at
        container["created_at"] = created_at
        container["updated_at"] = updated_at
    }

    init(_ s: Session) {
        id = s.id.rawValue
        project_id = s.projectID.rawValue
        backend = s.backend.rawValue
        backend_session_id = s.backendSessionID
        title = s.title
        status = s.status.rawValue
        worktree_path = s.worktreePath
        branch = s.branch
        base_sha = s.baseSHA
        parent_ref = s.parentRef
        root_ref = s.rootRef
        parent_session_id = s.parentSessionID?.rawValue
        spawned_by_session_id = s.spawnedBySessionID?.rawValue
        root_spawned_by_session_id = s.rootSpawnedBySessionID?.rawValue
        orchestra_sequence = s.orchestraSequence.flatMap {
            (try? JSONEncoder().encode($0)).map { String(decoding: $0, as: UTF8.self) }
        }
        orchestra_batch = s.orchestraBatch.flatMap {
            (try? JSONEncoder().encode($0)).map { String(decoding: $0, as: UTF8.self) }
        }
        orchestra_task = s.orchestraTask
        model = s.model
        effort = s.effort
        routed_purpose = s.routedPurpose
        routed_level = s.routedLevel
        routed_reason = s.routedReason
        context_switch_muted = s.contextSwitchMuted
        pending_handover = s.pendingHandover
        last_seq = Int64(s.lastSeq)
        revert_epoch = Int64(s.revertEpoch)
        transcript_path = s.transcriptPath
        native_transcript_path = s.nativeTranscriptPath
        diff_files = s.diffStat?.filesChanged
        diff_added = s.diffStat?.added
        diff_removed = s.diffStat?.removed
        ahead = s.ahead
        behind = s.behind
        auto = s.auto
        auto_ship = s.autoShip
        fast_mode = s.fastMode
        ship_branch = s.shipBranch
        favorite = s.favorite
        archived = s.archived
        archived_at = s.archivedAt
        moved_to_device_id = s.movedToDeviceID
        moved_at = s.movedAt
        arrived_from_device_id = s.arrivedFromDeviceID
        arrived_at = s.arrivedAt
        arrived_by_resuscitation = s.arrivedByResuscitation
        covalence_origin_device_id = s.hydrangeaOriginDeviceID
        unseen_completion = s.unseenCompletion
        completion_acknowledged_at = s.completionAcknowledgedAt
        last_event_was_autoship = s.lastEventWasAutoship
        auto_ship_failed = s.autoShipFailed
        auto_ship_conflict = s.autoShipConflict
        pull_request_url = s.pullRequestURL
        pull_request_number = s.pullRequestNumber
        pull_request_base = s.pullRequestBase
        pull_request_handoff = s.pullRequestHandoff.flatMap {
            (try? JSONEncoder().encode($0)).map { String(decoding: $0, as: UTF8.self) }
        }
        summary = s.summary
        keywords = s.keywords
        last_turn_disposition = s.lastTurnDisposition?.rawValue
        last_user_message_at = s.lastUserMessageAt
        created_at = s.createdAt
        updated_at = s.updatedAt
    }

    /// Nil when the stored backend id is unknown to this build: never retarget a session at another
    /// backend (`GRDBMetadataStore.UnavailableBackendSession`).
    func toSession() -> Session? {
        guard let backend = BackendID(rawValue: backend) else { return nil }
        let diffStat = diff_files.map {
            DiffStat(filesChanged: $0, added: diff_added ?? 0, removed: diff_removed ?? 0)
        }
        return Session(
            id: SessionID(rawValue: id),
            projectID: ProjectID(rawValue: project_id),
            backend: backend,
            backendSessionID: backend_session_id,
            title: title,
            status: SessionStatus(rawValue: status) ?? .idle,
            worktreePath: worktree_path,
            branch: branch,
            baseSHA: base_sha,
            parentRef: parent_ref,
            rootRef: root_ref,
            parentSessionID: parent_session_id.map { SessionID(rawValue: $0) },
            spawnedBySessionID: spawned_by_session_id.map { SessionID(rawValue: $0) },
            rootSpawnedBySessionID: root_spawned_by_session_id.map { SessionID(rawValue: $0) },
            orchestraSequence: orchestra_sequence.flatMap { json in
                try? JSONDecoder().decode(
                    OrchestraSequencePlacement.self, from: Data(json.utf8))
            },
            orchestraBatch: orchestra_batch.flatMap { json in
                try? JSONDecoder().decode(
                    OrchestraBatchPlacement.self, from: Data(json.utf8))
            },
            orchestraTask: orchestra_task,
            model: model,
            effort: effort,
            routedPurpose: routed_purpose,
            routedLevel: routed_level,
            routedReason: routed_reason,
            contextSwitchMuted: context_switch_muted,
            pendingHandover: pending_handover,
            lastSeq: UInt64(max(0, last_seq)),
            revertEpoch: UInt64(max(0, revert_epoch)),
            transcriptPath: transcript_path,
            nativeTranscriptPath: native_transcript_path,
            diffStat: diffStat,
            ahead: ahead,
            behind: behind,
            auto: auto,
            autoShip: auto_ship,
            fastMode: fast_mode,
            shipBranch: ship_branch,
            favorite: favorite,
            archived: archived,
            archivedAt: archived_at,
            movedToDeviceID: moved_to_device_id,
            movedAt: moved_at,
            arrivedFromDeviceID: arrived_from_device_id,
            arrivedAt: arrived_at,
            arrivedByResuscitation: arrived_by_resuscitation,
            hydrangeaOriginDeviceID: covalence_origin_device_id,
            unseenCompletion: unseen_completion,
            completionAcknowledgedAt: completion_acknowledged_at,
            lastEventWasAutoship: last_event_was_autoship,
            autoShipFailed: auto_ship_failed,
            autoShipConflict: auto_ship_conflict,
            pullRequestURL: pull_request_url,
            pullRequestNumber: pull_request_number,
            pullRequestBase: pull_request_base,
            pullRequestHandoff: pull_request_handoff.flatMap { json in
                try? JSONDecoder().decode(PullRequestHandoff.self, from: Data(json.utf8))
            },
            summary: summary,
            keywords: keywords,
            lastTurnDisposition: last_turn_disposition.flatMap(TurnDisposition.init(rawValue:)),
            lastUserMessageAt: last_user_message_at,
            createdAt: created_at,
            updatedAt: updated_at)
    }
}

private struct TodoRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "todo"
    var id: String
    var text: String
    var project_id: String?
    var status: String
    var dispatched_session_id: String?
    var summary: String?
    var triage_level: String?
    var triage_rank: Int?
    var triage_reason: String?
    var created_at: Date
    var updated_at: Date

    init(_ t: Todo) {
        id = t.id.rawValue
        text = t.text
        project_id = t.projectID?.rawValue
        status = t.status.rawValue
        dispatched_session_id = t.dispatchedSessionID?.rawValue
        summary = t.summary
        triage_level = t.triageLevel?.rawValue
        triage_rank = t.triageRank
        triage_reason = t.triageReason
        created_at = t.createdAt
        updated_at = t.updatedAt
    }

    func toTodo() -> Todo {
        Todo(
            id: TodoID(rawValue: id),
            text: text,
            projectID: project_id.map(ProjectID.init(rawValue:)),
            status: TodoStatus(rawValue: status) ?? .open,
            dispatchedSessionID: dispatched_session_id.map(SessionID.init(rawValue:)),
            summary: summary,
            triageLevel: triage_level.flatMap(TriageLevel.init(rawValue:)),
            triageRank: triage_rank,
            triageReason: triage_reason,
            createdAt: created_at,
            updatedAt: updated_at)
    }
}

private struct ActivityRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "session_activity"
    var session_id: String
    var last_seq: Int64
    var revert_epoch: Int64
    var message_count: Int
    var activity_json: String  // JSON map of day-epoch-seconds (string) → message count
    var token_count: Int
    var tokens_json: String    // JSON map of day-epoch-seconds (string) → tokens used

    init(sessionID: SessionID, entry: ActivityCacheEntry) {
        session_id = sessionID.rawValue
        last_seq = Int64(entry.lastSeq)
        revert_epoch = Int64(entry.revertEpoch)
        message_count = entry.messageCount
        activity_json = Self.encodeByDay(entry.activityByDay)
        token_count = entry.tokenCount
        tokens_json = Self.encodeByDay(entry.tokensByDay)
    }

    func toEntry() -> ActivityCacheEntry {
        ActivityCacheEntry(
            lastSeq: UInt64(max(0, last_seq)), revertEpoch: UInt64(max(0, revert_epoch)),
            messageCount: message_count,
            activityByDay: Self.decodeByDay(activity_json),
            tokenCount: token_count, tokensByDay: Self.decodeByDay(tokens_json))
    }

    /// A `[Date: Int]` day histogram as a JSON object keyed by integer epoch-seconds (as a
    /// string, since JSON object keys are strings). Shared by the message and token series.
    private static func encodeByDay(_ byDay: [Date: Int]) -> String {
        let map = Dictionary(uniqueKeysWithValues: byDay.map {
            (String(Int($0.key.timeIntervalSince1970)), $0.value)
        })
        return (try? JSONEncoder().encode(map))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func decodeByDay(_ json: String) -> [Date: Int] {
        let map = (try? JSONDecoder().decode([String: Int].self, from: Data(json.utf8))) ?? [:]
        return Dictionary(uniqueKeysWithValues: map.compactMap { key, value -> (Date, Int)? in
            guard let secs = TimeInterval(key) else { return nil }
            return (Date(timeIntervalSince1970: secs), value)
        })
    }
}

private struct ToolSummaryRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "tool_summary"
    var session_id: String
    var tool_call_id: String
    var kind: String
    var line: String
    var inputs: String

    init(sessionID: SessionID, entry: ToolSummaryCacheEntry) {
        session_id = sessionID.rawValue
        tool_call_id = entry.toolCallID
        kind = entry.kind.rawValue
        line = entry.line
        inputs = entry.inputs
    }

    /// nil for a row whose `kind` this build doesn't know — a cache written by a newer
    /// version. Dropping it just re-summarizes; it must never fail the whole load.
    func toEntry() -> ToolSummaryCacheEntry? {
        guard let kind = ToolSummaryKind(rawValue: kind) else { return nil }
        return ToolSummaryCacheEntry(
            toolCallID: tool_call_id, kind: kind, line: line, inputs: inputs)
    }
}

private struct ApprovalRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "approval"
    var id: String
    var session_id: String
    var tool_call_id: String?
    var tool_name: String
    var title: String
    var risk: String
    var input: String  // canonical JSON
    var created_at: Date
    var resolved_at: Date?
    var decision: String?
    var decided_by: String?

    init(_ r: ApprovalRequest) {
        id = r.id.rawValue
        session_id = r.sessionID.rawValue
        tool_call_id = r.toolCallID
        tool_name = r.toolName
        title = r.title
        risk = r.risk.rawValue
        input = r.input.canonicalString()
        created_at = r.createdAt
        resolved_at = nil
        decision = nil
        decided_by = nil
    }

    func toRequest() throws -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(rawValue: id),
            sessionID: SessionID(rawValue: session_id),
            toolCallID: tool_call_id,
            toolName: tool_name,
            input: (try? JSONValue(parsing: input)) ?? .null,
            title: title,
            risk: Risk(rawValue: risk) ?? .unknown,
            createdAt: created_at)
    }
}
