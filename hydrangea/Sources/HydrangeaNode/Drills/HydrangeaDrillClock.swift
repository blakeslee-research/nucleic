import Foundation
import HydrangeaProtocol

/// Virtual time for drills (docs/AGENT_EVACUATION.md R19.4, "one clock"). Every evacuation and
/// resuscitation timer reads the node's injected `HydrangeaNodeClock`; handing the node this
/// clock's `nodeClock` lets a two-hour drain run in milliseconds. Time moves only when `advance`
/// is called, and sleepers wake in deadline order.
public final class HydrangeaDrillVirtualClock: @unchecked Sendable {
    private struct Sleeper {
        let deadline: Date
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current: Date
    private var sleepers: [UUID: Sleeper] = [:]
    private var cancelledEarly: Set<UUID> = []

    public init(start: Date) {
        current = start
    }

    public func now() -> Date {
        lock.withLock { current }
    }

    /// Sleeps until the clock has advanced by `duration`. Cancellation throws at once.
    public func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = lock.withLock {
                    if cancelledEarly.remove(id) != nil { return .failure(CancellationError()) }
                    let deadline = current + duration.drillSeconds
                    if deadline <= current { return .success(()) }
                    sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            let sleeper: Sleeper? = lock.withLock {
                guard let sleeper = sleepers.removeValue(forKey: id) else {
                    cancelledEarly.insert(id)
                    return nil
                }
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time forward, waking every sleeper whose deadline it passes.
    public func advance(by duration: Duration) {
        let due: [Sleeper] = lock.withLock {
            current += duration.drillSeconds
            let due = sleepers.filter { $0.value.deadline <= current }
            for id in due.keys { sleepers[id] = nil }
            return due.values.sorted { $0.deadline < $1.deadline }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Sleepers still waiting.
    public var pendingSleepers: Int { lock.withLock { sleepers.count } }

    var nodeClock: HydrangeaNodeClock {
        HydrangeaNodeClock(now: { self.now() }, sleep: { try await self.sleep(for: $0) })
    }
}

extension HydrangeaNodeClock {
    /// A live drill's scenario clock (R19.4): `timeScale` times faster than `base` from `epoch`.
    /// Only the scenario's ramps, deadlines and waits read it; transfers keep real time.
    static func drillScaled(
        _ base: HydrangeaNodeClock, timeScale: Double, epoch: Date
    ) -> HydrangeaNodeClock {
        HydrangeaNodeClock(
            now: { epoch + base.now().timeIntervalSince(epoch) * timeScale },
            sleep: { try await base.sleep($0 / timeScale) })
    }
}

private extension Duration {
    var drillSeconds: TimeInterval {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
