import Foundation
import HydrangeaProtocol

/// The worktree facts `HydrangeaNodeLanes.serveTick` validates each served session lane against,
/// kept between ticks so the 2 s tick does not ask the host for them every time.
///
/// Canary 1033: `serveTick` called `HydrangeaConvergenceHostDelegate.sessionWorktree(_:)` once per
/// served session lane per scan interval, and on the app that call is a main-actor hop that
/// rebuilds every capturable session's input and the lane groups (`hydrangeaCapturableSessionInputs`,
/// `hydrangeaSessionLanes`) — 24-48 hops per 5 s on the main thread with nothing changing.
///
/// An entry is good while the host's ``HydrangeaConvergenceHostDelegate/sessionWorktreeGeneration``
/// still reads what it read when the entry was fetched, and for at most ``maxAge`` regardless: a
/// host that misses a bump (a fact that moves somewhere its counter does not watch) self-heals
/// within that bound, which is also the longest a gone session's lane can outlive its worktree
/// beyond the scan interval. A host that offers no generation (nil, the default) is never cached.
/// A missing worktree (nil) is never cached, since the lane ends on it.
///
/// A reference type behind a lock rather than a struct on the actor, because the fetch suspends:
/// a value mutated across an `await` would be an overlapping access when a second call re-enters.
final class HydrangeaSessionWorktreeCache: @unchecked Sendable {
    /// The longest an entry is served after it was fetched, whatever the generation says.
    static let maxAge: TimeInterval = 30

    private struct Entry {
        let worktree: HydrangeaSessionWorktree
        let generation: UInt64
        let fetchedAt: Date
    }

    private let lock = NSLock()
    private var entries: [SessionID: Entry] = [:]
    private var fetchCount = 0
    private var hitCount = 0

    /// Times the host was asked (`sessionWorktree` calls made), and times an entry answered.
    /// Test observability; never consulted by the lane service.
    var fetches: Int { lock.withLock { fetchCount } }
    var hits: Int { lock.withLock { hitCount } }

    /// `id`'s worktree: from the cache while the host's generation has not moved, else from the
    /// host. Reads the generation *before* a fetch and stamps the entry with it, so a bump that
    /// lands while the fetch is in flight leaves the entry already stale rather than blessed.
    func worktree(
        _ id: SessionID, delegate: any HydrangeaConvergenceHostDelegate, now: Date
    ) async -> HydrangeaSessionWorktree? {
        guard let generation = delegate.sessionWorktreeGeneration else {
            lock.withLock { fetchCount += 1 }
            return await delegate.sessionWorktree(id)
        }
        let cached: HydrangeaSessionWorktree? = lock.withLock {
            guard let entry = entries[id], entry.generation == generation,
                now.timeIntervalSince(entry.fetchedAt) < Self.maxAge
            else { return nil }
            hitCount += 1
            return entry.worktree
        }
        if let cached { return cached }
        lock.withLock { fetchCount += 1 }
        let fresh = await delegate.sessionWorktree(id)
        lock.withLock {
            // Entries of an older generation are dead weight now.
            entries = entries.filter { $0.value.generation == generation }
            if let fresh {
                entries[id] = Entry(worktree: fresh, generation: generation, fetchedAt: now)
            } else {
                entries[id] = nil
            }
        }
        return fresh
    }

    /// Drops everything held (a restart of the lane service asks everything afresh).
    func removeAll() {
        lock.withLock { entries.removeAll() }
    }
}
