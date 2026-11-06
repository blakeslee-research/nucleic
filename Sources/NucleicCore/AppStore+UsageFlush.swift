import Foundation
import HydrangeaCore
import HydrangeaNode

extension AppStore {
    /// Write the Hydrangea store's usage accounts that have moved since they were last written, so
    /// a quit inside the persistence debounce does not leave the next launch with a stale file or
    /// none (``HydrangeaService/flushUsageAccounts()``). For the app's termination path.
    ///
    /// Bounded: it returns when the flush finishes or after `timeout`, whichever is first, so a
    /// runtime that is busy or gone can never hold the quit. A flush still running at the timeout
    /// is left to finish on its own. No-op while the node has no durable runtime.
    ///
    /// Returns whether the flush finished before the deadline (true as well when there was nothing
    /// to flush) and how long the call took, measured on the continuous clock.
    @discardableResult
    public func flushHydrangeaUsageAccounts(
        timeout: Duration = .seconds(2)
    ) async -> (completed: Bool, elapsed: Duration) {
        let clock = ContinuousClock()
        let start = clock.now
        guard let box = hydrangeaNode?.durabilityRuntimeBox else { return (true, .zero) }
        // Whichever of the two ends the stream first releases the loop below; a second `finish()`
        // is a no-op, so neither side needs to know whether it was first. Only the flush yields,
        // so an element means it completed and a bare finish means the deadline won.
        let (stream, ended) = AsyncStream<Bool>.makeStream()
        Task {
            _ = await box.withRuntime { runtime in
                await runtime.hydrangeaService?.flushUsageAccounts()
            }
            ended.yield(true)
            ended.finish()
        }
        Task {
            try? await clock.sleep(until: start.advanced(by: timeout))
            ended.finish()
        }
        var completed = false
        for await done in stream { completed = done }
        return (completed, start.duration(to: clock.now))
    }
}
