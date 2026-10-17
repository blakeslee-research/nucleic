import Foundation

/// One capture stream's watcher debounce (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.1):
/// a batch settles after 150 ms with no further change, or 1 s after its first change however
/// busy the tree stays. Then the rate limit: at most one capture in flight, and at most one start
/// per 2 s. A change during a capture, or inside the 2 s window, coalesces into the next one, so
/// a 5,000-file `npm install` is one capture, not 5,000.
///
/// Pure value over the times it is handed; the node feeds it the node clock.
struct HydrangeaCaptureDebounce: Sendable, Equatable {
    static let quiet: TimeInterval = 0.15
    static let maxLatency: TimeInterval = 1
    static let minInterval: TimeInterval = 2

    private(set) var firstPending: Date?
    private(set) var lastPending: Date?
    private(set) var inFlight = false
    private(set) var lastStart: Date?

    var hasPending: Bool { firstPending != nil }

    mutating func record(at now: Date) {
        if firstPending == nil { firstPending = now }
        lastPending = now
    }

    /// When the pending batch may start, or nil when nothing is pending or a capture is running.
    var dueAt: Date? {
        guard !inFlight, let first = firstPending, let last = lastPending else { return nil }
        let settled = min(last + Self.quiet, first + Self.maxLatency)
        guard let lastStart else { return settled }
        return max(settled, lastStart + Self.minInterval)
    }

    /// Starts the pending batch when it is due at `now`; true when it did.
    mutating func begin(at now: Date) -> Bool {
        guard let due = dueAt, now >= due else { return false }
        firstPending = nil
        lastPending = nil
        inFlight = true
        lastStart = now
        return true
    }

    mutating func finish() {
        inFlight = false
    }
}
