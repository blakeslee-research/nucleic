import Foundation
import HydrangeaProtocol

// MARK: - Producer seam

/// What a producer is told when a remote opens a live view (docs/REMOTE_LIVE_VIEWS.md §4). The
/// mux has already checked the namespace grammar and the per-connection view cap; everything
/// else — whether the namespace is served, whether `peer.grantedScope` clears its floor, whether
/// `sessionID` exists — is the producer's to decide, answered by throwing `LiveViewTerminated`.
public struct SyncLiveViewRequest: Sendable {
    public let viewID: String
    public let namespace: String
    public let sessionID: SessionID?
    public let params: JSONValue
    public let resume: LiveViewResume?
    /// Opened as a prefetch: produce nothing until `setPaused(false)`.
    public let paused: Bool
    public let peer: SyncAppMessagePeer
    /// The path at open. Later changes arrive through `pathChanged(_:)`.
    public let path: LiveViewPath

    public init(
        viewID: String, namespace: String, sessionID: SessionID?, params: JSONValue,
        resume: LiveViewResume?, paused: Bool, peer: SyncAppMessagePeer, path: LiveViewPath
    ) {
        self.viewID = viewID
        self.namespace = namespace
        self.sessionID = sessionID
        self.params = params
        self.resume = resume
        self.paused = paused
        self.peer = peer
        self.path = path
    }
}

/// One open view's producer. The mux calls it from its own tasks, never under its lock, and
/// serializes `update`/`setPaused`/`handleInput` per view in arrival order. A producer emits
/// through the `SyncLiveViewSink` it was opened with, from any thread.
public protocol SyncLiveViewProducer: AnyObject, Sendable {
    func update(params: JSONValue) async
    func setPaused(_ paused: Bool) async
    /// Apply one input. Throwing rejects it: the client receives an `event` frame
    /// `{"inputRejected": inputSeq, "reason": …}`, the reason being a thrown
    /// `LiveViewTerminated`'s raw reason or `"failed"`.
    func handleInput(_ input: LiveViewInput) async throws
    /// The mux discarded queued `append` frames and drops every further one until the next
    /// `replace`. Send a fresh snapshot.
    func resync() async
    /// The connection's path class or budget changed; pick a tier for it.
    func pathChanged(_ path: LiveViewPath) async
    /// The view is gone — closed, replaced, or its connection dropped. Release everything.
    func cancel() async
}

extension SyncLiveViewProducer {
    public func update(params: JSONValue) async {}
    public func setPaused(_ paused: Bool) async {}
    public func handleInput(_ input: LiveViewInput) async throws {
        throw LiveViewTerminated(reason: .unsupported)
    }
    public func pathChanged(_ path: LiveViewPath) async {}
}

/// A producer's handle onto its view. Every method is safe from any thread and cheap enough to
/// call per output chunk; once the view is gone each is a no-op.
public final class SyncLiveViewSink: @unchecked Sendable {
    private weak var mux: LiveViewMux?
    public let viewID: String
    private let generation: UInt64

    fileprivate init(mux: LiveViewMux, viewID: String, generation: UInt64) {
        self.mux = mux
        self.viewID = viewID
        self.generation = generation
    }

    /// Queue a frame. Returns the seq it was assigned, or nil when it was not queued: the view is
    /// gone, or it is an `append` the mux is discarding until the producer's next `replace`.
    /// A blob over `LiveViewLimits.maxFrameBlobBytes` or an over-long epoch closes the view.
    @discardableResult
    public func emit(
        epoch: String, mode: LiveViewFrameMode, body: JSONValue = .null, blob: Data? = nil
    ) -> UInt64? {
        mux?.emit(
            viewID: viewID, generation: generation, epoch: epoch, mode: mode, body: body,
            blob: blob)
    }

    /// Whether another frame would only queue: paused, window full, or the byte budget spent. A
    /// producer with expensive frames (a screen capture) checks this before producing one.
    public var isCongested: Bool {
        mux?.isCongested(viewID: viewID, generation: generation) ?? true
    }

