import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol

/// The session-list fold, off the main actor.
///
/// `AppStore.projectionPublish` used to `await` the store snapshot and then call the synchronous
/// `NucleicProjectionEngine.fold` from its own main-actor continuation, so the whole-mesh fold —
/// 3,000 rows on the owner's Mac — ran on the main thread once per streaming batch (Canary 1022:
/// `projectionPublish` → `NucleicProjectionFold.fold` was 147 of ~930 busy main-thread samples).
/// This actor is now the only caller of `engine.fold`, so the engine's fold memo has one owner.
///
/// The caller captures every input on its own side — the store snapshot, this Mac's host id, the
/// viewer overlays and the worker token tallies, all `Sendable` values — and hands them over. The
/// actor reads nothing else: no app state, controllers, database, filesystem, live overlay store
/// or clock (the optional `Hooks.clock` times the work for logs; it never reaches the fold).
///
/// **One running job plus the newest pending one, never a backlog.** The fold itself runs on the
/// global executor (`perform` is `@concurrent`), so while it runs the actor is free to take new
/// requests. A request that arrives while a fold is running parks as `pending`; a newer one
/// displaces it, and the displaced caller gets `.superseded(by:)` straight away (an older one
/// arriving late is itself superseded by the pending one, never the other way). When the running
/// fold finishes it hands its turn to whatever is pending — the newest inputs, folded once.
///
/// **Unchanged inputs fold zero times.** A request whose fingerprint equals the last fold's gets
/// that fold's projection back (`Result.folded == false`) rather than a re-fold. Handing the
/// value back, not just "unchanged", is deliberate: the actor cannot see whether the caller
/// published or dropped its last result, so it never decides publication — it only answers
/// "here is the projection for these inputs", which is right either way.
///
/// **Publication is the caller's.** Each request carries a caller-issued generation; the caller
/// publishes a result only while that generation is still newer than what it last published and
/// its binding (local host id, rebind hold) still holds.
public actor NucleicProjectionFoldActor {
    /// Everything one fold reads, captured by the caller.
    public struct Inputs: Sendable {
        public let snapshot: HydrangeaProjectionSnapshot
        public let localHostID: String
        public let overlays: NucleicViewerOverlays
        public let workerTokenTallies: [NucleicProjectionSessionKey: Int]?

        public init(
            snapshot: HydrangeaProjectionSnapshot,
            localHostID: String,
            overlays: NucleicViewerOverlays = NucleicViewerOverlays(),
            workerTokenTallies: [NucleicProjectionSessionKey: Int]? = nil
        ) {
            self.snapshot = snapshot
            self.localHostID = localHostID
            self.overlays = overlays
            self.workerTokenTallies = workerTokenTallies
        }

        /// O(hosts + overlays): the store declines to advance a host whose rows did not change,
        /// so equal fingerprints mean an equal fold.
        public var fingerprint: Fingerprint {
            Fingerprint(
                revision: snapshot.revision,
                hostRevisions: Dictionary(
                    snapshot.hosts.map { ($0.id, $0.revision) },
                    uniquingKeysWith: { _, new in new }),
                localHostID: localHostID,
                overlays: overlays,
                workerTokenTallies: workerTokenTallies)
        }
    }

    /// The cheap-to-compare identity of one `Inputs` — the same shape as `AppStore`'s
    /// `ProjectionFoldInputs`, kept here so the actor can compare without the app target.
    public struct Fingerprint: Sendable, Equatable {
        public let revision: UInt64
        public let hostRevisions: [HydrangeaProjectionHostID: UInt64]
        public let localHostID: String
        public let overlays: NucleicViewerOverlays
        public let workerTokenTallies: [NucleicProjectionSessionKey: Int]?
    }

    public struct Result: Sendable {
        public let generation: UInt64
        public let projection: NucleicProjection
        public let fingerprint: Fingerprint
        /// False when the inputs matched the last fold and its projection was handed back.
        public let folded: Bool
        /// Requests displaced from `pending` since the previous result.
        public let coalesced: Int
        /// Whether the fold body ran on the main thread. Always false; logged so a regression
        /// shows up in the field rather than only in a sample.
        public let foldedOnMainThread: Bool
        /// From arrival at the actor to the start of this job (waiting behind a running fold).
        public let queueDuration: Duration?
        public let foldDuration: Duration?
    }

    public enum Outcome: Sendable {
        case result(Result)
        /// A newer request displaced this one before it started; its result covers these inputs.
        /// `by` is always greater than this request's generation, so a caller waiting for a
        /// generation at least its own to settle is woken by that newer request's result.
        case superseded(by: UInt64)

        public var result: Result? {
            if case .result(let result) = self { return result }
            return nil
        }
    }

    /// Running totals since `init`. Test and metrics accounting only.
    public struct Statistics: Sendable, Equatable {
        /// Folds actually performed.
        public var folds = 0
        /// Requests answered with the previous fold because their inputs were unchanged.
        public var reuses = 0
        /// Requests displaced from `pending` before they started.
        public var superseded = 0
        /// The most requests ever parked at once. One by construction.
        public var peakPending = 0
        /// The most folds ever running at once. One by construction.
        public var peakRunning = 0

        public init() {}
    }

    /// Instrumentation the caller injects. Neither reaches the fold's inputs.
    public struct Hooks: Sendable {
        /// Times queue and fold for the logs. Nil: durations are reported as nil.
        public var clock: (@Sendable () -> ContinuousClock.Instant)?
        /// Awaited just before a fold starts, off the actor — tests hold a fold "in flight" here.
        public var willFold: (@Sendable (_ generation: UInt64) async -> Void)?

        public init(
            clock: (@Sendable () -> ContinuousClock.Instant)? = nil,
            willFold: (@Sendable (_ generation: UInt64) async -> Void)? = nil
        ) {
            self.clock = clock
            self.willFold = willFold
        }
    }

    private enum Turn {
        case run
        case superseded(by: UInt64)
    }

    private struct Pending {
        let generation: UInt64
        let continuation: CheckedContinuation<Turn, Never>
    }

    private let engine: NucleicProjectionEngine
    private let workerTreeConstructionObserver: (@Sendable (NucleicProjectionSessionKey) -> Void)?
    private let hooks: Hooks
    private var running = false
    private var runningCount = 0
    private var pending: Pending?
    private var last: (fingerprint: Fingerprint, projection: NucleicProjection)?
    private var coalescedSinceResult = 0
    public private(set) var statistics = Statistics()

    /// `engine` is folded only from here; its memo carries each unchanged host from one fold to
    /// the next. The caller may keep its copy of the engine for content folding and for reading
    /// the memo's statistics, but must not call `fold(store:…)` on it.
    ///
    /// `workerTreeConstructionObserver` keeps the fold's construction-only semantics (it fires
    /// once per worker tree actually built, never for a memo hit) and must be `Sendable`: it runs
    /// on whichever thread the fold does, so any counter it keeps must be synchronized.
    public init(
        engine: NucleicProjectionEngine = NucleicProjectionEngine(),
        workerTreeConstructionObserver: (@Sendable (NucleicProjectionSessionKey) -> Void)? = nil,
        hooks: Hooks = Hooks()
    ) {
        self.engine = engine
        self.workerTreeConstructionObserver = workerTreeConstructionObserver
        self.hooks = hooks
    }

    /// The engine's memo, for statistics. Folding through it from outside breaks single ownership.
    public nonisolated var foldMemo: NucleicProjectionFoldMemo { engine.foldMemo }

    /// The generation parked behind the running fold, if any. Tests order arrivals by it.
    public var pendingGeneration: UInt64? { pending?.generation }

    /// Fold `inputs`, or hand back the last fold if they are unchanged. Returns `.superseded` when
    /// a newer request displaced this one while it waited behind a running fold.
    public func fold(_ inputs: Inputs, generation: UInt64) async -> Outcome {
        let arrivedAt = hooks.clock?()
        if running {
            // Arrival order is not issue order: actor jobs run by priority, so a request issued
            // earlier can arrive after a newer one has parked. It must not displace that one —
            // the newer caller would then wait on a generation nothing ever settles (a rebind's
            // staged fold, behind its publication hold, forever). The late, older request is the
            // one superseded, by the newer request whose result covers its inputs.
            if let newer = pending, newer.generation > generation {
                statistics.superseded += 1
                coalescedSinceResult += 1
                return .superseded(by: newer.generation)
            }
            if let displaced = pending {
                pending = nil
                statistics.superseded += 1
                coalescedSinceResult += 1
                displaced.continuation.resume(returning: .superseded(by: generation))
            }
            let turn = await withCheckedContinuation { continuation in
                pending = Pending(generation: generation, continuation: continuation)
                statistics.peakPending = max(statistics.peakPending, 1)
            }
            if case .superseded(let newer) = turn { return .superseded(by: newer) }
            // The finishing job handed its turn over without lowering `running`.
        } else {
            running = true
        }
        defer { handOff() }

        let startedAt = hooks.clock?()
        let queueDuration = arrivedAt.flatMap { arrived in startedAt.map { $0 - arrived } }
        let fingerprint = inputs.fingerprint
        let coalesced = coalescedSinceResult
        coalescedSinceResult = 0

        if let last, last.fingerprint == fingerprint {
            statistics.reuses += 1
            return .result(Result(
                generation: generation, projection: last.projection, fingerprint: fingerprint,
                folded: false, coalesced: coalesced, foldedOnMainThread: false,
                queueDuration: queueDuration, foldDuration: nil))
        }

        runningCount += 1
        statistics.peakRunning = max(statistics.peakRunning, runningCount)
        let performed = await Self.perform(
            inputs, generation: generation, engine: engine,
            observer: workerTreeConstructionObserver, hooks: hooks)
        runningCount -= 1
        statistics.folds += 1
        last = (fingerprint, performed.projection)
        return .result(Result(
            generation: generation, projection: performed.projection, fingerprint: fingerprint,
            folded: true, coalesced: coalesced, foldedOnMainThread: performed.onMainThread,
            queueDuration: queueDuration, foldDuration: performed.duration))
    }

    /// Give the turn to the newest pending request, or stand down.
    private func handOff() {
        if let next = pending {
            pending = nil
            next.continuation.resume(returning: .run)
        } else {
            running = false
        }
    }

    /// The fold itself, on the global executor — never on the caller's actor, and not on this
    /// one, so requests arriving meanwhile can displace each other in `pending`.
    @concurrent
    private nonisolated static func perform(
        _ inputs: Inputs,
        generation: UInt64,
        engine: NucleicProjectionEngine,
        observer: (@Sendable (NucleicProjectionSessionKey) -> Void)?,
        hooks: Hooks
    ) async -> (projection: NucleicProjection, onMainThread: Bool, duration: Duration?) {
        await hooks.willFold?(generation)
        let start = hooks.clock?()
        let onMainThread = currentlyOnMainThread()
        let projection = engine.fold(
            store: inputs.snapshot,
            localHostID: inputs.localHostID,
            overlays: inputs.overlays,
            workerTokenTallies: inputs.workerTokenTallies,
            workerTreeConstructionObserver: observer)
        let end = hooks.clock?()
        let duration = start.flatMap { start in end.map { $0 - start } }
        return (projection, onMainThread, duration)
    }

    /// `Thread.isMainThread` is unavailable from async contexts; a synchronous helper is the way
    /// to read it from the fold.
    private nonisolated static func currentlyOnMainThread() -> Bool {
        Thread.isMainThread
    }
}

