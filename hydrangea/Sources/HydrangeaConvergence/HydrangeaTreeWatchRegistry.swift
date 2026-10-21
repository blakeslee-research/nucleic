import Foundation
import HydrangeaProtocol

/// The process's one view of every tree it watches (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md
/// §12). Convergence capture, served lanes and the app all subscribe here instead of each opening
/// its own platform stream, which is what saturated a 12-core Mac with 53 FSEvents threads in
/// Canary 0.10.1 (1019).
///
/// - **One stream per distinct root.** The registry watches the smallest set of roots that covers
///   every subscriber: a subscriber whose root lies inside a watched root is served from that
///   stream by path prefix, and a new broader root adopts the narrower streams (they run on for
///   `retireGrace` while the new one arms, so nothing in between is lost; duplicates coalesce). When
///   the broad subscriber leaves, the nested ones get their own streams back (after
///   `replanDelay`, so a teardown re-plans once).
/// - **One delivery queue.** Every platform stream delivers on `queue`, so routing, coalescing and
///   the stat run on one thread however many trees there are.
/// - **Coalescing before the stat.** An event is routed to each subscriber it falls under, `.git/`
///   and excluded prefixes dropped first, and kept in a per-subscriber set (one entry per path,
///   flags ORed). Nothing is stat'ed then: once `window` passes, each pending path is looked at
///   once and the subscriber gets one batch. A subscriber with more than `maxBufferedPaths`
///   pending paths has overflowed: its buffer is dropped and it gets one `.rescan` (a "burst"),
///   so it rescans rather than replays.
/// - **A bounded hand-off.** A subscriber's stream holds one batch; a batch that arrives while the
///   consumer still holds one is merged into it (`HydrangeaTreeChangeDelivery`).
///
/// A batch is never empty. A rescan batch is `[.rescan]` alone: consumers take the whole tree as
/// changed, so the paths beside it were never read.
public final class HydrangeaTreeWatchRegistry: HydrangeaTreeChangeSource, @unchecked Sendable {
    public struct Configuration: Sendable {
        /// How long events gather before a subscriber's batch is built (and its paths stat'ed).
        /// The node debounces on top (150 ms quiet, 1 s at most), so this only bounds the
        /// kernel-to-node delay together with the platform latency.
        public var window: TimeInterval = 0.05
        /// Pending paths one subscriber may hold before it gets a `.rescan` instead.
        public var maxBufferedPaths = HydrangeaTreeChangeDelivery.defaultMaxPaths
        /// How long an adopted or split stream keeps delivering after its replacement started.
        public var retireGrace: TimeInterval = 1
        /// How long after an unsubscribe the streams are re-planned, so a burst of unsubscribes
        /// re-plans once.
        public var replanDelay: TimeInterval = 0.25
        /// The shortest gap between two diagnostics reports; a new burst may report after
        /// `burstReportInterval`.
        public var reportInterval: TimeInterval = 60
        public var burstReportInterval: TimeInterval = 5

        public init() {}
    }

    /// What the registry holds and has done, for the log line and the next incident's evidence.
    public struct Diagnostics: Sendable, Equatable, CustomStringConvertible {
        /// Platform streams (one per distinct watched root), and those retiring after a replan.
        public var streams = 0
        public var retiringStreams = 0
        public var subscribers = 0
        /// Paths waiting for their window now, over every subscriber.
        public var bufferedPaths = 0
        /// Windows whose subscriber overflowed and got one `.rescan` instead of its paths.
        public var droppedBursts = 0
        /// Batches merged into one the consumer had not taken yet.
        public var coalescedBatches = 0
        /// Platform events received, batches delivered, and stats run.
        public var events = 0
        public var batches = 0
        public var stats = 0
        /// Time the delivery queue spent routing and flushing, in total and at most per call.
        public var busySeconds: Double = 0
        public var maxBusySeconds: Double = 0

        public init() {}

        public var description: String {
            "watchers=\(streams) retiring=\(retiringStreams) subscribers=\(subscribers) "
                + "buffered=\(bufferedPaths) bursts=\(droppedBursts) coalesced=\(coalescedBatches) "
                + "events=\(events) batches=\(batches) stats=\(stats) "
                + "busy=\(String(format: "%.3f", busySeconds))s "
                + "maxCall=\(String(format: "%.1f", maxBusySeconds * 1000))ms"
        }

