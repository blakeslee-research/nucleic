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

    private static func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("condition never held")
    }

    // MARK: - Where the fold runs

    // MARK: - Coalescing

    // MARK: - Triggers, cadence, telemetry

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