    /// Suspends until the view is uncongested or gone. Cancellation-safe.
    public func waitForCredit() async {
        await mux?.waitForCredit(viewID: viewID, generation: generation)
    }

    public var path: LiveViewPath { mux?.path ?? .lan }

    public var isOpen: Bool { mux?.isOpen(viewID: viewID, generation: generation) ?? false }

    /// End the view from the producer's side. Frames already queued are delivered first, whatever
    /// the credit, so a one-shot view's answer is never cut off by its own close.
    public func finish(_ reason: LiveViewCloseReason = .complete) {
        mux?.finish(viewID: viewID, generation: generation, reason: reason)
    }
}

// MARK: - Mux

/// Per-connection live-view scheduler (docs/REMOTE_LIVE_VIEWS.md §4.4). It owns credit, frame
/// coalescing, batching, and the byte budget, so a producer only ever emits.
///
/// Lock-based rather than an actor because the sink is called synchronously from producer
/// threads (a pty read loop, a capture callback). No producer is ever called under the lock, and
/// every outbound message goes through one serial stream, which is what guarantees a view's
/// `viewClosed` follows its last frame.
final class LiveViewMux: @unchecked Sendable {
    typealias Opener = @Sendable (SyncLiveViewRequest, SyncLiveViewSink) async throws
        -> any SyncLiveViewProducer

    struct Tuning: Sendable {
        var localTick: Duration = .milliseconds(50)
        var relayedTick: Duration = .milliseconds(200)
        /// Queued `append` bytes per view past which the run is discarded for a resync.
        var localAppendCap = LiveViewAppendCaps.standard.local
        var relayedAppendCap = LiveViewAppendCaps.standard.relayed
        /// Namespaces whose views use their own caps instead (internal sizes only; the window
        /// stays `LiveViewLimits.windowRange`). The workspace lease channel carries build output
        /// and stdin in bulk (OPT-0.7.6).
        var namespaceAppendCaps: [String: LiveViewAppendCaps] = [
            WorkspaceLeaseChannel.namespace: .workspaceLease,
        ]
        /// Queued bytes across every view past which an emit flushes without waiting for a tick.
        var earlyFlushBytes = 512 * 1024
        /// A flush splits its frames into messages of about this size.
        var batchBytes = 1024 * 1024

        static let standard = Tuning()
    }

    private enum Operation {
        case update(params: JSONValue?, paused: Bool?)
        case input(LiveViewInput)
    }

    /// Guarded by the mux's lock; `@unchecked` so the open task can carry it back to `attach`.
    private final class View: @unchecked Sendable {
        let viewID: String
        let generation: UInt64
        var producer: (any SyncLiveViewProducer)?
        var window: Int
        var paused: Bool
        var nextSeq: UInt64
        var pending: [LiveViewFrame] = []
        var pendingAppendBytes = 0
        /// Seqs sent and not yet acked, ascending.
        var inFlight: [UInt64] = []
        var awaitingReplace = false
        /// An overflow happened before the producer was attached; resync it on attach.
        var resyncOwed = false
        var operations: [Operation] = []
        var queuedInputs = 0
        var operationsRunning = false
        var lastInputSeq: UInt64 = 0
        var lastEpoch = ""
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        /// The namespace's own append caps (`Tuning.namespaceAppendCaps`); nil = the mux's.
        var appendCaps: LiveViewAppendCaps?

        init(viewID: String, generation: UInt64, window: Int, paused: Bool, firstSeq: UInt64) {
            self.viewID = viewID
            self.generation = generation
            self.window = window
            self.paused = paused
            self.nextSeq = firstSeq
        }

        var pendingBytes: Int { pending.reduce(0) { $0 + $1.approximateByteCount } }
    }

    private let peer: SyncAppMessagePeer
    private let tuning: Tuning
    private let transport: @Sendable () -> SyncTransportHint?
    private let opener: Opener
    private let outbound: AsyncStream<HostMsg>.Continuation
    private let sender: Task<Void, Never>
    private let clock = ContinuousClock()