        /// The counts a report is about (not the running totals), to skip unchanged reports.
        var shape: [Int] { [streams, retiringStreams, subscribers, droppedBursts] }
    }

    /// Runs `work` on the registry's queue after a delay. Injected by tests to drive windows by
    /// hand; the default is `queue.asyncAfter`.
    typealias Scheduler = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    public let backend: any HydrangeaTreeWatchBackend
    public let configuration: Configuration
    let queue: DispatchQueue
    private let scheduler: Scheduler
    private let report: (@Sendable (Diagnostics) -> Void)?
    private let now: @Sendable () -> UInt64

    // On `queue` only.
    private var subscribers: [UInt64: Subscriber] = [:]
    private var streams: [String: Stream] = [:]
    private var retiring: [UInt64: Stream] = [:]
    private var nextStreamID: UInt64 = 0
    private var flushArmed = false
    private var restreamArmed = false
    private var counters = Diagnostics()
    private var lastReportAt: UInt64?
    private var lastReported: Diagnostics?

    private let lock = NSLock()
    private var nextSubscriberID: UInt64 = 0
    private var published = Diagnostics()

    /// `report` is called on the delivery queue with fresh diagnostics after activity, at most once
    /// per `reportInterval` (sooner for a new burst), and only when the shape changed or a burst
    /// happened; keep it cheap (one log line).
    public convenience init(
        backend: any HydrangeaTreeWatchBackend, configuration: Configuration = Configuration(),
        report: (@Sendable (Diagnostics) -> Void)? = nil
    ) {
        let queue = DispatchQueue(label: "hydrangea.treewatch", qos: .utility)
        self.init(
            backend: backend, configuration: configuration, queue: queue,
            scheduler: { delay, work in queue.asyncAfter(deadline: .now() + delay, execute: work) },
            report: report)
    }

    init(
        backend: any HydrangeaTreeWatchBackend, configuration: Configuration,
        queue: DispatchQueue, scheduler: @escaping Scheduler,
        report: (@Sendable (Diagnostics) -> Void)? = nil,
        now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.backend = backend
        self.configuration = configuration
        self.queue = queue
        self.scheduler = scheduler
        self.report = report
        self.now = now
    }

    /// The latest diagnostics; readable from any thread without waiting on the queue.
    public var diagnostics: Diagnostics { lock.withLock { published } }

    // MARK: - HydrangeaTreeChangeSource

    public func changes(under root: String) -> AsyncStream<[HydrangeaTreeChange]> {
        changes(under: root, options: .default)
    }

