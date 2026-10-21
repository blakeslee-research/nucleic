import Foundation

public func withTimeout<T: Sendable>(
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

/// One-shot guard for ``withTimeout``'s continuation: the first of the two racing child
/// tasks to `claim()` wins and resumes the continuation; the loser's later `claim()` returns
/// false and is dropped. A tiny lock-guarded flag rather than an actor, so the racing tasks
/// can check it synchronously without another suspension. (A type can't be nested in a
/// generic function, so it lives at file scope.)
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
