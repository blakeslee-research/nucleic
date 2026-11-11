import Foundation

// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

private let volumeFreeLog = Logger(subsystem: "com.nucleic", category: "storage")

/// The last known free space of the store's volume, refreshed off the main actor.
///
/// Why this exists: `URL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])`
/// goes through `CacheDeleteCopyAvailableSpaceForVolume`, a synchronous XPC round trip to the
/// CacheDelete daemon. Canary 1040 (hang-2026-11-10T22-47-52Z) sat on it for 784 main-thread
/// samples: `HydrangeaService.reevaluateBudget()` is main-actor and called the query inline, so a
/// slow daemon froze the app. The service now reads this cache instead and never queries the
/// volume itself on the default path.
///
/// Rules:
/// - ``current()`` is a lock-protected read plus, at most, spawning a detached task. It never
///   waits on the reader.
/// - The value is refreshed when absent or older than ``maxAge`` (60 s). At most one refresh is
///   in flight; a read that arrives meanwhile returns the previous value.
/// - nil is a value like any other: "volume free size unknown", exactly what the budget already
///   folds a failed read into. Before the first refresh lands the cache answers nil.
/// - When a refresh lands a value that differs from the cached one (absent counts as nil), the
///   `onChange` handler is called once, off the main actor. The service hops to the main actor
///   from there and evaluates the budget again.
/// - A refresh slower than ``slowQueryThreshold`` logs one line, at most once a minute.
final class HydrangeaVolumeFreeCache: @unchecked Sendable {
    static let maxAge: TimeInterval = 60
    static let slowQueryThreshold: TimeInterval = 1
    static let slowLogInterval: TimeInterval = 60

    private struct State {
        var hasEntry = false
        var value: UInt64?
        var refreshedAt: TimeInterval = 0
        var refreshing = false
        var lastTask: Task<Void, Never>?
        var lastSlowLogAt: TimeInterval?
        var onChange: (@Sendable () -> Void)?
    }

    private let lock = NSLock()
    private var state = State()
    private let reader: @Sendable () -> UInt64?
    private let now: @Sendable () -> TimeInterval
    private let logSlow: @Sendable (_ milliseconds: Int) -> Void
    private let maxAge: TimeInterval

    /// `now` is a monotonic clock in seconds; tests drive it by hand.
    init(
        maxAge: TimeInterval = HydrangeaVolumeFreeCache.maxAge,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        logSlow: @escaping @Sendable (_ milliseconds: Int) -> Void =
            HydrangeaVolumeFreeCache.logSlowQuery,
        reader: @escaping @Sendable () -> UInt64?
    ) {
        self.maxAge = maxAge
        self.now = now
        self.logSlow = logSlow
        self.reader = reader
    }

    /// The one log line a slow query produces (throttled by the caller).
    static func logSlowQuery(_ milliseconds: Int) {
        volumeFreeLog.notice(
            "budget: volume free query took \(milliseconds, privacy: .public) ms (off the main actor)")
    }

    /// Registers the change handler and starts the first refresh, so the launch window where the
    /// value is still unknown lasts one query instead of one query plus up to a tick.
    func start(onChange: @escaping @Sendable () -> Void) {
        lock.lock()
        state.onChange = onChange
        lock.unlock()
        refreshIfNeeded()
    }

    /// Drops the change handler. A refresh already running still lands its value.
    func stop() {
        lock.lock()
        state.onChange = nil
        lock.unlock()
    }

    /// The cached value, never blocking on the reader. Starts a refresh when stale or absent.
    func current() -> UInt64? {
        lock.lock()
        let value = state.value
        let claimed = claimRefreshLocked()
        lock.unlock()
        if claimed { launchRefresh() }
        return value
    }

    /// Starts a refresh if the value is absent or stale and none is running.
    func refreshIfNeeded() {
        lock.lock()
        let claimed = claimRefreshLocked()
        lock.unlock()
        if claimed { launchRefresh() }
    }

    /// Test seam: completes when the most recently launched refresh has landed and its change
    /// handler has been called.
    func waitForRefresh() async {
        let task = lock.withLock { state.lastTask }
        await task?.value
    }

    private func claimRefreshLocked() -> Bool {
        guard !state.refreshing else { return false }
        if state.hasEntry, now() - state.refreshedAt < maxAge { return false }
        state.refreshing = true
        return true
    }

    private func launchRefresh() {
        let task = Task.detached(priority: .utility) { [self] in
            let started = now()
            let value = reader()
            finishRefresh(value: value, elapsed: now() - started)
        }
        lock.lock()
        state.lastTask = task
        lock.unlock()
    }

    private func finishRefresh(value: UInt64?, elapsed: TimeInterval) {
        lock.lock()
        let changed = state.value != value
        state.value = value
        state.hasEntry = true
        state.refreshedAt = now()
        state.refreshing = false
        var logSlowNow = false
        if elapsed > Self.slowQueryThreshold {
            let at = state.refreshedAt
            if state.lastSlowLogAt.map({ at - $0 >= Self.slowLogInterval }) ?? true {
                state.lastSlowLogAt = at
                logSlowNow = true
            }
        }
        let onChange = changed ? state.onChange : nil
        lock.unlock()
        if logSlowNow { logSlow(Int((elapsed * 1000).rounded())) }
        onChange?()
    }
}