    private let lock = NSLock()
    private var views: [String: View] = [:]
    /// Open order, for round-robin fairness within a flush.
    private var order: [String] = []
    private var nextGeneration: UInt64 = 0
    private var currentPath: LiveViewPath
    private var tokens: Double
    private var lastRefill: ContinuousClock.Instant
    private var pump: Task<Void, Never>?
    /// When frames last went out. An emit into an idle mux a full tick after this flushes at
    /// once — a keystroke's echo pays no coalescing delay — while a burst still coalesces.
    private var lastFlush: ContinuousClock.Instant?
    private var isShutDown = false

    init(
        peer: SyncAppMessagePeer,
        tuning: Tuning = .standard,
        transport: @escaping @Sendable () -> SyncTransportHint?,
        opener: @escaping Opener,
        send: @escaping @Sendable (HostMsg) async -> Void
    ) {
        let channel = AsyncStream<HostMsg>.makeStream()
        self.peer = peer
        self.tuning = tuning
        self.transport = transport
        self.opener = opener
        self.outbound = channel.continuation
        self.sender = Task {
            for await message in channel.stream { await send(message) }
        }
        let path = LiveViewPath.forTransport(transport())
        self.currentPath = path
        self.tokens = Double(path.budgetBytesPerSecond ?? 0)
        self.lastRefill = clock.now
    }

    var path: LiveViewPath { lock.withLock { currentPath } }

    // MARK: Client verbs

    func open(_ request: LiveViewOpen) {
        // Nothing addressable to answer; an unaddressable open is simply not a view.
        guard !request.viewID.isEmpty,
              request.viewID.utf8.count <= LiveViewLimits.maxViewIDBytes
        else { return }
        var replies: [HostMsg] = []
        var displaced: (any SyncLiveViewProducer)?
        let opened = lock.withLock { () -> (View, SyncLiveViewRequest)? in
            guard !isShutDown else { return nil }
            if let old = removeViewLocked(request.viewID) {
                displaced = old
                replies.append(.viewClosed(LiveViewClosed(
                    viewID: request.viewID, reason: .replaced)))
            }
            guard SyncAppMessage.isValidNamespace(request.namespace) else {
                replies.append(.viewClosed(LiveViewClosed(
                    viewID: request.viewID, reason: .unsupported)))
                return nil
            }
            guard views.count < LiveViewLimits.maxViewsPerConnection else {
                replies.append(.viewClosed(LiveViewClosed(
                    viewID: request.viewID, reason: .tooManyViews)))
                return nil
            }
            nextGeneration += 1
            let window = min(
                max(request.window, LiveViewLimits.windowRange.lowerBound),
                LiveViewLimits.windowRange.upperBound)
            // A resumed view keeps counting where the client left off, so its positions stay
            // monotonic across the reconnect even when the producer starts a new epoch.
            let view = View(
                viewID: request.viewID, generation: nextGeneration, window: window,
                paused: request.paused, firstSeq: (request.resume?.afterSeq ?? 0) + 1)
            view.appendCaps = tuning.namespaceAppendCaps[request.namespace]
            views[request.viewID] = view
            order.append(request.viewID)
            return (view, SyncLiveViewRequest(
                viewID: request.viewID, namespace: request.namespace,
                sessionID: request.sessionID, params: request.params, resume: request.resume,
                paused: request.paused, peer: peer, path: currentPath))
        }
        for reply in replies { outbound.yield(reply) }
        if let displaced { Task { await displaced.cancel() } }
        guard let opened else { return }
        let (view, producerRequest) = opened

        let sink = SyncLiveViewSink(mux: self, viewID: view.viewID, generation: view.generation)
        let opener = self.opener
        Task { [weak self] in
            do {
                let producer = try await opener(producerRequest, sink)
                if self?.attach(producer, to: view) != true { await producer.cancel() }
            } catch {
                self?.end(view, reason: Self.closeReason(for: error), deliverPending: false)
            }
        }
    }