    public func changes(
        under root: String, options: HydrangeaTreeWatchOptions
    ) -> AsyncStream<[HydrangeaTreeChange]> {
        let root = HydrangeaTreeWatchPath.trimmed(root)
        let (stream, continuation) = AsyncStream<[HydrangeaTreeChange]>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let id: UInt64 = lock.withLock {
            nextSubscriberID += 1
            return nextSubscriberID
        }
        let subscriber = Subscriber(
            id: id, root: root, options: options, continuation: continuation)
        queue.async { [self] in
            subscribers[id] = subscriber
            restream()
            reroute()
            settle(since: nil)
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.remove(id) }
        }
        return stream
    }

    // MARK: - Plan

    /// A subscriber leaves at once (nothing more reaches it, and the trees it kept out of others'
    /// streams are theirs again); the streams follow after `replanDelay`, so a teardown that
    /// removes a root and then its nested trees never opens the nested streams in between.
    private func remove(_ id: UInt64) {
        guard subscribers.removeValue(forKey: id) != nil else { return }
        reroute()
        if !restreamArmed {
            restreamArmed = true
            scheduler(configuration.replanDelay) { [weak self] in
                guard let self else { return }
                self.restreamArmed = false
                self.restream()
                self.reroute()
                self.settle(since: nil)
            }
        }
        settle(since: nil)
    }

    /// Brings the streams in line with the subscribers: one per root no other subscriber root
    /// contains. A stream no longer needed stops, or retires for `retireGrace` when another stream
    /// takes over its subscribers.
    private func restream() {
        let roots = Set(subscribers.values.map(\.root))
        let cover = roots.filter { root in
            !roots.contains { $0 != root && HydrangeaTreeWatchPath.isWithin(root, $0) }
        }
        for (root, stream) in streams where !cover.contains(root) {
            streams[root] = nil
            if roots.contains(where: { HydrangeaTreeWatchPath.isWithin($0, root) }) {
                // A broader stream took its subscribers, or a narrower one will: keep it until
                // the replacement is surely armed.
                retiring[stream.id] = stream
                let id = stream.id
                scheduler(configuration.retireGrace) { [weak self] in
                    guard let self, let gone = self.retiring.removeValue(forKey: id) else { return }
                    gone.stop()
                    self.settle(since: nil)
                }
            } else {
                stream.stop()
            }
        }
        for root in cover.sorted() where streams[root] == nil {
            if let revived = retiring.first(where: { $0.value.root == root }) {
                retiring[revived.key] = nil
                streams[root] = revived.value
                continue
            }
            nextStreamID += 1
            let stream = Stream(id: nextStreamID, root: root)
            streams[root] = stream
            stream.handle = backend.watch(root: root, on: queue) { [weak self, weak stream] events in
                guard let self, let stream, !stream.stopped else { return }
                self.route(events, from: stream)
            }
        }
    }

    /// Routes each subscriber from every live or retiring stream whose root holds it, and
    /// recomputes the nested trees each subscriber that asked leaves out.
    private func reroute() {
        let roots = Set(subscribers.values.map(\.root))
        let ordered = subscribers.values.sorted { $0.id < $1.id }
        for stream in Array(streams.values) + Array(retiring.values) {
            stream.routes = ordered.compactMap { subscriber in
                HydrangeaTreeWatchPath.strip(stream.root, from: subscriber.root).map {
                    Route(prefix: $0, subscriber: subscriber)
                }
            }
        }
        for subscriber in ordered {
            subscriber.nested = subscriber.options.excludesNestedWatches
                ? roots.compactMap { other in
                    guard other != subscriber.root,
                        let relative = HydrangeaTreeWatchPath.strip(subscriber.root, from: other),
                        !relative.isEmpty
                    else { return nil }
                    return relative
                }.sorted()
                : []
        }
    }

    // MARK: - Delivery

    /// One platform delivery: each event goes to every subscriber under it, filtered, into its
    /// pending set. No stat here.
    private func route(_ events: [HydrangeaTreeWatchEvent], from stream: Stream) {
        let started = now()
        counters.events += events.count
        let cap = configuration.maxBufferedPaths
        for event in events {
            if event.isRescan {
                for route in stream.routes { route.subscriber.markRescan() }
                continue
            }
            let path = event.path
            guard !path.isEmpty, !HydrangeaTreeWatchPath.isGitInternal(path) else { continue }
            for route in stream.routes {
                guard let relative = HydrangeaTreeWatchPath.strip(route.prefix, from: path) else {
                    continue
                }
                route.subscriber.buffer(relative, event.hint, cap: cap)
            }
        }
        if !flushArmed, stream.routes.contains(where: { $0.subscriber.hasPending }) {
            flushArmed = true
            scheduler(configuration.window) { [weak self] in self?.flush() }
        }
        settle(since: started)
    }

    /// Turns every subscriber's pending set into one batch: each path stat'ed once (only for a
    /// flags hint), an overflow or a lost-events report as one `.rescan`.
    func flush() {
        let started = now()
        flushArmed = false
        for subscriber in subscribers.values.sorted(by: { $0.id < $1.id }) where subscriber.hasPending {
            let batch: [HydrangeaTreeChange]
            if subscriber.overflowed {
                counters.droppedBursts += 1
                batch = [.rescan]
            } else if subscriber.rescan {
                batch = [.rescan]
            } else {
                let base = subscriber.root == "/" ? "" : subscriber.root
                batch = subscriber.order.map { path in
                    switch subscriber.pending[path]! {
                    case .kind(let kind):
                        return HydrangeaTreeChange(path: path, kind: kind)
                    case .flags(let flags):
                        counters.stats += 1
                        let exists = backend.itemExists(atPath: base + "/" + path)
                        return HydrangeaTreeChange(path: path, kind: flags.kind(exists: exists))
                    }
                }
            }
            subscriber.reset()
            counters.batches += 1
            switch HydrangeaTreeChangeDelivery.yield(
                batch, to: subscriber.continuation, maxPaths: configuration.maxBufferedPaths)
            {
            case .coalesced: counters.coalescedBatches += 1
            case .burst:
                counters.coalescedBatches += 1
                counters.droppedBursts += 1
            case .delivered, .terminated: break
            }
        }
        settle(since: started)
    }

    /// Accounts the queue's time and publishes the diagnostics, reporting when due.
    private func settle(since started: UInt64?) {
        let at = now()
        if let started {
            let seconds = Double(at &- started) / 1_000_000_000
            counters.busySeconds += seconds
            counters.maxBusySeconds = max(counters.maxBusySeconds, seconds)
        }
        counters.streams = streams.count
        counters.retiringStreams = retiring.count
        counters.subscribers = subscribers.count
        counters.bufferedPaths = subscribers.values.reduce(0) { $0 + $1.order.count }
        let snapshot = counters
        lock.withLock { published = snapshot }
        guard let report else { return }
        let elapsed = lastReportAt.map { Double(at &- $0) / 1_000_000_000 } ?? .infinity
        let newBurst = snapshot.droppedBursts > (lastReported?.droppedBursts ?? 0)
        let changed = snapshot.shape != lastReported?.shape
        guard (changed && elapsed >= configuration.reportInterval)
            || (newBurst && elapsed >= configuration.burstReportInterval)
            || lastReported == nil
        else { return }
        lastReportAt = at
        lastReported = snapshot
        report(snapshot)
    }

    // MARK: - State

    private struct Route {
        /// The subscriber's root relative to the stream's ("" when they are the same).
        let prefix: String
        let subscriber: Subscriber
    }

    private final class Stream: @unchecked Sendable {
        let id: UInt64
        let root: String
        var handle: (any HydrangeaTreeWatchHandle)?
        var routes: [Route] = []
        var stopped = false

        init(id: UInt64, root: String) {
            self.id = id
            self.root = root
        }

        func stop() {
            stopped = true
            routes = []
            handle?.cancel()
            handle = nil
        }
    }

    private final class Subscriber: @unchecked Sendable {
        let id: UInt64
        let root: String
        let options: HydrangeaTreeWatchOptions
        let continuation: AsyncStream<[HydrangeaTreeChange]>.Continuation
        /// Roots of other subscribers strictly inside this one, relative to it, when its options
        /// exclude nested watches.
        var nested: [String] = []
        var pending: [String: HydrangeaTreeWatchEvent.Hint] = [:]
        var order: [String] = []
        var rescan = false
        var overflowed = false

        init(
            id: UInt64, root: String, options: HydrangeaTreeWatchOptions,
            continuation: AsyncStream<[HydrangeaTreeChange]>.Continuation
        ) {
            self.id = id
            self.root = root
            self.options = options
            self.continuation = continuation
        }

        var hasPending: Bool { rescan || overflowed || !order.isEmpty }

        func markRescan() {
            rescan = true
            pending = [:]
            order = []
        }

        func buffer(_ path: String, _ hint: HydrangeaTreeWatchEvent.Hint, cap: Int) {
            guard !path.isEmpty, !rescan, !overflowed else { return }
            if options.excludes(path) { return }
            if nested.contains(where: { HydrangeaTreeWatchPath.isWithin(path, $0) && path != $0 }) {
                return
            }
            if let existing = pending[path] {
                pending[path] = existing.merged(with: hint)
                return
            }
            guard order.count < cap else {
                overflowed = true
                pending = [:]
                order = []
                return
            }
            pending[path] = hint
            order.append(path)
        }

        func reset() {
            pending = [:]
            order = []
            rescan = false
            overflowed = false
        }
    }
}