// MARK: - Triggers and cadence

/// Why a fold was asked for. Streaming summary traffic is paced; everything a person is waiting
/// on publishes at once.
public enum NucleicProjectionFoldTrigger: String, Sendable, CaseIterable {
    /// A row-store change notification (local or peer); a streaming turn makes several a second.
    case storeChange = "store"
    /// A local `.sessionUpdated` that only moved streaming fields (title, seq, timestamps…).
    case summaryStream = "stream"
    /// A user action, or a broadcast that is not streaming traffic (list, settings…).
    case action = "action"
    /// An approval or question requested, resolved or answered, or a pending count moved.
    case approval = "approval"
    /// A turn completed or failed, a dashboard broadcast, or a peer chat finishing.
    case completion = "completion"
    /// The loopback rebinding to this Mac's real id.
    case rebind = "rebind"
    /// An awaitable broadcast waiting for its revision to be published.
    case waiter = "waiter"
    /// A direct `projectionPublish()` call.
    case explicit = "explicit"

    /// False only for streaming traffic, which waits out `NucleicProjectionFoldCadence`.
    public var flushesImmediately: Bool {
        switch self {
        case .storeChange, .summaryStream: false
        case .action, .approval, .completion, .rebind, .waiter, .explicit: true
        }
    }

    /// When two triggers coalesce into one fold, the one the log should name.
    public func merged(with other: NucleicProjectionFoldTrigger) -> NucleicProjectionFoldTrigger {
        if flushesImmediately == other.flushesImmediately { return self }
        return flushesImmediately ? self : other
    }
}

