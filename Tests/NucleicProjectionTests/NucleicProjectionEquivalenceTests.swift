import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic snapshot and incremental equivalence")
struct NucleicProjectionEquivalenceTests {
    @Test("every prefix of a seeded replacement sequence equals a fresh fold")
    func randomizedPrefixes() {
        var random = SeededRandom(seed: 0x4E_55_43_4C_45_49_43)
        var previous = NucleicProjection.empty(localHostID: "host-a")

        for revision in 1...80 {
            let workerCount = random.int(upperBound: 8)
            var sessions = [ProjectionFixture.session("root", status: .running)]
            var approvals: [SessionID: [ApprovalRequest]] = [:]
            for index in 0..<workerCount {
                let id = "worker-\(index)"
                let statuses: [SessionStatus] = [
                    .queued, .running, .awaitingApproval, .awaitingInput, .finished, .error,
                ]
                let status = statuses[random.int(upperBound: statuses.count)]
                let disposition: TurnDisposition? = status == .awaitingInput
                    ? ([.completed, .awaitingInput, .waitingBackground] as [TurnDisposition])[
                        random.int(upperBound: 3)] : nil
                let pending = status == .awaitingApproval ? 1 : 0
                let sequence = index % 3 == 0
                    ? NucleicOrchestraSequenceFacet(
                        id: "sequence-\(index % 2)", name: "Sequence", step: index,
                        count: max(workerCount, 1)) : nil
                let batch = index % 3 == 1
                    ? NucleicOrchestraBatchFacet(id: "batch-\(index % 2)", name: "Batch") : nil
                let parent = index > 0 && random.int(upperBound: 3) == 0
                    ? "worker-\(random.int(upperBound: index))" : "root"
                sessions.append(
                    ProjectionFixture.session(
                        id, status: status, disposition: disposition,
                        createdAt: TimeInterval(index + 1), pendingApprovals: pending,
                        workerParent: parent, workerRoot: "root",
                        facet: NucleicSessionFacet(
                            orchestra: true, orchestraBatch: batch,
                            orchestraSequence: sequence,
                            autoShipFailed: random.int(upperBound: 17) == 0)))
                if pending == 1 {
                    let request = ProjectionFixture.approval(
                        "approval-\(index)", session: id, at: TimeInterval(index),
                        questions: random.int(upperBound: 2) == 0 ? 1 : nil)
                    approvals[SessionID(rawValue: id)] = [request]
                    approvals[SessionID(rawValue: "root"), default: []].append(request)
                }
            }
            let host = ProjectionFixture.host(
                "host-a", sessions: sessions, approvals: approvals,
                revision: UInt64(revision))
            let snapshot = ProjectionFixture.snapshot([host], revision: UInt64(revision))
            let direct = NucleicProjectionFold.fold(
                rows: snapshot, localHostID: "host-a")
            let incremental = NucleicProjectionFold.applying(
                .replaced(snapshot), to: previous, localHostID: "host-a")
            // Tautological while `applying` re-folds, but this sequence changes every revision so
            // the assertion becomes a real incremental-regression check when that implementation
            // starts retaining state.
            #expect(incremental == direct, "mismatch at randomized prefix \(revision)")
            previous = incremental
        }
    }

    @Test("applying tracks fresh folds across differing snapshots")
    func differingSnapshots() {
        let snapshots = (1...4).map { revision in
            ProjectionFixture.snapshot([
                ProjectionFixture.host(
                    sessions: [
                        ProjectionFixture.session(
                            "root", title: "revision-\(revision)", status: .running),
                        ProjectionFixture.session(
                            "worker-\(revision)", status: revision.isMultiple(of: 2)
                                ? .finished : .running,
                            createdAt: TimeInterval(revision),
                            workerParent: "root", workerRoot: "root"),
                    ],
                    revision: UInt64(revision))
            ], revision: UInt64(revision))
        }
        var incremental = NucleicProjection.empty(localHostID: "host")
        var priorFresh: NucleicProjection?
        for snapshot in snapshots {
            let fresh = NucleicProjectionFold.fold(rows: snapshot, localHostID: "host")
            incremental = NucleicProjectionFold.applying(
                .replaced(snapshot), to: incremental, localHostID: "host")
            #expect(incremental == fresh)
            if let priorFresh { #expect(fresh != priorFresh) }
            priorFresh = fresh
        }
    }

    @Test("one hundred row-only changes perform zero additional content folds")
    func rowOnlyChangesDoNoContentWork() {
        let counter = LockedCounter()
        let engine = NucleicProjectionEngine(contentFoldObserver: { counter.increment() })
        let contentKey = NucleicProjectionSessionKey(
            hostID: "host", sessionID: SessionID(rawValue: "root"))
        let content = HydrangeaSessionContent(
            events: [ProjectionFixture.event("root", seq: 1)], cursor: 1,
            revertEpoch: 2, toolSummaries: ["call": "summary"],
            historyReady: true, version: 7)

        let first = engine.foldContent(content, for: contentKey)
        #expect(counter.value == 1)
        #expect(first.events.count == 1)
        #expect(first.cursor == 1)
        #expect(first.revertEpoch == 2)
        #expect(first.toolSummaries == ["call": "summary"])
        #expect(first.historyReady)

        for revision in 1...100 {
            let row = ProjectionFixture.session(
                "root", title: "row-\(revision)", status: .running,
                updatedAt: TimeInterval(revision))
            _ = engine.fold(
                store: ProjectionFixture.snapshot([
                    ProjectionFixture.host(
                        sessions: [row], revision: UInt64(revision))
                ], revision: UInt64(revision)),
                localHostID: "host")
        }

        #expect(counter.value == 1)
        #expect(engine.contentFoldCount == 1)
        #expect(engine.foldContent(content, for: contentKey) == first)
        #expect(counter.value == 1)
    }

    @Test("content clear invalidates a reused version")
    func contentClearInvalidates() {
        let engine = NucleicProjectionEngine()
        let hydrangeaKey = HydrangeaSessionContentKey(
            hostID: "host", sessionID: SessionID(rawValue: "root"))
        let first = HydrangeaSessionContent(
            events: [ProjectionFixture.event("root", seq: 1)], version: 1)
        let second = HydrangeaSessionContent(
            events: [ProjectionFixture.event("root", seq: 2)], version: 1)

        _ = engine.foldContent(
            HydrangeaSessionContentEvent(
                sequence: 1, change: .updated(hydrangeaKey, first)))
        #expect(engine.foldContent(
            HydrangeaSessionContentEvent(sequence: 2, change: .cleared(hydrangeaKey))) == nil)
        let reopened = engine.foldContent(
            HydrangeaSessionContentEvent(
                sequence: 3, change: .updated(hydrangeaKey, second)))
        #expect(reopened?.events.first?.seq == 2)
        #expect(engine.contentFoldCount == 2)
    }
}

private struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func int(upperBound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int(state % UInt64(upperBound))
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