    func update(_ update: LiveViewUpdate) {
        lock.withLock {
            guard let view = views[update.viewID] else { return }
            if let paused = update.paused {
                view.paused = paused
                if !paused { wakeWaitersLocked(); ensurePumpLocked() }
            }
            guard update.paused != nil || update.params != nil else { return }
            view.operations.append(.update(params: update.params, paused: update.paused))
            startOperationsLocked(view)
        }
    }

    func input(_ input: LiveViewInput) {
        guard peer.grantedScope >= .control else {
            rejectInput(viewID: input.viewID, inputSeq: input.inputSeq, reason: "forbidden")
            return
        }
        guard (input.blob?.count ?? 0) <= LiveViewLimits.maxInputBlobBytes else {
            rejectInput(viewID: input.viewID, inputSeq: input.inputSeq, reason: "tooLarge")
            return
        }
        let busy = lock.withLock { () -> Bool in
            guard let view = views[input.viewID], input.inputSeq > view.lastInputSeq
            else { return false }
            guard view.queuedInputs < LiveViewLimits.maxPendingInputs else { return true }
            view.lastInputSeq = input.inputSeq
            view.queuedInputs += 1
            view.operations.append(.input(input))
            startOperationsLocked(view)
            return false
        }
        if busy { rejectInput(viewID: input.viewID, inputSeq: input.inputSeq, reason: "busy") }
    }

    func ack(_ ack: LiveViewAck) {
        lock.withLock {
            var released = false
            for item in ack.acks {
                guard let view = views[item.viewID] else { continue }
                if let cut = view.inFlight.firstIndex(where: { $0 > item.throughSeq }) {
                    view.inFlight.removeFirst(cut)
                } else {
                    view.inFlight.removeAll()
                }
                released = released || !view.pending.isEmpty
            }
            // Frames held for credit have already waited; send them rather than a tick later.
            if released { flushLocked() }
            wakeWaitersLocked()
            ensurePumpLocked()
        }
    }

    func close(_ close: LiveViewClose) {
        let producer = lock.withLock { removeViewLocked(close.viewID) }
        if let producer { Task { await producer.cancel() } }
    }

    /// The connection is gone: cancel every producer and stop sending.
    func shutdown() {
        let producers = lock.withLock { () -> [any SyncLiveViewProducer] in
            guard !isShutDown else { return [] }
            isShutDown = true
            pump?.cancel()
            pump = nil
            return order.compactMap { removeViewLocked($0) }
        }
        outbound.finish()
        for producer in producers { Task { await producer.cancel() } }
    }

    // MARK: Sink entry points

    fileprivate func emit(
        viewID: String, generation: UInt64, epoch: String, mode: LiveViewFrameMode,
        body: JSONValue, blob: Data?
    ) -> UInt64? {
        guard (blob?.count ?? 0) <= LiveViewLimits.maxFrameBlobBytes,
              epoch.utf8.count <= LiveViewLimits.maxEpochBytes
        else {
            terminate(viewID: viewID, generation: generation)
            return nil
        }
        var resync: (any SyncLiveViewProducer)?
        let seq = lock.withLock { () -> UInt64? in
            guard !isShutDown, let view = views[viewID], view.generation == generation
            else { return nil }
            if mode == .append, view.awaitingReplace { return nil }
            let frame = LiveViewFrame(
                viewID: viewID, seq: view.nextSeq, epoch: epoch, mode: mode, body: body,
                blob: blob)
            switch mode {
            case .replace:
                view.pending.removeAll { $0.mode != .event }
                view.pendingAppendBytes = 0
                view.awaitingReplace = false
            case .append:
                view.pendingAppendBytes += frame.approximateByteCount
                if view.pendingAppendBytes > appendCapLocked(view) {
                    view.pending.removeAll { $0.mode != .event }
                    view.pendingAppendBytes = 0
                    view.awaitingReplace = true
                    if let producer = view.producer { resync = producer } else {
                        view.resyncOwed = true
                    }
                    return nil
                }
            case .event:
                break
            }
            view.nextSeq += 1
            view.lastEpoch = epoch
            view.pending.append(frame)
            if pump == nil, lastFlush.map({ $0.duration(to: clock.now) >= tickLocked }) ?? true {
                flushLocked()
            } else if views.values.reduce(0, { $0 + $1.pendingBytes }) >= tuning.earlyFlushBytes {
                flushLocked()
            }
            ensurePumpLocked()
            return frame.seq
        }
        if let resync { Task { await resync.resync() } }
        return seq
    }

