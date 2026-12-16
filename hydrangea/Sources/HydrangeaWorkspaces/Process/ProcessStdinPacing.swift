import Foundation

/// A process handle whose stdin can tell a writer when the engine has TAKEN the bytes it was given
/// (lease stdin flow control, stage 1): a writer that awaits each call keeps at most one element
/// outstanding in the engine, so the bytes a command has not read wait in the writer's own bounded
/// queue instead of growing without bound inside the engine.
///
/// The lease grantor's per-command stdin writer uses it when ``pacesStdin`` is true; any other
/// handle is written with its synchronous ``ProcessHandle/writeBytes(_:)`` on a dedicated thread.
/// Package-internal on purpose: stage 1 changes nothing public.
package protocol ProcessStdinPacing: ProcessHandle {
    /// False for a forwarding wrapper whose inner handle does not pace: the writer then uses the
    /// synchronous port instead of ``writeStdinPaced(_:)``.
    var pacesStdin: Bool { get }

    /// Write `data` (byte-native, as given) and return once the engine has taken it: written into
    /// the transport to the command, so the next element may follow. Throws when stdin can take no
    /// more: it was closed, the engine stopped relaying it (the command closed its stdin, or its
    /// transport failed), or the process ended.
    func writeStdinPaced(_ data: Data) async throws
}

/// Why a paced stdin write could not complete.
package enum ProcessStdinPacingError: Error, Sendable, Equatable {
    /// Stdin was closed (the end of stdin was written) before these bytes were taken.
    case closed
    /// The process ended (or its stdin relay stopped) before these bytes were taken.
    case ended
}

/// The stdin source both Containerization engines hand to a guest process (`MicroVMStdin` on
/// Linux, `StreamReader` on macOS), with the pacing the lease grantor needs.
///
/// Containerization's stdin relay (`LinuxProcess.startStdinRelay`, vendored and patched) iterates
/// the stream and awaits each element's blocking write into the guest's stdin fd before it asks
/// for the next one. So when the relay asks for element k+1, element k has been written. A paced
/// write is resumed exactly then. If the relay stops (a write failed: the command closed its stdin,
/// or the transport broke) it never asks again: waiting writers are resumed with an error only
/// when the owner calls ``end()`` (the process ended).
///
/// Elements queue without bound, as the plain `AsyncStream` this replaces did: unpaced callers
/// (`writeLine`, `writeBytes`) keep that behaviour; only a paced writer bounds itself.
package final class PacedStdinStream: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Data] = []
    private var head = 0
    /// Elements handed to the stream so far (numbered from 1 in that order).
    private var enqueued: UInt64 = 0
    /// Times the consumer asked for an element: the k-th ask means element k-1 was written.
    private var asks: UInt64 = 0
    private var finished = false
    private var ended = false
    private var consumer: CheckedContinuation<Data?, Never>?
    private var waiters: [(element: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    private var endWatcherInstalled = false

    package init() {}

    /// The stream the engine's relay iterates. Make it once, as the relay does.
    package func stream() -> AsyncStream<Data> {
        AsyncStream(unfolding: { [self] in await self.next() })
    }

    /// One element, unpaced (the line and byte ports).
    package func yield(_ data: Data) {
        _ = enqueue(data)
    }

    /// One element; returns once the relay has written it into the guest. Throws
    /// ``ProcessStdinPacingError`` as documented on ``ProcessStdinPacing``.
    package func writePaced(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        guard let number = enqueue(data) else { throw ProcessStdinPacingError.closed }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let outcome = lock.withLock { () -> Result<Void, any Error>? in
                if asks > number { return .success(()) }
                if ended { return .failure(ProcessStdinPacingError.ended) }
                waiters.append((number, continuation))
                return nil
            }
            if let outcome { continuation.resume(with: outcome) }
        }
    }

    /// The end of stdin: the relay sees the stream end after the elements already queued.
    package func finish() {
        let consumer = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
            guard !finished else { return nil }
            finished = true
            guard head == pending.count else { return nil }
            defer { self.consumer = nil }
            return self.consumer
        }
        consumer?.resume(returning: nil)
    }

    /// The process ended: every paced write still waiting fails, and later ones fail at once. The
    /// relay, if it still iterates, sees the stream end.
    package func end() {
        let (waiting, consumer) = lock.withLock {
            () -> ([CheckedContinuation<Void, any Error>], CheckedContinuation<Data?, Never>?) in
            ended = true
            finished = true
            let waiting = waiters.map(\.continuation)
            waiters = []
            pending = []
            head = 0
            defer { self.consumer = nil }
            return (waiting, self.consumer)
        }
        for waiter in waiting { waiter.resume(throwing: ProcessStdinPacingError.ended) }
        consumer?.resume(returning: nil)
    }

    /// Calls ``end()`` once `exit` returns; installed once, by the first paced write.
    package func endWhen(_ exit: @escaping @Sendable () async -> Void) {
        let install = lock.withLock { () -> Bool in
            defer { endWatcherInstalled = true }
            return !endWatcherInstalled
        }
        guard install else { return }
        Task { [weak self] in
            await exit()
            self?.end()
        }
    }

    /// Elements queued and not yet asked for (tests, diagnostics).
    package var queuedCount: Int { lock.withLock { pending.count - head } }

    /// The element's number, or nil when stdin is already finished (the element is dropped, as a
    /// finished `AsyncStream` drops a yield).
    private func enqueue(_ data: Data) -> UInt64? {
        guard !data.isEmpty else { return nil }
        let (number, consumer) = lock.withLock { () -> (UInt64?, CheckedContinuation<Data?, Never>?) in
            guard !finished else { return (nil, nil) }
            enqueued += 1
            if let consumer = self.consumer {
                // The consumer is waiting: this element is its answer.
                self.consumer = nil
                return (enqueued, consumer)
            }
            pending.append(data)
            return (enqueued, nil)
        }
        if let consumer, number != nil { consumer.resume(returning: data) }
        return number
    }

    private func next() async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                let (answer, written) = lock.withLock { () -> (Data??, [CheckedContinuation<Void, any Error>]) in
                    asks += 1
                    // Every element before the one asked for now has been written.
                    var written: [CheckedContinuation<Void, any Error>] = []
                    waiters.removeAll { waiter in
                        guard waiter.element < asks else { return false }
                        written.append(waiter.continuation)
                        return true
                    }
                    if head < pending.count {
                        let data = pending[head]
                        head += 1
                        if head > 1024, head * 2 > pending.count {
                            pending.removeFirst(head)
                            head = 0
                        }
                        return (.some(data), written)
                    }
                    // Cancelled before it could wait: the handler found no consumer to end.
                    if finished || Task.isCancelled { return (.some(nil), written) }
                    consumer = continuation
                    return (nil, written)
                }
                for waiter in written { waiter.resume() }
                if let answer { continuation.resume(returning: answer) }
            }
        } onCancel: {
            let consumer = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
                defer { self.consumer = nil }
                return self.consumer
            }
            consumer?.resume(returning: nil)
        }
    }
}
