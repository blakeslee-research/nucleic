#if os(macOS)
import Foundation

// The abandoning timeout the engine's resource sampler bounds each `statistics()` read with (C1 W5
// move): copied verbatim from the embedding app's `withTimeout` (AFMRequestQueue.swift), which keeps
// its own. Module-internal, so nothing outside this target sees a second copy.

/// Runs `operation`, returning its result, or `nil` if it hasn't produced one within `seconds`. On
/// timeout the operation is **abandoned** — left running detached rather than awaited — so a call
/// that never returns can't hold its caller past the deadline. A `seconds` of zero or less is treated
/// as "no timeout".
func withTimeout<T: Sendable>(
    _ seconds: TimeInterval, _ operation: @escaping @Sendable () async -> T?
) async -> T? {
    guard seconds > 0 else { return await operation() }
    // Serializes the single continuation resume: whichever child finishes first claims it;
    // the loser's later attempt is dropped and its value discarded.
    let gate = TimeoutResumeGate()
    return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let sleeper = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if gate.claim() { continuation.resume(returning: nil) }
        }
        Task {
            let value = await operation()
            if gate.claim() {
                sleeper.cancel()  // operation won — stop the timer promptly
                continuation.resume(returning: value)
            }
        }
    }
}

/// One-shot guard for ``withTimeout``'s continuation: the first of the two racing child tasks to
/// `claim()` wins and resumes the continuation; the loser's later `claim()` returns false.
private final class TimeoutResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
#endif
