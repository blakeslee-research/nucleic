import Foundation
import HydrangeaProtocol

#if canImport(os)
import os
#endif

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
        /// Platform events within one storm (no gap of `stormQuiet`) before it is reported, once,
        /// when it ends: `treewatch: storm <n> events in <s> s, coalesced to <m> roots`.
        public var stormThreshold = 2000
        public var stormQuiet: TimeInterval = 2
        /// The coalescing window while a storm is on, so a build's churn reaches subscribers as
        /// a few batches rather than one every `window`.
        public var stormWindow: TimeInterval = 0.25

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
    private let stormLog: @Sendable (String) -> Void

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
    /// The storm in progress: events seen, when it began and last grew, and the roots they
    /// collapse to (an excluded directory's path, else the event's parent directory).
    private var stormEvents = 0
    private var stormFirstAt: UInt64 = 0
    private var stormLastAt: UInt64 = 0
    private var stormRoots = Set<String>()
    private var stormCheckArmed = false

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
        now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        stormLog: @escaping @Sendable (String) -> Void = HydrangeaTreeWatchRegistry.logStorm
    ) {
        self.backend = backend
        self.configuration = configuration
        self.queue = queue
        self.scheduler = scheduler
        self.report = report
        self.now = now
        self.stormLog = stormLog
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
    private func route(_ allEvents: [HydrangeaTreeWatchEvent], from stream: Stream) {
        let started = now()
        // Events the replica announced as its own writes are dropped before anything counts them.
        let events = droppingSelfWrites(allEvents, root: stream.root, at: started)
        guard !events.isEmpty else { return }
        counters.events += events.count
        noteStorm(events: events.count, at: started)
        let cap = configuration.maxBufferedPaths
        for event in events {
            if event.isRescan {
                for route in stream.routes { route.subscriber.markRescan() }
                continue
            }
            let path = event.path
            guard !path.isEmpty, !HydrangeaTreeWatchPath.isGitInternal(path) else { continue }
            // Build and package output (`.build`, `node_modules`, ...) is dropped here, before
            // any subscriber buffers it: one scan of the path, and a scan per route only when a
            // component matched (the match may lie in the subscriber's own root).
            let excludedEnd = Self.excludedDirectoryEnd(in: path)
            if let excludedEnd, stormRoots.count < Self.maxStormRoots {
                stormRoots.insert(String(Substring(path.utf8.prefix(excludedEnd))))
            }
            for route in stream.routes {
                guard let relative = HydrangeaTreeWatchPath.strip(route.prefix, from: path) else {
                    continue
                }
                if excludedEnd != nil, Self.excludedDirectoryEnd(in: relative) != nil { continue }
                if excludedEnd == nil, stormRoots.count < Self.maxStormRoots {
                    stormRoots.insert(Self.parentDirectory(of: relative))
                }
                route.subscriber.buffer(relative, event.hint, cap: cap)
            }
        }
        if !flushArmed, stream.routes.contains(where: { $0.subscriber.hasPending }) {
            flushArmed = true
            let storming = stormEvents >= configuration.stormThreshold
            let delay = storming ? max(configuration.window, configuration.stormWindow) : configuration.window
            scheduler(delay) { [weak self] in self?.flush() }
        }
        settle(since: started)
    }

    // MARK: - Self-writes

    /// Absolute paths a lane replica announced it is about to write, with when each announcement
    /// lapses (uptime nanoseconds). Guarded by `selfWriteLock`, not `queue`, so an announcement
    /// made before a write is in force before any event that write causes is routed.
    private let selfWriteLock = NSLock()
    private var selfWrites: [String: UInt64] = [:]
    /// Canary 1039: directories (absolute) in which an entry named with the announcer's temporary
    /// prefix is the announcer's own until the time held, and that prefix (`expectSelfWrites`'s
    /// `temporaryPrefix`; a replica writes each file through `<dir>/.lane-<uuid>` and a rename).
    private var selfWriteTempDirectories: [String: (until: UInt64, prefix: String)] = [:]
    private var selfWritesDropped = 0
    /// Announced paths held at most; beyond it announcements are ignored (events count as usual).
    static let maxSelfWrites = 1 << 20

    /// Announces that the caller is about to write `paths` (relative to `root`, `/`-separated):
    /// events for those paths and the directories above them, until `duration` passes, are the
    /// caller's own and are dropped here, so a replica's reset of a large tree is neither counted
    /// as a storm nor re-captured. A write by anyone else to a path not announced still counts;
    /// the same path inside the window is taken to be the announcer's.
    ///
    /// Canary 1039, `temporaryPrefix`: the caller writes each path through a temporary entry
    /// beside it whose name starts with the prefix, then renames it into place (a lane replica's
    /// `.lane-<uuid>`, `LaneReplica.temporaryPrefix`). Such an entry directly inside the directory
    /// of an announced path (the root included, for a path at the top) is the caller's too for
    /// the same window; any other name there still counts.
    public func expectSelfWrites(
        root: String, paths: [String], for duration: TimeInterval, temporaryPrefix: String? = nil
    ) {
        let root = HydrangeaTreeWatchPath.trimmed(root)
        let at = now()
        let until = at &+ UInt64(max(0, duration) * 1_000_000_000)
        let prefix = temporaryPrefix.flatMap { $0.isEmpty ? nil : $0 }
        selfWriteLock.withLock {
            if selfWrites.count > 0 { selfWrites = selfWrites.filter { $0.value > at } }
            if selfWriteTempDirectories.count > 0 {
                selfWriteTempDirectories = selfWriteTempDirectories.filter { $0.value.until > at }
            }
            for path in paths where !path.isEmpty {
                if let prefix, selfWriteTempDirectories.count < Self.maxSelfWrites {
                    let directory = path.utf8.lastIndex(of: UInt8(ascii: "/"))
                        .map { Self.absolute(root, String(Substring(path.utf8[..<$0]))) } ?? root
                    if (selfWriteTempDirectories[directory]?.until ?? 0) < until {
                        selfWriteTempDirectories[directory] = (until, prefix)
                    }
                }
                var current = path
                while selfWrites.count < Self.maxSelfWrites {
                    let absolute = Self.absolute(root, current)
                    if let held = selfWrites[absolute], held >= until { break }
                    selfWrites[absolute] = until
                    guard let slash = current.utf8.lastIndex(of: UInt8(ascii: "/")) else { break }
                    current = String(Substring(current.utf8[..<slash]))
                }
            }
        }
    }

    /// Whether `absolute` is a temporary entry (`expectSelfWrites`'s `temporaryPrefix`) directly
    /// inside a directory announced at `at`. Under `selfWriteLock`.
    private func isAnnouncedTemporary(_ absolute: String, at: UInt64) -> Bool {
        guard !selfWriteTempDirectories.isEmpty,
            let slash = absolute.utf8.lastIndex(of: UInt8(ascii: "/"))
        else { return false }
        let name = Substring(absolute.utf8[absolute.utf8.index(after: slash)...])
        let parent = slash == absolute.utf8.startIndex ? "/" : String(Substring(absolute.utf8[..<slash]))
        guard let held = selfWriteTempDirectories[parent], held.until > at else { return false }
        return name.hasPrefix(held.prefix)
    }

    /// Events dropped as announced self-writes since the registry began.
    public var selfWritesDroppedCount: Int { selfWriteLock.withLock { selfWritesDropped } }

    private static func absolute(_ root: String, _ relative: String) -> String {
        root.isEmpty || root == "/" ? "/" + relative : root + "/" + relative
    }

    private func droppingSelfWrites(
        _ events: [HydrangeaTreeWatchEvent], root: String, at: UInt64
    ) -> [HydrangeaTreeWatchEvent] {
        selfWriteLock.lock()
        defer { selfWriteLock.unlock() }
        guard !selfWrites.isEmpty || !selfWriteTempDirectories.isEmpty else { return events }
        let kept = events.filter { event in
            if event.isRescan || event.path.isEmpty { return true }
            let absolute = Self.absolute(root, event.path)
            guard let until = selfWrites[absolute], until > at else {
                return !isAnnouncedTemporary(absolute, at: at)
            }
            return false
        }
        selfWritesDropped += events.count - kept.count
        return kept
    }

    // MARK: - Storms and excluded directories

    /// Roots one storm remembers at most (the count it reports stops growing there).
    static let maxStormRoots = 4096

    /// Counts `events` into the storm in progress and, once it reaches `stormThreshold` (not
    /// before: ordinary activity schedules nothing), arms the check that ends it.
    private func noteStorm(events: Int, at: UInt64) {
        // A gap of `stormQuiet` since the last event starts a new storm (the check that would end
        // the old one is only armed once it reached the threshold).
        if stormEvents > 0, !stormCheckArmed,
            Double(at &- stormLastAt) / 1_000_000_000 >= configuration.stormQuiet
        {
            stormEvents = 0
            stormRoots.removeAll(keepingCapacity: true)
        }
        if stormEvents == 0 { stormFirstAt = at }
        stormEvents += events
        stormLastAt = at
        guard !stormCheckArmed, stormEvents >= configuration.stormThreshold else { return }
        stormCheckArmed = true
        scheduler(configuration.stormQuiet) { [weak self] in self?.endStormIfQuiet() }
    }

    /// Ends the storm once `stormQuiet` passed without an event, logging it once if it reached
    /// `stormThreshold`; otherwise checks again when the quiet would be up.
    func endStormIfQuiet() {
        stormCheckArmed = false
        guard stormEvents > 0 else { return }
        let idle = Double(now() &- stormLastAt) / 1_000_000_000
        if idle < configuration.stormQuiet {
            stormCheckArmed = true
            scheduler(configuration.stormQuiet - idle) { [weak self] in self?.endStormIfQuiet() }
            return
        }
        if stormEvents >= configuration.stormThreshold {
            let seconds = Double(stormLastAt &- stormFirstAt) / 1_000_000_000
            stormLog(
                "treewatch: storm \(stormEvents) events in \(String(format: "%.1f", seconds)) s, "
                    + "coalesced to \(stormRoots.count) roots")
        }
        stormEvents = 0
        stormRoots.removeAll(keepingCapacity: false)
    }

    static func logStorm(_ line: String) {
        #if canImport(os)
        Logger(subsystem: "com.nucleic", category: "tree-watch").notice("\(line, privacy: .public)")
        #else
        print(line)
        #endif
    }

    private static func parentDirectory(of path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "" }
        return String(Substring(path.utf8[..<slash]))
    }

    private static let excludedNames: [[UInt8]] = [
        ".git", ".build", "node_modules", ".swiftpm", "DerivedData",
    ].map { Array($0.utf8) }

    /// The byte offset where the first `/`-separated component of `path` that is a build or VCS
    /// directory name (`.git`, `.build`, `node_modules`, `.swiftpm`, `DerivedData`) ends; nil
    /// when no component is one. One pass over the bytes, no allocation.
    static func excludedDirectoryEnd(in path: String) -> Int? {
        path.utf8.withContiguousStorageIfAvailable { scanExcluded($0) }
            ?? scanExcluded(Array(path.utf8))
    }

    private static func scanExcluded<C: RandomAccessCollection>(_ bytes: C) -> Int?
    where C.Element == UInt8, C.Index == Int {
        var start = bytes.startIndex
        let end = bytes.endIndex
        while start <= end {
            var stop = start
            while stop < end, bytes[stop] != UInt8(ascii: "/") { stop += 1 }
            let length = stop - start
            if length >= 4 {
                for name in excludedNames where name.count == length {
                    var same = true
                    for offset in 0..<length where bytes[start + offset] != name[offset] {
                        same = false
                        break
                    }
                    if same { return stop }
                }
            }
            start = stop + 1
        }
        return nil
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