public enum NucleicProjectionFoldCadence {
    /// Streaming folds start at least this far apart: at most 10 a second, with the trailing
    /// fold carrying the newest inputs. Immediate triggers do not wait for it.
    public static let minimumStreamingInterval: Duration = .milliseconds(100)
    /// One `.notice` summary per this interval; per-publication lines are `.debug`.
    public static let summaryInterval: Duration = .seconds(60)
}

// MARK: - Telemetry

/// Per-publication fold timings (`.debug`) and per-minute totals (`.notice`), written to the
/// caller's sink — in the app, the `transcript-performance` logger the transcript projection
/// already uses. Owned and driven by the caller (on the main actor); the fold actor only measures.
public struct NucleicProjectionFoldTelemetry: Sendable {
    public enum Disposition: String, Sendable {
        /// Assigned to the published projection.
        case published
        /// Accepted, but equal to what was already published: no assignment, no notification.
        case unchanged
        /// Dropped: a newer generation was already published, or the binding moved.
        case stale
    }

    /// One publication attempt that reached the fold actor and came back with a result.
    public struct Publication: Sendable {
        public var trigger: NucleicProjectionFoldTrigger
        public var generation: UInt64
        public var disposition: Disposition
        public var folded: Bool
        public var queue: Duration?
        public var snapshot: Duration?
        public var fold: Duration?
        public var publish: Duration?
        /// The part of `publish` spent deriving the sidebar's presentation (main actor); `nil` when
        /// the fold was not published, so nothing was derived.
        public var derive: Duration?
        public var foldedOnMainThread: Bool
        public var pendingAge: Duration?
        public var coalesced: Int

