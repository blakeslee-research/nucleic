import Foundation

/// Serializes on-device Apple Foundation Model (AFM) requests through a small
/// concurrency limit, so a burst of soft-AI work can't saturate the Neural Engine and
/// stall the rest of the app. The on-device model is a single shared device resource —
/// firing several generations at once only adds contention and latency, never speed —
/// so every provider routes through the one ``shared`` queue.
///
/// Waiting requests are released in **priority** order: a generation tied to something
/// the user is watching right now (naming the chat they just started) always jumps
/// ahead of queued background work (triaging the backlog). Ties break FIFO, so same-
/// priority work still runs in arrival order. A higher priority only preempts *waiting*
/// work — it never interrupts a request already in flight, since AFM calls aren't
/// cancellable mid-generation.
public actor AFMRequestQueue {
    /// Which user experience a request serves, highest priority first. The provider maps
    /// each soft-AI feature onto one of these so the queue can order a backlog of work.
    public enum Priority: Int, Comparable, Sendable {
        /// Background backlog work the user isn't actively watching: backlog triage,
        /// to-do gisting, and collapsed tool-call summaries.
        case background = 0
        /// Wrapping up a session: classifying whether a finished turn awaits the user,
        /// and writing its glanceable summary card.
        case completion = 1
        /// Directly tied to a fresh user action and visible immediately: naming a chat
        /// from its first message.
        case interactive = 2

        public static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// The one queue every provider shares. The on-device model is a single device
    /// resource, so concurrency has to be capped globally, not per provider value.
    public static let shared = AFMRequestQueue()

    private let maxConcurrent: Int
    /// Slots currently held — by an executing operation, or handed to a waiter that's
    /// about to start. A queued (still-waiting) request does NOT count here.
    private var running = 0
    /// Monotonic ticket, stamped on each waiter to break same-priority ties FIFO.
    private var nextSeq: UInt64 = 0

    private struct Waiter {
        let priority: Priority
        let seq: UInt64
        /// Resumes the suspended `acquire`. `true` hands over a slot (the waiter may
        /// run); `false` means it was cancelled before getting one (no slot to release).
        let resume: @Sendable (Bool) -> Void
    }
    private var waiters: [Waiter] = []

    /// `maxConcurrent` defaults to 1: the on-device model effectively serializes on the
    /// Neural Engine anyway, so one in-flight request at a time is the honest cap.
    public init(maxConcurrent: Int = 1) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    /// Runs `operation` once a slot is free, with waiting requests ordered by `priority`.
    /// The operation itself runs outside the queue's isolation, so a long generation
    /// never blocks the bookkeeping here — only slot accounting is serialized.
    public func run<T: Sendable>(priority: Priority, _ operation: @Sendable () async -> T) async -> T {
        let granted = await acquire(priority: priority)
        // Only release a slot we were actually handed — a cancelled waiter never held one.
        defer { if granted { release() } }
        return await operation()
    }

    /// Suspends until a slot is free (immediately if one is). Returns `true` when a slot
    /// was granted, `false` if the task was cancelled while waiting (so the caller must
    /// not release). Cancellation-safe: a waiting request cancelled mid-queue is pulled
    /// out and resumed rather than left to leak its continuation.
    private func acquire(priority: Priority) async -> Bool {
        if running < maxConcurrent {
            running += 1
            return true
        }
        let seq = nextSeq
        nextSeq += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                // Already cancelled before we suspended — don't enqueue at all. (Actor
                // isolation guarantees this body runs to completion before the onCancel
                // task below can touch `waiters`, so there's no append-after-cancel gap.)
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(priority: priority, seq: seq,
                                          resume: { continuation.resume(returning: $0) }))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(seq) }
        }
    }

    /// Pulls a still-waiting request out of the queue on cancellation and resumes it with
    /// "no slot". A no-op if it has already been granted a slot (it'll run and release
    /// normally; the operation can observe cancellation itself).
    private func cancelWaiter(_ seq: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.seq == seq }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.resume(false)
    }

    /// Hands the freed slot to the highest-priority waiter, or releases it if none wait.
    private func release() {
        guard let index = nextWaiterIndex() else {
            running -= 1
            return
        }
        // Transfer the slot directly to the next waiter — `running` stays put.
        let waiter = waiters.remove(at: index)
        waiter.resume(true)
    }

    /// The index of the next waiter to run: highest priority, ties broken by lowest seq
    /// (earliest arrival).
    private func nextWaiterIndex() -> Int? {
        guard !waiters.isEmpty else { return nil }
        var best = waiters.startIndex
        for index in waiters.indices where index != best {
            let candidate = waiters[index]
            let leader = waiters[best]
            if candidate.priority > leader.priority
                || (candidate.priority == leader.priority && candidate.seq < leader.seq) {
                best = index
            }
        }
        return best
    }
}
