import Foundation

/// The consuming side of a live view (docs/REMOTE_LIVE_VIEWS.md §4.5). Iterate `frames` once;
/// pulling a frame is what returns credit to the host, so a renderer that falls behind slows its
/// own view down rather than growing a buffer. Frames end normally when the host completes the
/// view or `close()` is called, and throw `LiveViewTerminated` for every other ending — with a
/// nil reason when the connection dropped.
public final class LiveView: @unchecked Sendable {
    public let viewID: String
    public let namespace: String

    private let client: SyncClient
    private let stream: AsyncThrowingStream<LiveViewFrame, any Error>
    private let lock = NSLock()
    private var consumed: LiveViewResume?

    init(
        viewID: String, namespace: String, client: SyncClient,
        stream: AsyncThrowingStream<LiveViewFrame, any Error>
    ) {
        self.viewID = viewID
        self.namespace = namespace
        self.client = client
        self.stream = stream
    }

    /// The view's frames, in seq order. Single-consumer: iterate it from one task only.
    public var frames: Frames { Frames(stream: stream, view: self) }

    /// The last frame the consumer pulled — what a re-open on a new connection passes as
    /// `resume` so a producer still holding the same epoch continues with deltas.
    public var resumePoint: LiveViewResume? {
        lock.lock(); defer { lock.unlock() }
        return consumed
    }

    /// Change the view's parameters or pause state; nil leaves a field unchanged. Pausing keeps
    /// the producer alive (a panel scrolled off screen) without it spending bandwidth.
    public func update(params: JSONValue? = nil, paused: Bool? = nil) async {
        await client.updateLiveView(viewID, params: params, paused: paused)
    }

    /// Send one input. Returns its `inputSeq`; a rejection arrives later as an `event` frame
    /// `{"inputRejected": inputSeq, "reason": …}`. Throws `LiveViewTerminated` when the view has
    /// already ended.
    @discardableResult
    public func send(_ body: JSONValue, blob: Data? = nil) async throws -> UInt64 {
        try await client.sendLiveViewInput(viewID, body: body, blob: blob)
    }

    /// Close the view. `frames` then finishes normally.
    public func close() async { await client.closeLiveView(viewID) }

    fileprivate func noteConsumed(_ frame: LiveViewFrame) async {
        recordConsumed(frame)
        await client.liveViewConsumed(viewID, seq: frame.seq)
    }

    private func recordConsumed(_ frame: LiveViewFrame) {
        lock.lock(); defer { lock.unlock() }
        consumed = LiveViewResume(epoch: frame.epoch, afterSeq: frame.seq)
    }

    public struct Frames: AsyncSequence, Sendable {
        public typealias Element = LiveViewFrame

        fileprivate let stream: AsyncThrowingStream<LiveViewFrame, any Error>
        fileprivate let view: LiveView

        public func makeAsyncIterator() -> Iterator {
            Iterator(base: stream.makeAsyncIterator(), view: view)
        }

        public struct Iterator: AsyncIteratorProtocol {
            fileprivate var base: AsyncThrowingStream<LiveViewFrame, any Error>.AsyncIterator
            fileprivate let view: LiveView

            public mutating func next() async throws -> LiveViewFrame? {
                guard let frame = try await base.next() else { return nil }
                await view.noteConsumed(frame)
                return frame
            }
        }
    }
}

/// Client-side bookkeeping for one connection's views. Confined to the owning `SyncClient`.
final class LiveViewClientTable {
    struct Entry {
        let continuation: AsyncThrowingStream<LiveViewFrame, any Error>.Continuation
        let window: Int
        var nextInputSeq: UInt64 = 1
        /// Frames pulled since the last ack went out, and the highest seq among them.
        var unacked = 0
        var ackThrough: UInt64 = 0
    }

    /// Acks are coalesced for this long, or until half a view's window has been pulled.
    static let ackDelay = Duration.milliseconds(50)

    let clientReceives: Bool
    /// From the current Welcome.
    var hostServes = false
    var entries: [String: Entry] = [:]
    var ackFlushScheduled = false

    init(clientReceives: Bool) { self.clientReceives = clientReceives }
}