        public init(
            trigger: NucleicProjectionFoldTrigger, generation: UInt64, disposition: Disposition,
            folded: Bool, queue: Duration?, snapshot: Duration?, fold: Duration?,
            publish: Duration?, foldedOnMainThread: Bool, pendingAge: Duration?, coalesced: Int,
            derive: Duration? = nil
        ) {
            self.trigger = trigger
            self.generation = generation
            self.disposition = disposition
            self.folded = folded
            self.queue = queue
            self.snapshot = snapshot
            self.fold = fold
            self.publish = publish
            self.derive = derive
            self.foldedOnMainThread = foldedOnMainThread
            self.pendingAge = pendingAge
            self.coalesced = coalesced
        }
    }

    /// Totals for the current summary window.
    public struct Window: Sendable, Equatable {
        public var requests = 0
        public var immediateRequests = 0
        /// Requests merged into an already scheduled fold.
        public var coalesced = 0
        /// Publishes skipped before reaching the actor: inputs equal to the published ones.
        public var skipped = 0
        /// Requests displaced inside the actor before they started.
        public var superseded = 0
        public var folds = 0
        /// Results handed back unfolded because their inputs matched the last fold.
        public var reuses = 0
        public var published = 0
        public var stale = 0
        public var foldsOnMainThread = 0
        public var maxFold: Duration = .zero
        public var totalFold: Duration = .zero
        public var maxPendingAge: Duration = .zero
        /// Main-actor accept time of published folds (`Publication.publish`) and, within it, the
        /// sidebar derive (`Publication.derive`), with the sample counts the means divide by.
        public var maxPublish: Duration = .zero
        public var totalPublish: Duration = .zero
        public var publishSamples = 0
        public var maxDerive: Duration = .zero
        public var totalDerive: Duration = .zero
        public var deriveSamples = 0

        public init() {}
    }

    public enum Level: Sendable {
        /// One line per publication.
        case debug
        /// One summary per window.
        case notice
    }

    /// Where lines go. NucleicProjection imports no logging module, so the caller supplies the
    /// logger; the line is rendered only if the sink asks for it.
    public typealias Sink =
        @Sendable (_ level: Level, _ line: @escaping @Sendable () -> String) -> Void

