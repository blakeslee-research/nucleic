import Foundation
import HydrangeaProtocol

/// An in-memory lease channel with the live-view mux's delivery rules, for tests and drills of the
/// lease state machines without a mesh (C5 P2's fake transport; the node's fake mesh replaces it
/// from P3 on).
///
/// It keeps the rules the lossless-output contract depends on (HydrangeaMesh `LiveViewMux`):
/// frames get strictly increasing seqs; a credit window bounds frames delivered and not yet
/// acknowledged; queued `append` bytes past the cap discard every queued non-event frame and owe
/// the producer a resync; appends are then dropped until the next `replace`; a queued `replace`
/// discards every queued non-event frame before it; `event` frames are never dropped.
public struct WorkspaceLeaseLoopback: Sendable {
    /// The producer's epoch, carried on every frame (the grantor's boot instance).
    public private(set) var epoch: String
    public let window: Int
    /// Queued `append` bytes past which the queue is discarded for a resync.
    public let appendCapBytes: Int
    public private(set) var queued: [LiveViewFrame] = []
    /// Delivered, not yet acknowledged.
    public private(set) var inFlight: [UInt64] = []
    public private(set) var awaitingReplace = false
    /// Frames the mux discarded, in total (for assertions).
    public private(set) var discardedFrames = 0
    private var resyncOwed = false
    private var nextSeq: UInt64 = 1
    private var queuedAppendBytes = 0
    private var inputs: [LiveViewInput] = []
    private var nextInputSeq: UInt64 = 1
    private let viewID: String

    public init(
        epoch: String, window: Int = 4, appendCapBytes: Int = 1024 * 1024,
        viewID: String = "lease-channel"
    ) {
        self.epoch = epoch
        self.window = max(1, window)
        self.appendCapBytes = max(1, appendCapBytes)
        self.viewID = viewID
    }

    // MARK: - Producer (grantor)

    /// Whether another frame would only queue (the sink's `isCongested`: in flight plus queued at
    /// the window).
    public var isCongested: Bool { inFlight.count + queued.count >= window }

    /// Queue a frame, as `SyncLiveViewSink.emit` does. Returns its seq, or nil when it was dropped
    /// (an append while a `replace` is owed, or the append that overflowed the queue).
    @discardableResult
    public mutating func emit(
        _ event: WorkspaceLeaseEvent, mode: LiveViewFrameMode? = nil, blob: Data? = nil
    ) throws -> UInt64? {
        let mode = mode ?? event.frameMode
        if mode == .append, awaitingReplace { return nil }
        let frame = LiveViewFrame(
            viewID: viewID, seq: nextSeq, epoch: epoch, mode: mode, body: try event.body(),
            blob: blob)
        switch mode {
        case .replace:
            discardQueuedState()
            awaitingReplace = false
        case .append:
            queuedAppendBytes += frame.approximateByteCount
            if queuedAppendBytes > appendCapBytes {
                discardQueuedState()
                awaitingReplace = true
                resyncOwed = true
                discardedFrames += 1
                return nil
            }
        case .event:
            break
        }
        nextSeq += 1
        queued.append(frame)
        return frame.seq
    }

    /// Whether the mux asked the producer for a resync since the last call.
    public mutating func takeResync() -> Bool {
        defer { resyncOwed = false }
        return resyncOwed
    }

    // MARK: - Consumer (borrower)

    /// Deliver queued frames up to the credit window.
    public mutating func deliver() -> [LiveViewFrame] {
        let room = max(window - inFlight.count, 0)
        let batch = Array(queued.prefix(room))
        queued.removeFirst(batch.count)
        inFlight += batch.map(\.seq)
        queuedAppendBytes = queued.filter { $0.mode == .append }
            .reduce(0) { $0 + $1.approximateByteCount }
        return batch
    }

    /// The client's credit ack through `seq` (`LiveViewAck`).
    public mutating func acknowledge(throughSeq seq: UInt64) {
        inFlight.removeAll { $0 <= seq }
    }

    /// Send an input to the producer (`viewInput`).
    public mutating func send(_ input: WorkspaceLeaseInput, blob: Data? = nil) throws {
        inputs.append(LiveViewInput(
            viewID: viewID, inputSeq: nextInputSeq, body: try input.body(), blob: blob))
        nextInputSeq += 1
    }

    /// The inputs sent since the last call, in order.
    public mutating func takeInputs() -> [LiveViewInput] {
        defer { inputs = [] }
        return inputs
    }

    // MARK: - Faults

    /// The mux's overflow, forced: every queued non-event frame is discarded, appends are dropped
    /// until the next `replace`, and the producer owes a resync.
    public mutating func forceOverflow() {
        discardQueuedState()
        awaitingReplace = true
        resyncOwed = true
    }

    /// The connection dropped and the borrower re-opened with `resume`: undelivered frames and
    /// credit are gone. A new `epoch` is a restarted producer.
    public mutating func reopen(epoch: String) {
        discardedFrames += queued.count
        queued = []
        inFlight = []
        queuedAppendBytes = 0
        awaitingReplace = false
        resyncOwed = false
        self.epoch = epoch
    }

    private mutating func discardQueuedState() {
        let before = queued.count
        queued.removeAll { $0.mode != .event }
        discardedFrames += before - queued.count
        queuedAppendBytes = 0
    }
}
