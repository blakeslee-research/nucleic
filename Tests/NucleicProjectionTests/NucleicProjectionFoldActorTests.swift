import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol
import NucleicProjection
import Testing

/// The off-main session-list fold: where it runs, how requests coalesce, what it skips, and the
/// trigger/telemetry vocabulary `AppStore` paces publications with. The publication side
/// (generation checks, rebind, waiters, cadence timing) is pinned in NucleicCoreTests'
/// `AppStoreProjectionFoldActorPublicationTests`, which needs an `AppStore`.
@Suite("Projection fold actor")
struct NucleicProjectionFoldActorTests {
    // MARK: - Fixtures

    /// One host with a supervisor and `workers` workers, so a fold constructs a worker tree.
    static func snapshot(
        workers: Int = 4, revision: UInt64 = 1, title: String = "root"
    ) -> HydrangeaProjectionSnapshot {
        var sessions = [ProjectionFixture.session("root", title: title, status: .running)]
        sessions += (0..<workers).map { index in
            ProjectionFixture.session(
                "worker-\(index)", status: .running, createdAt: TimeInterval(index + 1),
                workerParent: "root", workerRoot: "root")
        }
        return ProjectionFixture.snapshot(
            [ProjectionFixture.host(sessions: sessions, revision: revision)], revision: revision)
    }

    static func inputs(
        revision: UInt64, title: String = "root", workers: Int = 4
    ) -> NucleicProjectionFoldActor.Inputs {
        NucleicProjectionFoldActor.Inputs(
            snapshot: snapshot(workers: workers, revision: revision, title: title),
            localHostID: "host")
    }

    /// A one-shot gate: the first fold parks in `willFold` until the test opens it.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var entered: Set<UInt64> = []
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func pass(_ generation: UInt64) async {
            await withCheckedContinuation { continuation in
                lock.lock()
                entered.insert(generation)
                if isOpen {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func hasEntered(_ generation: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return entered.contains(generation)
        }

        func open() {
            lock.lock()
            isOpen = true
            let pending = waiters
            waiters = []
            lock.unlock()
            for waiter in pending { waiter.resume() }
        }
    }

    /// Synchronized observer state: the observer runs on whatever thread the fold does.
    final class ConstructionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var threads: [Bool] = []

        func record() {
            let onMain = Thread.isMainThread
            lock.lock()
            threads.append(onMain)
            lock.unlock()
        }

        var constructions: Int {
            lock.lock()
            defer { lock.unlock() }
            return threads.count
        }

        var anyOnMainThread: Bool {
            lock.lock()
            defer { lock.unlock() }
            return threads.contains(true)
        }
    }

    private static func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("condition never held")
    }

    // MARK: - Where the fold runs