extension SyncClient {
    /// Open a live view. Throws `WireError(.unsupported)` unless this client advertised
    /// `canReceiveLiveViews` and the host's Welcome advertised `canServeLiveViews`. The view ID is
    /// minted here and never reused, so a late frame or close for an earlier view can never be
    /// mistaken for this one.
    public func openView(
        namespace: String, sessionID: SessionID? = nil, params: JSONValue = .null,
        resume: LiveViewResume? = nil, window: Int = 4, paused: Bool = false
    ) throws -> LiveView {
        guard liveViews.clientReceives, liveViews.hostServes else {
            throw WireError(code: .unsupported, message: "live views not negotiated")
        }
        let window = min(
            max(window, LiveViewLimits.windowRange.lowerBound),
            LiveViewLimits.windowRange.upperBound)
        let viewID = UUID().uuidString.lowercased()
        let (stream, continuation) = AsyncThrowingStream<LiveViewFrame, any Error>.makeStream()
        continuation.onTermination = { [weak self] termination in
            // A consumer that stops iterating closes the view; a finish we caused already has.
            guard case .cancelled = termination else { return }
            Task { await self?.closeLiveView(viewID) }
        }
        liveViews.entries[viewID] = LiveViewClientTable.Entry(
            continuation: continuation, window: window)
        send(.viewOpen(LiveViewOpen(
            viewID: viewID, namespace: namespace, sessionID: sessionID, params: params,
            resume: resume, window: window, paused: paused)))
        return LiveView(viewID: viewID, namespace: namespace, client: self, stream: stream)
    }

    func updateLiveView(_ viewID: String, params: JSONValue?, paused: Bool?) {
        guard liveViews.entries[viewID] != nil, params != nil || paused != nil else { return }
        send(.viewUpdate(LiveViewUpdate(viewID: viewID, params: params, paused: paused)))
    }

    func sendLiveViewInput(_ viewID: String, body: JSONValue, blob: Data?) throws -> UInt64 {
        guard var entry = liveViews.entries[viewID] else {
            throw LiveViewTerminated(reason: nil)
        }
        if let blob, blob.count > LiveViewLimits.maxInputBlobBytes {
            throw WireError(code: .malformed, message: "live-view input blob too large")
        }
        let seq = entry.nextInputSeq
        entry.nextInputSeq += 1
        liveViews.entries[viewID] = entry
        send(.viewInput(LiveViewInput(viewID: viewID, inputSeq: seq, body: body, blob: blob)))
        return seq
    }

    func closeLiveView(_ viewID: String) {
        guard let entry = liveViews.entries.removeValue(forKey: viewID) else { return }
        send(.viewClose(LiveViewClose(viewID: viewID)))
        entry.continuation.finish()
    }

    func liveViewConsumed(_ viewID: String, seq: UInt64) {
        guard var entry = liveViews.entries[viewID] else { return }
        entry.unacked += 1
        entry.ackThrough = max(entry.ackThrough, seq)
        liveViews.entries[viewID] = entry
        if entry.unacked >= max(1, entry.window / 2) {
            flushLiveViewAcks()
        } else if !liveViews.ackFlushScheduled {
            liveViews.ackFlushScheduled = true
            Task { [weak self] in
                try? await Task.sleep(for: LiveViewClientTable.ackDelay)
                await self?.flushLiveViewAcks()
            }
        }
    }

    /// One `viewAck` for every view with pulled-but-unacked frames.
    func flushLiveViewAcks() {
        liveViews.ackFlushScheduled = false
        var items: [LiveViewAck.Item] = []
        for (viewID, var entry) in liveViews.entries where entry.unacked > 0 {
            items.append(LiveViewAck.Item(viewID: viewID, throughSeq: entry.ackThrough))
            entry.unacked = 0
            liveViews.entries[viewID] = entry
        }
        guard !items.isEmpty else { return }
        send(.viewAck(LiveViewAck(acks: items)))
    }

    func deliverLiveViewFrames(_ batch: LiveViewFrameBatch) {
        // A frame for a view closed here is dropped: its credit dies with the view.
        for frame in batch.frames {
            liveViews.entries[frame.viewID]?.continuation.yield(frame)
        }
    }

    func liveViewClosed(_ closed: LiveViewClosed) {
        // IDs are never reused, so `.replaced` can only name a view this client already dropped.
        guard closed.reason != .replaced,
              let entry = liveViews.entries.removeValue(forKey: closed.viewID)
        else { return }
        if closed.reason == .complete {
            entry.continuation.finish()
        } else {
            entry.continuation.finish(throwing: LiveViewTerminated(reason: closed.reason))
        }
    }

    /// The connection ended: every view ends with it.
    func finishLiveViews() {
        let entries = liveViews.entries
        liveViews.entries.removeAll()
        liveViews.hostServes = false
        for entry in entries.values {
            entry.continuation.finish(throwing: LiveViewTerminated(reason: nil))
        }
    }
}
