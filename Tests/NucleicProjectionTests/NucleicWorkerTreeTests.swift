import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic worker tree")
struct NucleicWorkerTreeTests {
    @Test("three-level lineage preserves depth and a worker anchors at the root")
    func nestedTree() throws {
        let dependency = NucleicOrchestraSequenceFacet(
            id: "sequence", name: "Chain", step: 2, count: 2,
            dependsOnWorkerID: SessionID(rawValue: "child"))
        let sessions = [
            ProjectionFixture.session("root", title: "Supervisor", status: .running),
            ProjectionFixture.session(
                "child", title: "First", status: .running, createdAt: 1,
                workerParent: "root", workerRoot: "root"),
            ProjectionFixture.session(
                "grandchild", title: "Second", status: .queued, createdAt: 2,
                workerParent: "child", workerRoot: "root",
                facet: NucleicSessionFacet(
                    orchestra: true, orchestraSequence: dependency)),
            ProjectionFixture.session(
                "great-grandchild", title: "Third", status: .running, createdAt: 3,
                workerParent: "grandchild", workerRoot: "root"),
        ]
        let projection = fold(sessions)
        let rootTree = try #require(projection.workerTrees[key("root")])
        #expect(rootTree.workers.map(\.depth) == [1, 2, 3])
        #expect(rootTree.workers[1].waitingOn == "First")

        let workerTree = try #require(projection.workerTrees[key("grandchild")])
        #expect(workerTree.anchorSession == key("root"))
        #expect(workerTree.workers.map(\.id.sessionID.rawValue) == [
            "child", "grandchild", "great-grandchild",
        ])
    }

    @Test("a running intermediate supervisor with a blocked child is blocked")
    func rolledUpAttentionBlocksWorker() throws {
        let approval = ProjectionFixture.approval("approval", session: "child")
        let sessions = [
            ProjectionFixture.session("root", status: .running),
            ProjectionFixture.session(
                "supervisor", status: .running, createdAt: 1,
                workerParent: "root", workerRoot: "root"),
            ProjectionFixture.session(
                "child", status: .awaitingApproval, createdAt: 2, pendingApprovals: 1,
                workerParent: "supervisor", workerRoot: "root"),
        ]
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([
                ProjectionFixture.host(
                    sessions: sessions,
                    approvals: [SessionID(rawValue: "child"): [approval]])
            ]),
            localHostID: "host")
        let rootTree = try #require(projection.workerTrees[key("root")])
        let supervisor = try #require(
            rootTree.workers.first { $0.id.sessionID.rawValue == "supervisor" })

        #expect(supervisor.row.workerApprovalCount == 1)
        #expect(supervisor.runState == .blocked)
    }

    private func worker(
        _ id: String,
        status: SessionStatus,
        disposition: TurnDisposition? = nil,
        pendingApprovals: Int = 0,
        at createdAt: TimeInterval,
        batch: NucleicOrchestraBatchFacet? = nil,
        sequence: NucleicOrchestraSequenceFacet? = nil
    ) -> SessionSummary {
        ProjectionFixture.session(
            id, status: status, disposition: disposition, createdAt: createdAt,
            pendingApprovals: pendingApprovals, workerParent: "root", workerRoot: "root",
            facet: NucleicSessionFacet(
                orchestra: true, orchestraBatch: batch, orchestraSequence: sequence))
    }

    private func fold(
        _ sessions: [SessionSummary],
        tokenTallies: [NucleicProjectionSessionKey: Int]? = nil
    ) -> NucleicProjection {
        NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([
                ProjectionFixture.host(sessions: sessions)
            ]),
            localHostID: "host",
            workerTokenTallies: tokenTallies)
    }

    private func key(_ id: String) -> NucleicProjectionSessionKey {
        NucleicProjectionSessionKey(hostID: "host", sessionID: SessionID(rawValue: id))
    }
}