    public private(set) var window = Window()
    public private(set) var lastPublication: Publication?
    private var windowStart: ContinuousClock.Instant?
    private let sink: Sink?

    public init(sink: Sink? = nil) {
        self.sink = sink
    }

    public mutating func noteRequest(_ trigger: NucleicProjectionFoldTrigger) {
        window.requests += 1
        if trigger.flushesImmediately { window.immediateRequests += 1 }
    }

    public mutating func noteCoalesced() { window.coalesced += 1 }
    public mutating func noteSkipped() { window.skipped += 1 }
    public mutating func noteSuperseded() { window.superseded += 1 }

    /// Record one result and log it; logs the window summary and starts a new window once
    /// `NucleicProjectionFoldCadence.summaryInterval` has passed since the window opened.
    public mutating func record(_ publication: Publication, now: ContinuousClock.Instant) {
        lastPublication = publication
        if publication.folded { window.folds += 1 } else { window.reuses += 1 }
        switch publication.disposition {
        case .published: window.published += 1
        case .unchanged: break
        case .stale: window.stale += 1
        }
        if publication.foldedOnMainThread { window.foldsOnMainThread += 1 }
        if let fold = publication.fold {
            window.totalFold += fold
            window.maxFold = max(window.maxFold, fold)
        }
        if let age = publication.pendingAge { window.maxPendingAge = max(window.maxPendingAge, age) }
        if let publish = publication.publish {
            window.publishSamples += 1
            window.totalPublish += publish
            window.maxPublish = max(window.maxPublish, publish)
        }
        if let derive = publication.derive {
            window.deriveSamples += 1
            window.totalDerive += derive
            window.maxDerive = max(window.maxDerive, derive)
        }
        let current = window
        sink?(.debug) { Self.line(publication, window: current) }

        let start = windowStart ?? now
        windowStart = start
        if now - start >= NucleicProjectionFoldCadence.summaryInterval {
            sink?(.notice) { Self.summary(current, over: now - start) }
            window = Window()
            windowStart = now
        }
    }

    public static func line(_ p: Publication, window: Window) -> String {
        "projection_fold trigger=\(p.trigger.rawValue) generation=\(p.generation) "
            + "disposition=\(p.disposition.rawValue) folded=\(p.folded) "
            + "queue_ms=\(ms(p.queue)) snapshot_ms=\(ms(p.snapshot)) fold_ms=\(ms(p.fold)) "
            + "publish_ms=\(ms(p.publish)) derive_ms=\(ms(p.derive)) main_thread=\(p.foldedOnMainThread) "
            + "pending_age_ms=\(ms(p.pendingAge)) coalesced=\(p.coalesced) "
            + "window_coalesced=\(window.coalesced) "
            + "skipped=\(window.skipped) stale=\(window.stale) superseded=\(window.superseded)"
    }

    public static func summary(_ w: Window, over elapsed: Duration) -> String {
        let meanFold = w.folds > 0 ? w.totalFold / w.folds : .zero
        let meanPublish = w.publishSamples > 0 ? w.totalPublish / w.publishSamples : .zero
        let meanDerive = w.deriveSamples > 0 ? w.totalDerive / w.deriveSamples : .zero
        return "projection_fold_summary window_s=\(ms(elapsed) / 1000) requests=\(w.requests) "
            + "immediate=\(w.immediateRequests) coalesced=\(w.coalesced) skipped=\(w.skipped) "
            + "superseded=\(w.superseded) folds=\(w.folds) reuses=\(w.reuses) "
            + "published=\(w.published) stale=\(w.stale) main_thread_folds=\(w.foldsOnMainThread) "
            + "fold_mean_ms=\(ms(meanFold)) fold_max_ms=\(ms(w.maxFold)) "
            + "pending_age_max_ms=\(ms(w.maxPendingAge)) "
            + "publish_mean_ms=\(ms(meanPublish)) publish_max_ms=\(ms(w.maxPublish)) "
            + "derive_mean_ms=\(ms(meanDerive)) derive_max_ms=\(ms(w.maxDerive))"
    }

    static func ms(_ duration: Duration?) -> Int {
        guard let duration else { return -1 }
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
    }

}
