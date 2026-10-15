import Foundation
import HydrangeaProtocol

/// A wake-up stream that survives its consumer: each `signals()` replaces the previous consumer's
/// stream, so a service stopped and started again listens afresh instead of iterating a stream
/// its cancelled task already finished. Producers call `yield` from any thread, without awaiting.
final class HydrangeaSignalBox<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<Element>.Continuation?

    func signals(
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(
            bufferingPolicy: bufferingPolicy)
        let previous = lock.withLock { () -> AsyncStream<Element>.Continuation? in
            defer { self.continuation = continuation }
            return self.continuation
        }
        previous?.finish()
        return stream
    }

    func yield(_ element: Element) {
        let continuation = lock.withLock { self.continuation }
        continuation?.yield(element)
    }

    func finish() {
        let continuation = lock.withLock { () -> AsyncStream<Element>.Continuation? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.finish()
    }
}

/// The live transcript tap (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.5): the host's
/// `HostMsg.events` fan-out notes every session that appended events, and the lane service pumps
/// the ones a standby streams within one 50 ms window, instead of at its 1 s tick.
///
/// `note` runs on the broadcast path, so it never awaits: a session no standby streams costs one
/// set lookup under a lock, and a streamed one wakes the service only when its window is not
/// already open.
final class HydrangeaLaneTranscriptTap: @unchecked Sendable {
    /// How long a window stays open, gathering appends, before the service pumps them.
    static let window: Duration = .milliseconds(50)

    private let lock = NSLock()
    private var watched: Set<SessionID> = []
    private var pending: Set<SessionID> = []
    private let wakes = HydrangeaSignalBox<Void>()

    /// Events were appended to `id`'s transcript on this host.
    func note(_ id: SessionID) {
        let wake = lock.withLock { () -> Bool in
            guard watched.contains(id) else { return false }
            let opens = pending.isEmpty
            pending.insert(id)
            return opens
        }
        if wake { wakes.yield(()) }
    }

    /// The sessions a standby streams now; appends to any other session are ignored.
    func setWatched(_ sessions: Set<SessionID>) {
        lock.withLock {
            watched = sessions
            pending.formIntersection(sessions)
        }
    }

    var watchedSessions: Set<SessionID> { lock.withLock { watched } }

    /// The sessions noted since the last call, closing the window.
    func take() -> Set<SessionID> {
        lock.withLock {
            defer { pending = [] }
            return pending
        }
    }

    /// One element each time a window opens. A new call replaces the previous consumer.
    func windows() -> AsyncStream<Void> { wakes.signals() }

    func finish() { wakes.finish() }
}
