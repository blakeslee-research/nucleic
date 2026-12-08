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

}

private struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func int(upperBound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int(state % UInt64(upperBound))
    }
}