    fileprivate func isCongested(viewID: String, generation: UInt64) -> Bool {
        lock.withLock {
            guard let view = views[viewID], view.generation == generation else { return true }
            refillLocked()
            return isCongestedLocked(view)
        }
    }

    fileprivate func isOpen(viewID: String, generation: UInt64) -> Bool {
        lock.withLock { views[viewID]?.generation == generation && !isShutDown }
    }

    fileprivate func waitForCredit(viewID: String, generation: UInt64) async {
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    guard !Task.isCancelled, let view = views[viewID],
                          view.generation == generation
                    else { return true }
                    refillLocked()
                    guard isCongestedLocked(view) else { return true }
                    view.waiters[token] = continuation
                    // A spent budget refills only on a tick, so the pump must run for a waiter.
                    ensurePumpLocked()
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard let view = views[viewID], view.generation == generation else { return nil }
                return view.waiters.removeValue(forKey: token)
            }
            waiter?.resume()
        }
    }

    fileprivate func finish(viewID: String, generation: UInt64, reason: LiveViewCloseReason) {
        let view = lock.withLock { () -> View? in
            guard let view = views[viewID], view.generation == generation else { return nil }
            return view
        }
        guard let view else { return }
        end(view, reason: reason, deliverPending: true)
    }

    // MARK: Internals

    private func attach(_ producer: any SyncLiveViewProducer, to view: View) -> Bool {
        let resync = lock.withLock { () -> Bool? in
            guard !isShutDown, views[view.viewID] === view else { return nil }
            view.producer = producer
            let owed = view.resyncOwed
            view.resyncOwed = false
            startOperationsLocked(view)
            return owed
        }
        guard let resync else { return false }
        if resync { Task { await producer.resync() } }
        return true
    }

    /// Removes the view and answers `viewClosed`. A producer-initiated end delivers what it had
    /// queued first; every other end discards it.
    private func end(_ view: View, reason: LiveViewCloseReason, deliverPending: Bool) {
        let frames = lock.withLock { () -> [LiveViewFrame]? in
            guard views[view.viewID] === view else { return nil }
            let frames = deliverPending ? view.pending : []
            for frame in frames { spendLocked(frame.approximateByteCount) }
            _ = removeViewLocked(view.viewID)
            // Yielded under the lock so no concurrent flush can interleave between the view's
            // last frames and its close.
            for batch in batchesLocked(frames) { outbound.yield(.viewFrames(batch)) }
            outbound.yield(.viewClosed(LiveViewClosed(viewID: view.viewID, reason: reason)))
            return frames
        }
        guard frames != nil else { return }
        if !deliverPending, let producer = view.producer {
            Task { await producer.cancel() }
        }
    }

    private func terminate(viewID: String, generation: UInt64) {
        let view = lock.withLock { () -> View? in
            guard let view = views[viewID], view.generation == generation else { return nil }
            return view
        }
        if let view { end(view, reason: .error, deliverPending: false) }
    }

    private func rejectInput(viewID: String, inputSeq: UInt64, reason: String) {
        let (generation, epoch) = lock.withLock { () -> (UInt64?, String) in
            guard let view = views[viewID] else { return (nil, "") }
            return (view.generation, view.lastEpoch)
        }
        guard let generation else { return }
        _ = emit(
            viewID: viewID, generation: generation, epoch: epoch, mode: .event,
            body: ["inputRejected": .number(Double(inputSeq)), "reason": .string(reason)],
            blob: nil)
    }

    /// Removes a view and resumes its credit waiters. Returns its producer for the caller to
    /// cancel outside the lock.
    private func removeViewLocked(_ viewID: String) -> (any SyncLiveViewProducer)? {
        guard let view = views.removeValue(forKey: viewID) else { return nil }
        order.removeAll { $0 == viewID }
        for waiter in view.waiters.values { waiter.resume() }
        view.waiters.removeAll()
        view.pending.removeAll()
        view.operations.removeAll()
        return view.producer
    }

    private func startOperationsLocked(_ view: View) {
        guard let producer = view.producer, !view.operationsRunning, !view.operations.isEmpty
        else { return }
        view.operationsRunning = true
        Task { [weak self] in
            while let operation = self?.nextOperation(view) {
                switch operation {
                case .update(let params, let paused):
                    if let paused { await producer.setPaused(paused) }
                    if let params { await producer.update(params: params) }
                case .input(let input):
                    do {
                        try await producer.handleInput(input)
                    } catch {
                        let reason = (error as? LiveViewTerminated)?.reason?.rawValue ?? "failed"
                        self?.rejectInput(
                            viewID: input.viewID, inputSeq: input.inputSeq, reason: reason)
                    }
                }
            }
        }
    }

    private func nextOperation(_ view: View) -> Operation? {
        lock.withLock {
            guard views[view.viewID] === view, !view.operations.isEmpty else {
                view.operationsRunning = false
                return nil
            }
            let operation = view.operations.removeFirst()
            if case .input = operation { view.queuedInputs -= 1 }
            return operation
        }
    }

    private func appendCapLocked(_ view: View) -> Int {
        let relayed = currentPath.pathClass == .relayed
        if let caps = view.appendCaps { return relayed ? caps.relayed : caps.local }
        return relayed ? tuning.relayedAppendCap : tuning.localAppendCap
    }

    /// A view's append cap on the current path (tests).
    func appendCap(viewID: String) -> Int? {
        lock.withLock { views[viewID].map { appendCapLocked($0) } }
    }

    private var hasBudgetLocked: Bool {
        currentPath.budgetBytesPerSecond == nil || tokens > 0
    }

    private func isCongestedLocked(_ view: View) -> Bool {
        view.paused || view.inFlight.count + view.pending.count >= view.window
            || !hasBudgetLocked
    }

    private func refillLocked() {
        let now = clock.now
        defer { lastRefill = now }
        guard let budget = currentPath.budgetBytesPerSecond else { return }
        let elapsed = lastRefill.duration(to: now)
        let seconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
        // One second of budget is the burst ceiling; spending may run the bucket into debt.
        tokens = min(Double(budget), tokens + seconds * Double(budget))
    }

    private func spendLocked(_ bytes: Int) {
        guard currentPath.budgetBytesPerSecond != nil else { return }
        tokens -= Double(bytes)
    }

    /// Sends every frame credit and budget allow, one frame per view per round so a busy view
    /// cannot starve a quiet one. An `event` frame is not held back by the window.
    private func flushLocked() {
        refillLocked()
        var frames: [LiveViewFrame] = []
        var progressed = true
        rounds: while progressed {
            progressed = false
            for viewID in order {
                guard let view = views[viewID], !view.paused, let next = view.pending.first,
                      next.mode == .event || view.inFlight.count < view.window
                else { continue }
                guard hasBudgetLocked else { break rounds }
                view.pending.removeFirst()
                if next.mode == .append { view.pendingAppendBytes -= next.approximateByteCount }
                view.inFlight.append(next.seq)
                spendLocked(next.approximateByteCount)
                frames.append(next)
                progressed = true
            }
        }
        if !frames.isEmpty { lastFlush = clock.now }
        for batch in batchesLocked(frames) { outbound.yield(.viewFrames(batch)) }
        wakeWaitersLocked()
    }

    private func batchesLocked(_ frames: [LiveViewFrame]) -> [LiveViewFrameBatch] {
        var batches: [LiveViewFrameBatch] = []
        var current: [LiveViewFrame] = []
        var bytes = 0
        for frame in frames {
            if !current.isEmpty, bytes + frame.approximateByteCount > tuning.batchBytes {
                batches.append(LiveViewFrameBatch(frames: current))
                current = []
                bytes = 0
            }
            current.append(frame)
            bytes += frame.approximateByteCount
        }
        if !current.isEmpty { batches.append(LiveViewFrameBatch(frames: current)) }
        return batches
    }

    private func wakeWaitersLocked() {
        for view in views.values where !view.waiters.isEmpty && !isCongestedLocked(view) {
            for waiter in view.waiters.values { waiter.resume() }
            view.waiters.removeAll()
        }
    }

    /// Whether a tick would do anything: a frame it could send, or a waiter a refill could wake.
    private var needsTickLocked: Bool {
        views.values.contains { view in
            !view.waiters.isEmpty
                || (!view.paused && view.pending.contains {
                    $0.mode == .event || view.inFlight.count < view.window
                })
        }
    }

    private var tickLocked: Duration {
        currentPath.pathClass == .relayed ? tuning.relayedTick : tuning.localTick
    }

    private func ensurePumpLocked() {
        guard pump == nil, !isShutDown, needsTickLocked else { return }
        let delay = tickLocked
        pump = Task { [weak self] in
            var delay = delay
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let next = self?.tick() else { return }
                delay = next
            }
        }
    }

    /// One pump tick. Returns the next delay, or nil once idle — cleared under the same lock as
    /// the decision, so an emit racing the idle transition always restarts the pump.
    private func tick() -> Duration? {
        var changed: (LiveViewPath, [any SyncLiveViewProducer])?
        let next = lock.withLock { () -> Duration? in
            guard !isShutDown else { return nil }
            let path = LiveViewPath.forTransport(transport())
            if path != currentPath {
                refillLocked()
                let wasUnlimited = currentPath.budgetBytesPerSecond == nil
                currentPath = path
                if let budget = path.budgetBytesPerSecond {
                    tokens = wasUnlimited ? Double(budget) : min(tokens, Double(budget))
                }
                changed = (path, order.compactMap { views[$0]?.producer })
            }
            flushLocked()
            guard needsTickLocked else {
                pump = nil
                return nil
            }
            return tickLocked
        }
        if let changed {
            let (path, producers) = changed
            for producer in producers { Task { await producer.pathChanged(path) } }
        }
        return next
    }

    private static func closeReason(for error: any Error) -> LiveViewCloseReason {
        if let terminated = error as? LiveViewTerminated { return terminated.reason ?? .error }
        if let wire = error as? WireError {
            switch wire.code {
            case .unsupported: return .unsupported
            case .unauthorized: return .forbidden
            case .unknownSession: return .notFound
            default: return .error
            }
        }
        return .error
    }
}

/// Queued `append` bytes a view may hold per path class before the mux discards the run for a
/// resync (`LiveViewMux.Tuning`). Package-visible so a producer can size its frames to them: a
/// window of frames must stay under the cap, or a frame at it would re-overflow forever
/// (`HydrangeaLeaseGrantor.frameBytes(for:)`).
package struct LiveViewAppendCaps: Sendable, Equatable {
    package let local: Int
    package let relayed: Int

    package init(local: Int, relayed: Int) {
        self.local = local
        self.relayed = relayed
    }

    /// Every namespace without its own entry.
    package static let standard = LiveViewAppendCaps(local: 256 * 1024, relayed: 64 * 1024)
    /// The workspace lease channel (`WorkspaceLeaseChannel.namespace`; OPT-0.7.6, owner decision
    /// X-4 "internal sizes only").
    package static let workspaceLease = LiveViewAppendCaps(local: 1024 * 1024, relayed: 256 * 1024)
}
