import Foundation

/// A counter the view layer waits on: bumped after every published or cleared peer snapshot and every runner card change.
///
/// Tenancy T4 (plan §7.2.3). The node's `events` stream has exactly one reader (the app, or the daemon's drain), so the
/// view layer never reads it; it reads the snapshot and the runner cards through package accessors and parks here
/// between changes. `bump()` is synchronous and never suspends, so the node calls it inline from actor-isolated code.
/// Any number of callers may wait at once; each is woken by the first bump past the value it named, by its timeout, or
/// by its task's cancellation, whichever comes first.
package final class HydrangeaNodeViewChangeFeed: @unchecked Sendable {
    /// One waiter's state. A slot is created `.pending` before the waiter parks, so a cancellation that lands before the
    /// continuation exists is remembered (`.released`) instead of being lost or leaking an entry.
    private enum Slot {
        case pending
        case parked(CheckedContinuation<Void, Never>, after: UInt64)
        case released
    }

    private let lock = NSLock()
    private var value: UInt64 = 0
    private var slots: [UUID: Slot] = [:]

    package init() {}

    package var current: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    package func bump() {
        var ready: [CheckedContinuation<Void, Never>] = []
        lock.lock()
        value &+= 1
        for (id, slot) in slots {
            guard case .parked(let continuation, let after) = slot, value > after else { continue }
            slots[id] = nil
            ready.append(continuation)
        }
        lock.unlock()
        for continuation in ready { continuation.resume() }
    }

    /// Returns as soon as `current > after`, or when `timeout` passes; the value it returns is `current`.
    package func wait(after: UInt64, timeout: Duration) async -> UInt64 {
        let id = UUID()
        if let now = begin(id, after: after, immediate: timeout <= .zero || Task.isCancelled) {
            return now
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.park(id: id, after: after) }
            group.addTask { try? await Task.sleep(for: timeout) }
            _ = await group.next()
            group.cancelAll()
            self.release(id)
        }
        return finish(id)
    }

    /// The current value when the wait is already over; otherwise registers `id` as pending and returns nil.
    private func begin(_ id: UUID, after: UInt64, immediate: Bool) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        if immediate || value > after { return value }
        slots[id] = .pending
        return nil
    }

    private func finish(_ id: UUID) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        slots[id] = nil
        return value
    }

    private func park(id: UUID, after: UInt64) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                let resumeNow: Bool
                switch slots[id] {
                case .pending where value <= after:
                    slots[id] = .parked(continuation, after: after)
                    resumeNow = false
                default:
                    // Released before it parked, already past `after`, or already finished.
                    slots[id] = nil
                    resumeNow = true
                }
                lock.unlock()
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            self.release(id)
        }
    }

    /// Wakes the waiter `id` if it is parked; marks it released if it has not parked yet.
    private func release(_ id: UUID) {
        lock.lock()
        var parked: CheckedContinuation<Void, Never>?
        switch slots[id] {
        case .pending:
            slots[id] = .released
        case .parked(let continuation, _):
            slots[id] = nil
            parked = continuation
        case .released, nil:
            break
        }
        lock.unlock()
        parked?.resume()
    }
}