    @Test("a fold requested from the main actor never runs on the main thread")
    @MainActor
    func foldNeverRunsOnMain() async throws {
        let log = ConstructionLog()
        let actor = NucleicProjectionFoldActor(
            workerTreeConstructionObserver: { _ in log.record() })
        let outcome = await actor.fold(Self.inputs(revision: 1), generation: 1)
        let result = try #require(outcome.result)
        #expect(result.folded)
        #expect(!result.foldedOnMainThread)
        #expect(log.constructions == 1, "one supervisor, one worker tree built")
        #expect(!log.anyOnMainThread)
        #expect(result.projection == NucleicProjectionFold.fold(
            rows: Self.snapshot(revision: 1), localHostID: "host"))
    }

    @Test("the observer keeps construction-only semantics through the actor")
    func observerFiresOnlyOnConstruction() async throws {
        let log = ConstructionLog()
        let actor = NucleicProjectionFoldActor(
            workerTreeConstructionObserver: { _ in log.record() })
        _ = await actor.fold(Self.inputs(revision: 1), generation: 1)
        // Same inputs: reused, nothing folded, nothing built.
        _ = await actor.fold(Self.inputs(revision: 1), generation: 2)
        #expect(log.constructions == 1)
        // A new worker changes the tree: the host re-folds and builds that tree once.
        _ = await actor.fold(Self.inputs(revision: 2, workers: 5), generation: 3)
        #expect(log.constructions == 2)
        #expect(actor.foldMemo.statistics.hostFolds == 2)
    }

    // MARK: - Coalescing

    @Test("50 rapid requests behind a running fold fold once more, with the newest inputs")
    func rapidRequestsCoalesceToOneTrailingFold() async throws {
        let gate = Gate()
        let actor = NucleicProjectionFoldActor(
            hooks: NucleicProjectionFoldActor.Hooks(willFold: { await gate.pass($0) }))

        let first = Task { await actor.fold(Self.inputs(revision: 1), generation: 1) }
        await Self.waitUntil { gate.hasEntered(1) }

        var later: [Task<NucleicProjectionFoldActor.Outcome, Never>] = []
        for generation in UInt64(2)...51 {
            let inputs = Self.inputs(revision: generation, title: "title \(generation)")
            later.append(Task { await actor.fold(inputs, generation: generation) })
            // Arrival order is the order under test, so wait for each to park before the next.
            await Self.waitUntil { await actor.pendingGeneration == generation }
        }
        #expect(await actor.statistics.folds == 0, "the first fold is still held")
        gate.open()

        let firstResult = try #require(await first.value.result)
        #expect(firstResult.generation == 1)
        var outcomes: [NucleicProjectionFoldActor.Outcome] = []
        for task in later { outcomes.append(await task.value) }

        for outcome in outcomes.dropLast() {
            guard case .superseded(let newer) = outcome else {
                Issue.record("an intermediate request folded")
                continue
            }
            #expect(newer > 1)
        }
        let trailing = try #require(outcomes.last?.result)
        #expect(trailing.generation == 51)
        #expect(trailing.folded)
        #expect(trailing.coalesced == 49)
        #expect(trailing.projection.sessionRows.contains { $0.title == "title 51" })

        let statistics = await actor.statistics
        #expect(statistics.folds == 2)
        #expect(statistics.superseded == 49)
        #expect(statistics.peakPending == 1)
        #expect(statistics.peakRunning == 1)
    }

    @Test("unchanged inputs fold zero times and hand back the last projection")
    func unchangedInputsDoNotFold() async throws {
        let actor = NucleicProjectionFoldActor()
        let first = try #require(await actor.fold(Self.inputs(revision: 7), generation: 1).result)
        let memoFolds = actor.foldMemo.statistics.hostFolds
        for generation in UInt64(2)...6 {
            let again = try #require(
                await actor.fold(Self.inputs(revision: 7), generation: generation).result)
            #expect(!again.folded)
            #expect(again.generation == generation)
            #expect(again.fingerprint == first.fingerprint)
            #expect(again.projection == first.projection)
        }
        let statistics = await actor.statistics
        #expect(statistics.folds == 1)
        #expect(statistics.reuses == 5)
        #expect(actor.foldMemo.statistics.hostFolds == memoFolds, "the memo was not even consulted")
    }

    @Test("a changed overlay, tally or host id is a changed fingerprint")
    func fingerprintCoversEveryInput() {
        let base = Self.inputs(revision: 1)
        let key = NucleicProjectionSessionKey(hostID: "host", sessionID: SessionID(rawValue: "root"))
        let overlay = NucleicProjectionFoldActor.Inputs(
            snapshot: base.snapshot, localHostID: "host",
            overlays: NucleicViewerOverlays(sessions: [key: NucleicViewerSessionOverlay(
                unseenCompletion: true)]))
        let emptyTallies = NucleicProjectionFoldActor.Inputs(
            snapshot: base.snapshot, localHostID: "host", workerTokenTallies: [:])
        let otherHost = NucleicProjectionFoldActor.Inputs(
            snapshot: base.snapshot, localHostID: "elsewhere")
        #expect(base.fingerprint == Self.inputs(revision: 1).fingerprint)
        #expect(base.fingerprint != overlay.fingerprint)
        #expect(base.fingerprint != emptyTallies.fingerprint, "nil and empty tallies differ")
        #expect(base.fingerprint != otherHost.fingerprint)
        #expect(base.fingerprint != Self.inputs(revision: 2).fingerprint)
    }

    @Test("a result reports its generation and timings from the injected clock only")
    func resultsCarryGenerationAndTimings() async throws {
        let untimed = NucleicProjectionFoldActor()
        let plain = try #require(await untimed.fold(Self.inputs(revision: 1), generation: 41).result)
        #expect(plain.generation == 41)
        #expect(plain.queueDuration == nil && plain.foldDuration == nil)

        let timed = NucleicProjectionFoldActor(
            hooks: NucleicProjectionFoldActor.Hooks(clock: { ContinuousClock.now }))
        let result = try #require(await timed.fold(Self.inputs(revision: 1), generation: 42).result)
        #expect(result.queueDuration != nil)
        #expect(try #require(result.foldDuration) >= .zero)
    }

    // MARK: - Triggers, cadence, telemetry

    @Test("only streaming triggers wait out the cadence")
    func triggerClassification() {
        let paced = NucleicProjectionFoldTrigger.allCases.filter { !$0.flushesImmediately }
        #expect(Set(paced) == [.storeChange, .summaryStream])
        #expect(NucleicProjectionFoldTrigger.storeChange.merged(with: .approval) == .approval)
        #expect(NucleicProjectionFoldTrigger.waiter.merged(with: .summaryStream) == .waiter)
        #expect(NucleicProjectionFoldTrigger.storeChange.merged(with: .summaryStream) == .storeChange)
        #expect(NucleicProjectionFoldCadence.minimumStreamingInterval == .milliseconds(100))
        #expect(NucleicProjectionFoldCadence.summaryInterval == .seconds(60))
    }

    @Test("telemetry lines carry every field, and the summary rolls once a minute")
    func telemetryLinesAndWindow() {
        final class Lines: @unchecked Sendable {
            let lock = NSLock()
            var debug: [String] = []
            var notice: [String] = []
        }
        let lines = Lines()
        var telemetry = NucleicProjectionFoldTelemetry(sink: { level, line in
            let rendered = line()
            lines.lock.lock()
            defer { lines.lock.unlock() }
            switch level {
            case .debug: lines.debug.append(rendered)
            case .notice: lines.notice.append(rendered)
            }
        })
        telemetry.noteRequest(.storeChange)
        telemetry.noteRequest(.approval)
        telemetry.noteCoalesced()
        telemetry.noteSkipped()
        let publication = NucleicProjectionFoldTelemetry.Publication(
            trigger: .summaryStream, generation: 9, disposition: .published, folded: true,
            queue: .milliseconds(2), snapshot: .milliseconds(1), fold: .milliseconds(30),
            publish: .milliseconds(3), foldedOnMainThread: false, pendingAge: .milliseconds(80),
            coalesced: 4)
        let line = NucleicProjectionFoldTelemetry.line(publication, window: telemetry.window)
        for field in [
            "trigger=stream", "generation=9", "queue_ms=2", "snapshot_ms=1", "fold_ms=30",
            "publish_ms=3", "main_thread=false", "pending_age_ms=80", "coalesced=4",
            "window_coalesced=1",
            "skipped=1", "stale=0",
        ] {
            #expect(line.contains(field), "\(field) missing from \(line)")
        }

        let t0 = ContinuousClock.now
        telemetry.record(publication, now: t0)
        #expect(telemetry.window.folds == 1 && telemetry.window.published == 1)
        #expect(telemetry.window.requests == 2 && telemetry.window.immediateRequests == 1)
        telemetry.record(publication, now: t0.advanced(by: .seconds(30)))
        #expect(telemetry.window.folds == 2)
        // A minute after the window opened: the summary is emitted and the window restarts.
        telemetry.record(publication, now: t0.advanced(by: .seconds(61)))
        #expect(telemetry.window == NucleicProjectionFoldTelemetry.Window())
        #expect(telemetry.lastPublication?.generation == 9)
        #expect(lines.debug.count == 3, "one .debug line per publication")
        #expect(lines.notice.count == 1, "one .notice summary per minute")
        #expect(lines.notice.first?.contains("folds=3") == true)
        let summary = NucleicProjectionFoldTelemetry.summary(
            NucleicProjectionFoldTelemetry.Window(), over: .seconds(60))
        #expect(summary.contains("window_s=60") && summary.contains("main_thread_folds=0"))

        // The main-actor accept and the sidebar derive inside it are aggregated per window: a
        // publication without a derive figure (nothing was published) adds to neither mean.
        var derived = publication
        derived.derive = .milliseconds(2)
        #expect(NucleicProjectionFoldTelemetry.line(derived, window: .init()).contains("derive_ms=2"))
        #expect(line.contains("derive_ms=-1"), "an un-derived publication reads -1")
        var rolling = NucleicProjectionFoldTelemetry()
        rolling.record(derived, now: t0)
        var slower = derived
        slower.publish = .milliseconds(9)
        slower.derive = .milliseconds(6)
        rolling.record(slower, now: t0.advanced(by: .seconds(1)))
        rolling.record(publication, now: t0.advanced(by: .seconds(2)))
        let rolled = NucleicProjectionFoldTelemetry.summary(rolling.window, over: .seconds(3))
        for field in [
            "publish_mean_ms=5", "publish_max_ms=9", "derive_mean_ms=4", "derive_max_ms=6",
        ] {
            #expect(rolled.contains(field), "\(field) missing from \(rolled)")
        }
        #expect(summary.contains("derive_max_ms=0") && summary.contains("publish_max_ms=0"))
    }

    // MARK: - Liveness: every caller returns

    /// Generations whose caller has returned. Polled rather than awaited, so a caller that never
    /// returns fails the test instead of hanging it.
    final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var generations: Set<UInt64> = []

        func insert(_ generation: UInt64) {
            lock.lock()
            generations.insert(generation)
            lock.unlock()
        }

        func contains(_ generation: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return generations.contains(generation)
        }
    }

    /// The caller's half of the hand-off, kept the way `AppStore` keeps it: a generation issued
    /// per request, the newest accepted (an older result is dropped as stale), the newest settled,
    /// and superseded callers waiting for a settle at least their own generation. Every result
    /// settles, published or dropped.
    @MainActor
    final class Publisher {
        let actor: NucleicProjectionFoldActor
        private var issued: UInt64 = 0
        var accepted: UInt64 = 0
        private(set) var settled: UInt64 = 0
        private(set) var published: [UInt64] = []
        private(set) var waiters: [(generation: UInt64, continuation: CheckedContinuation<Void, Never>)] = []

        init(_ actor: NucleicProjectionFoldActor) { self.actor = actor }

        func issue() -> UInt64 {
            issued += 1
            return issued
        }

        func submit(
            _ inputs: NucleicProjectionFoldActor.Inputs, generation: UInt64
        ) async -> NucleicProjectionFoldActor.Outcome {
            let outcome = await actor.fold(inputs, generation: generation)
            switch outcome {
            case .superseded:
                if settled < generation {
                    await withCheckedContinuation { waiters.append((generation, $0)) }
                }
            case .result(let result):
                if result.generation > accepted {
                    accepted = result.generation
                    published.append(result.generation)
                }
                settle(result.generation)
            }
            return outcome
        }

        private func settle(_ generation: UInt64) {
            guard generation > settled else { return }
            settled = generation
            let ready = waiters.filter { $0.generation <= generation }
            waiters.removeAll { $0.generation <= generation }
            for waiter in ready { waiter.continuation.resume() }
        }
    }

    /// `waitUntil` for a main-actor test, whose conditions read main-actor state.
    @MainActor
    private static func waitUntilOnMain(_ condition: @MainActor () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("condition never held")
    }

    @Test("a request arriving after a newer one is superseded by it, never the reverse")
    func lateOlderArrivalNeverDisplacesNewer() async throws {
        let gate = Gate()
        let actor = NucleicProjectionFoldActor(
            hooks: NucleicProjectionFoldActor.Hooks(willFold: { await gate.pass($0) }))
        let first = Task { await actor.fold(Self.inputs(revision: 1), generation: 1) }
        await Self.waitUntil { gate.hasEntered(1) }
        let newer = Task { await actor.fold(Self.inputs(revision: 5, title: "five"), generation: 5) }
        await Self.waitUntil { await actor.pendingGeneration == 5 }

        // Issued before 5, arriving after it (actor jobs run by priority, not issue order).
        let late = Task { await actor.fold(Self.inputs(revision: 3), generation: 3) }
        await Self.waitUntil { await actor.statistics.superseded == 1 }
        let pending = await actor.pendingGeneration
        #expect(pending == 5, "the late, older request displaced the newer one")
        // On that regression the late request is parked behind the held fold; don't hang on it.
        if pending != 5 { gate.open() }
        guard case .superseded(let by) = await late.value else {
            Issue.record("the late request was not superseded")
            gate.open()
            return
        }
        #expect(by == 5, "superseded by a newer generation, so its caller's wait is covered")

        gate.open()
        #expect(try #require(await first.value.result).generation == 1)
        let trailing = try #require(await newer.value.result)
        #expect(trailing.generation == 5)
        #expect(trailing.coalesced == 1)
        #expect(trailing.projection.sessionRows.contains { $0.title == "five" })
        let statistics = await actor.statistics
        #expect(statistics.folds == 2)
        #expect(statistics.superseded == 1)
        #expect(statistics.peakPending == 1)
    }

    @Test("a held fold, a late older arrival and a dropped stale result: every caller returns")
    @MainActor
    func everyCallerReturns() async throws {
        let gate = Gate()
        let actor = NucleicProjectionFoldActor(
            hooks: NucleicProjectionFoldActor.Hooks(willFold: { await gate.pass($0) }))
        let publisher = Publisher(actor)
        let finished = Finished()
        func launch(_ generation: UInt64) -> Task<NucleicProjectionFoldActor.Outcome, Never> {
            let inputs = Self.inputs(revision: generation, title: "title \(generation)")
            return Task { @MainActor in
                let outcome = await publisher.submit(inputs, generation: generation)
                finished.insert(generation)
                return outcome
            }
        }

        // 1 is folding, held.
        let g1 = publisher.issue()
        let held = launch(g1)
        await Self.waitUntilOnMain { gate.hasEntered(g1) }
        // 2 and 3 are issued in that order but arrive 3 first: 2, late, must not displace 3.
        let g2 = publisher.issue()
        let g3 = publisher.issue()
        let newer = launch(g3)
        await Self.waitUntilOnMain { await actor.pendingGeneration == g3 }
        let late = launch(g2)
        await Self.waitUntilOnMain { await actor.statistics.superseded == 1 }
        #expect(await actor.pendingGeneration == g3)
        // Something newer than 1 published meanwhile (a rebind's staged fold does this), so 1's
        // result comes back stale. Dropped, it still settles its generation.
        publisher.accepted = g2

        gate.open()
        for generation in [g1, g2, g3] {
            await Self.waitUntilOnMain { finished.contains(generation) }
        }
        guard [g1, g2, g3].allSatisfy(finished.contains) else {
            Issue.record("a caller is still waiting on a generation nothing settles")
            return
        }
        #expect(try #require(await held.value.result).generation == g1)
        guard case .superseded(let by) = await late.value else {
            Issue.record("the late request was not superseded")
            return
        }
        #expect(by == g3)
        #expect(try #require(await newer.value.result).generation == g3)
        #expect(publisher.published == [g3], "1 was dropped as stale; 3 covered 2")
        #expect(publisher.settled == g3)
        #expect(publisher.waiters.isEmpty)
    }
}
