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
        /// to-do gisting, and the non-Bash collapsed tool-call summaries (Grep/Glob folds).
        case background = 0
        /// Wrapping up a session: classifying whether a finished turn awaits the user,
        /// and writing its glanceable summary card.
        case completion = 1
        /// Collapsed Bash tool-call summaries (the map/reduce gist of a run's commands):
        /// they fold into a line the user reads in the open transcript, so they outrank
        /// session wrap-up — but still yield to a live chat name.
        case bashSummary = 2
        /// Directly tied to a fresh user action and visible immediately: naming a chat
        /// from its first message.
        case interactive = 3

        public static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }

        /// A short human label for the queue inspector ("Running", "Completing"…).
        public var label: String {
            switch self {
            case .background: "Background"
            case .completion: "Completion"
            case .bashSummary: "Bash summary"
            case .interactive: "Interactive"
            }
        }
    }

    /// The one queue every provider shares. The on-device model is a single device
    /// resource, so concurrency has to be capped globally, not per provider value.
    public static let shared = AFMRequestQueue()

    private let maxConcurrent: Int
    /// Monotonic ticket, stamped on each request to break same-priority ties FIFO and to
    /// identify a request when it's released or cancelled.
    private var nextSeq: UInt64 = 0

    /// One pending or in-flight request: its priority, a human-readable description of
    /// the work (for the queue inspector), and its FIFO ticket.
    private struct Entry {
        let seq: UInt64
        let priority: Priority
        let label: String
    }
    /// Requests currently holding a slot — executing, or just handed one and about to
    /// start. A queued (still-waiting) request is NOT here; it's in `waiters`.
    private var runningEntries: [Entry] = []

    private struct Waiter {
        let entry: Entry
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
    /// never blocks the bookkeeping here — only slot accounting is serialized. `label`
    /// describes the work for the queue inspector (e.g. "Chat name", "Backlog triage").
    public func run<T: Sendable>(
        priority: Priority, label: String = "", _ operation: @Sendable () async -> T
    ) async -> T {
        let seq = await acquire(priority: priority, label: label)
        // Only release a slot we were actually handed — a cancelled waiter never held one.
        defer { if let seq { release(seq) } }
        return await operation()
    }

    /// Suspends until a slot is free (immediately if one is). Returns the request's ticket
    /// when a slot was granted, `nil` if the task was cancelled while waiting (so the
    /// caller must not release). Cancellation-safe: a waiting request cancelled mid-queue
    /// is pulled out and resumed rather than left to leak its continuation.
    private func acquire(priority: Priority, label: String) async -> UInt64? {
        let seq = nextSeq
        nextSeq += 1
        let entry = Entry(seq: seq, priority: priority, label: label)
        if runningEntries.count < maxConcurrent {
            runningEntries.append(entry)
            return seq
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UInt64?, Never>) in
                // Already cancelled before we suspended — don't enqueue at all. (Actor
                // isolation guarantees this body runs to completion before the onCancel
                // task below can touch `waiters`, so there's no append-after-cancel gap.)
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiters.append(Waiter(entry: entry,
                                          resume: { continuation.resume(returning: $0 ? seq : nil) }))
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
        guard let index = waiters.firstIndex(where: { $0.entry.seq == seq }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.resume(false)
    }

    /// Frees the slot held by `seq`, then hands it to the highest-priority waiter (or lets
    /// the slot go idle if none wait). Removing then re-adding keeps the running count at
    /// `maxConcurrent` when a waiter is promoted, and drops it by one when none is.
    private func release(_ seq: UInt64) {
        runningEntries.removeAll { $0.seq == seq }
        guard let index = nextWaiterIndex() else { return }
        let waiter = waiters.remove(at: index)
        runningEntries.append(waiter.entry)  // promote the waiter into the freed slot
        waiter.resume(true)
    }

    /// The index of the next waiter to run: highest priority, ties broken by lowest seq
    /// (earliest arrival).
    private func nextWaiterIndex() -> Int? {
        guard !waiters.isEmpty else { return nil }
        var best = waiters.startIndex
        for index in waiters.indices where index != best {
            let candidate = waiters[index].entry
            let leader = waiters[best].entry
            if candidate.priority > leader.priority
                || (candidate.priority == leader.priority && candidate.seq < leader.seq) {
                best = index
            }
        }
        return best
    }

    // MARK: - Inspection

    /// A point-in-time view of the queue for the inspector UI: what's running now and
    /// what's waiting (already ordered by release order — highest priority first, ties
    /// FIFO). On-device requests only; Private Cloud Compute work never queues here.
    public struct Snapshot: Sendable {
        public var running: [Request]
        public var waiting: [Request]
        public var isEmpty: Bool { running.isEmpty && waiting.isEmpty }

        public init(running: [Request], waiting: [Request]) {
            self.running = running
            self.waiting = waiting
        }
    }

    /// One request in a ``Snapshot``: its priority and the work's description.
    public struct Request: Sendable, Identifiable {
        public let id: UInt64
        public let priority: Priority
        public let label: String
    }

    /// A snapshot of the queue right now — running requests in start order, waiting ones
    /// in the order they'll be released.
    public func snapshot() -> Snapshot {
        let running = runningEntries.map { Request(id: $0.seq, priority: $0.priority, label: $0.label) }
        let ordered = waiters.map(\.entry).sorted {
            $0.priority != $1.priority ? $0.priority > $1.priority : $0.seq < $1.seq
        }
        let waiting = ordered.map { Request(id: $0.seq, priority: $0.priority, label: $0.label) }
        return Snapshot(running: running, waiting: waiting)
    }
}
