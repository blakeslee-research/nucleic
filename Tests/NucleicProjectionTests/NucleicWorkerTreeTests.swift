import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic worker tree")
struct NucleicWorkerTreeTests {
    @Test("every worker run state is reachable and labelled")
    func runStates() throws {
        let sessions = [
            ProjectionFixture.session("root", status: .running),
            worker("queued", status: .queued, at: 1),
            worker("running", status: .running, at: 2),
            worker(
                "monitoring", status: .awaitingInput,
                disposition: .waitingBackground, at: 3),
            worker(
                "finished-monitoring", status: .finished,
                disposition: .waitingBackground, at: 3.5),
            worker("blocked", status: .awaitingApproval, pendingApprovals: 1, at: 4),
            worker("done", status: .awaitingInput, disposition: .completed, at: 5),
            worker("failed", status: .error, at: 6),
        ]
        let projection = fold(sessions)
        let tree = try #require(
            projection.workerTrees[key("root")])
        let states = Dictionary(uniqueKeysWithValues: tree.workers.map {
            ($0.id.sessionID.rawValue, ($0.runState, $0.statusLabel))
        })

        #expect(states["queued"]?.0 == .queued)
        #expect(states["queued"]?.1 == "Waiting")
        #expect(states["running"]?.0 == .running)
        #expect(states["running"]?.1 == "Working")
        #expect(states["monitoring"]?.0 == .monitoring)
        #expect(states["monitoring"]?.1 == "Monitoring")
        #expect(states["finished-monitoring"]?.0 == .monitoring)
        #expect(states["blocked"]?.0 == .blocked)
        #expect(states["blocked"]?.1 == "Needs Approval")
        #expect(states["done"]?.0 == .done)
        #expect(states["done"]?.1 == "Done")
        #expect(states["failed"]?.0 == .failed)
        #expect(states["failed"]?.1 == "Failed")
        #expect(tree.progress.running == 2)
        #expect(tree.progress.blocked == 1)
        #expect(tree.progress.waiting == 1)
        #expect(tree.progress.monitoring == 2)
        #expect(tree.progress.done == 1)
        #expect(tree.progress.failed == 1)
        #expect(tree.progress.summary == "2 working · 1 waiting · 2 monitoring · 1 done · 1 failed")
    }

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

    @Test("advertised root keeps stranded siblings together")
    func strandedSiblings() throws {
        let sessions = [
            ProjectionFixture.session(
                "a", status: .running, workerParent: "missing-root", workerRoot: "missing-root"),
            ProjectionFixture.session(
                "b", status: .running, createdAt: 1,
                workerParent: "missing-root", workerRoot: "missing-root"),
        ]
        let tree = try #require(fold(sessions).workerTrees[key("a")])

        #expect(tree.anchorSession == key("missing-root"))
        #expect(tree.workers.map(\.id.sessionID.rawValue) == ["a", "b"])
    }

    @Test("a root that names itself stays out of its own worker list")
    func selfNamingRootIsNotItsOwnWorker() throws {
        // `wireSummary` advertises `workerRootSessionID == self` for a top-level chat (§10.2), so
        // a partially mirrored tree can still say which tree a stranded child belongs to. That
        // self-anchor names the tree; it is not an edge into it.
        let sessions = [
            ProjectionFixture.session(
                "root", title: "Supervisor", status: .running, workerRoot: "root"),
            ProjectionFixture.session(
                "worker", title: "Worker", status: .running, createdAt: 1,
                workerParent: "root", workerRoot: "root"),
        ]
        let tree = try #require(fold(sessions).workerTrees[key("root")])

        #expect(tree.anchorSession == key("root"))
        #expect(tree.workers.map(\.id.sessionID.rawValue) == ["worker"])
        #expect(tree.progress.total == 1)
    }

    @Test("worker trees are constructed once per advertised anchor")
    func treeConstructionIsMemoized() throws {
        var sessions = [ProjectionFixture.session("root", status: .running)]
        sessions += (0..<499).map { index in
            ProjectionFixture.session(
                "worker-\(index)", status: .running, createdAt: TimeInterval(index + 1),
                workerParent: "root", workerRoot: "root")
        }
        var constructions = 0
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([
                ProjectionFixture.host(sessions: sessions)
            ]),
            localHostID: "host",
            workerTreeConstructionObserver: { _ in constructions += 1 })

        #expect(try #require(projection.workerTrees[key("root")]).workers.count == 499)
        #expect(constructions == 1)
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

    @Test("group arrangement matches WorkerPanelGroup scan semantics")
    func grouping() throws {
        let sequenceStep2 = NucleicOrchestraSequenceFacet(
            id: "seq", name: "Sequence", purpose: "ordered", step: 2, count: 2)
        let sequenceStep1 = NucleicOrchestraSequenceFacet(
            id: "seq", name: "Sequence", purpose: "ordered", step: 1, count: 2)
        let batch = NucleicOrchestraBatchFacet(
            id: "batch", name: "Batch", purpose: "parallel")
        let sessions = [
            ProjectionFixture.session("root"),
            worker("plain", status: .running, at: 1),
            worker("sequence-2", status: .queued, at: 2, sequence: sequenceStep2),
            worker("batch-1", status: .running, at: 3, batch: batch),
            worker("sequence-1", status: .running, at: 4, sequence: sequenceStep1),
            worker("batch-2", status: .finished, at: 5, batch: batch),
        ]
        let tree = try #require(fold(sessions).workerTrees[key("root")])
        #expect(tree.groups.map(\.id) == ["worker-plain", "sequence-seq", "batch-batch"])
        #expect(tree.groups[1].workers.map(\.id.sessionID.rawValue) == [
            "sequence-1", "sequence-2",
        ])
        #expect(tree.groups[2].workers.map(\.id.sessionID.rawValue) == ["batch-1", "batch-2"])
    }

    @Test("optional content-derived token tallies roll up the whole tree")
    func tokenRollup() throws {
        let sessions = [
            ProjectionFixture.session("root"),
            worker("first", status: .finished, at: 1),
            worker("second", status: .running, at: 2),
        ]
        let tallies = [key("first"): 120, key("second"): 30]
        let tree = try #require(fold(sessions, tokenTallies: tallies).workerTrees[key("root")])
        #expect(tree.tokenRollup == NucleicWorkerTokenRollup(workers: 2, tokens: 150))
    }

    @Test("current-wave progress drops an old fan-out across a quiet gap")
    func currentWave() throws {
        let sessions = [
            ProjectionFixture.session("root"),
            worker("old", status: .finished, at: 1),
            worker("new-running", status: .running, at: 120),
            worker("new-done", status: .finished, at: 121),
        ]
        let tree = try #require(fold(sessions).workerTrees[key("root")])
        #expect(tree.progress.total == 3)
        #expect(tree.currentWaveProgress.total == 2)
        #expect(tree.currentWaveProgress.running == 1)
        #expect(tree.currentWaveProgress.done == 1)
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
