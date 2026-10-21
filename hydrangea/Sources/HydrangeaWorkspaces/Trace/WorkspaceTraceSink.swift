import Foundation
import HydrangeaProtocol

/// The sink the host installs on its engines (C1 plan §6 E1): a bounded, non-blocking queue in
/// front of a ``WorkspaceTraceIngestPort``.
///
/// - `observe` never waits. It queues the observation for a drain that hands it to the port in
///   order.
/// - When the queue is full the observation is dropped and counted; the next delivery is preceded
///   by a `loss` observation carrying the count (source `kernel`, reason `deliverySink`, every
///   session), so the trace records a gap rather than silently missing events.
/// - While the trace is off (``WorkspaceTraceIngestPort/isTraceEnabled``) nothing is queued; the
///   observation is counted as ignored and ``status`` reads `disabled`.
public final class WorkspaceTraceSink: WorkspaceObservationSink, @unchecked Sendable {
    public enum Status: Sendable, Equatable {
        case active
        case disabled
    }

    public struct Readout: Sendable, Equatable {
        public var status: Status
        /// Handed to the port.
        public var delivered: UInt64
        /// Dropped because the queue was full; reported to the port as a `loss` once delivered.
        public var shed: UInt64
        /// Observed while the trace was off.
        public var ignoredWhileDisabled: UInt64
        /// Observed after ``close()``: a replaced sink an engine still held.
        public var rejectedAfterClose: UInt64
    }

    public static let defaultCapacity = 1_024

    private let port: any WorkspaceTraceIngestPort
    private let nowMs: @Sendable () -> UInt64
    private let continuation: AsyncStream<HydrangeaTraceObservation>.Continuation
    private let stream: AsyncStream<HydrangeaTraceObservation>
    private let lock = NSLock()
    private var started = false
    private var accepted: UInt64 = 0
    private var deliveredCount: UInt64 = 0
    private var shedCount: UInt64 = 0
    private var unreportedShed: UInt64 = 0
    private var ignored: UInt64 = 0
    private var closed = false
    private var rejected: UInt64 = 0
    private var drain: Task<Void, Never>?

    public init(
        port: any WorkspaceTraceIngestPort, capacity: Int = WorkspaceTraceSink.defaultCapacity,
        nowMs: @escaping @Sendable () -> UInt64 = WorkspaceEngineObserver.wallClockMs
    ) {
        self.port = port
        self.nowMs = nowMs
        (stream, continuation) = AsyncStream.makeStream(
            of: HydrangeaTraceObservation.self, bufferingPolicy: .bufferingOldest(max(1, capacity)))
    }

    deinit {
        continuation.finish()
        drain?.cancel()
    }

    public var status: Status { port.isTraceEnabled ? .active : .disabled }

    public var readout: Readout {
        lock.withLock {
            Readout(
                status: status, delivered: deliveredCount, shed: shedCount,
                ignoredWhileDisabled: ignored, rejectedAfterClose: rejected)
        }
    }

    public func observe(_ observation: HydrangeaTraceObservation) {
        let isClosed = lock.withLock { () -> Bool in
            if closed { rejected += 1 }
            return closed
        }
        guard !isClosed else { return }
        guard port.isTraceEnabled else {
            lock.withLock { ignored += 1 }
            return
        }
        startIfNeeded()
        // Counted before the yield, so a drain that wins the race never sees `delivered` ahead of
        // `accepted`.
        lock.withLock { accepted += 1 }
        if case .dropped = continuation.yield(observation) {
            lock.withLock {
                accepted -= 1
                shedCount += 1
                unreportedShed += 1
            }
        }
    }

    /// Stop accepting; what is queued is still delivered.
    public func close() {
        lock.withLock { closed = true }
        continuation.finish()
    }

    /// Waits until everything accepted so far has reached the port, and any shed count has been
    /// reported. For tests and shutdown.
    public func quiesce() async {
        for _ in 0..<5_000 {
            let settled = lock.withLock { accepted == deliveredCount }
            if settled { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        reportShed()
    }

    private func startIfNeeded() {
        let claim = lock.withLock { () -> Bool in
            guard !started else { return false }
            started = true
            return true
        }
        guard claim else { return }
        let stream = self.stream
        let task = Task { [weak self] in
            for await observation in stream {
                guard let self else { return }
                self.deliver(observation)
            }
        }
        lock.withLock { drain = task }
    }

    private func deliver(_ observation: HydrangeaTraceObservation) {
        reportShed()
        port.ingest([observation])
        lock.withLock { deliveredCount += 1 }
    }

    /// Hands the port a `loss` for what was shed since the last report.
    private func reportShed() {
        let count = lock.withLock { () -> UInt64 in
            defer { unreportedShed = 0 }
            return unreportedShed
        }
        guard count > 0 else { return }
        port.ingest([.loss(
            sessionIDs: [], source: .kernel, reason: .deliverySink, count: count, atMs: nowMs())])
    }
}
