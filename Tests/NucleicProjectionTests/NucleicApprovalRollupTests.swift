import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic approvals and supervisor rollups")
struct NucleicApprovalRollupTests {
    @Test("tree approvals are deduplicated, attributed, ordered, and overlay-filtered")
    func presentedApprovals() throws {
        let own = ProjectionFixture.approval("own", session: "root", at: 1)
        let worker = ProjectionFixture.approval("worker", session: "child", at: 2, questions: 2)
        let grandchild = ProjectionFixture.approval("grandchild", session: "grandchild", at: 3)
        let sessions = [
            ProjectionFixture.session("root"),
            ProjectionFixture.session(
                "child", status: .awaitingApproval, createdAt: 1, pendingApprovals: 1,
                workerParent: "root", workerRoot: "root"),
            ProjectionFixture.session(
                "grandchild", status: .awaitingApproval, createdAt: 2, pendingApprovals: 1,
                workerParent: "child", workerRoot: "root"),
        ]
        let buckets: [SessionID: [ApprovalRequest]] = [
            SessionID(rawValue: "root"): [own, worker],
            SessionID(rawValue: "child"): [worker],
            SessionID(rawValue: "grandchild"): [grandchild],
        ]
        let snapshot = ProjectionFixture.snapshot([
            ProjectionFixture.host(sessions: sessions, approvals: buckets)
        ])
        let rootKey = key("root")

        let initial = NucleicProjectionFold.fold(rows: snapshot, localHostID: "host")
        let approvals = try #require(initial.presentedApprovalsBySession[rootKey])
        #expect(approvals.map(\.approval.id.rawValue) == ["own", "worker", "grandchild"])
        #expect(approvals.map(\.fromWorker) == [false, true, true])
        #expect(approvals[1].worker?.sessionID.rawValue == "child")
        #expect(approvals[2].worker?.sessionID.rawValue == "grandchild")

        let overlays = NucleicViewerOverlays(sessions: [
            rootKey: NucleicViewerSessionOverlay(
                answeredApprovalIDs: [ApprovalID(rawValue: "worker")])
        ])
        let filtered = NucleicProjectionFold.fold(
            rows: snapshot, localHostID: "host", overlays: overlays)
        #expect(filtered.presentedApprovalsBySession[rootKey]?.map(\.approval.id.rawValue) == [
            "own", "grandchild",
        ])
        #expect(filtered.supervisorRollups[rootKey]?.workerApprovalCount == 2)
        #expect(filtered.supervisorRollups[rootKey]?.workerQuestionCount == nil)
    }

    @Test("rollups match user-resolvable worker attention rules")
    func attentionRules() throws {
        let question = ProjectionFixture.approval(
            "question", session: "approval-worker", questions: 2)
        let sessions = [
            ProjectionFixture.session("root", status: .running),
            ProjectionFixture.session(
                "approval-worker", status: .awaitingApproval, createdAt: 1,
                pendingApprovals: 1, pendingQuestions: 2,
                workerParent: "root", workerRoot: "root"),
            ProjectionFixture.session(
                "autoship-worker", status: .running, createdAt: 2,
                workerParent: "root", workerRoot: "root",
                facet: NucleicSessionFacet(orchestra: true, autoShipFailed: true)),
            ProjectionFixture.session(
                "status-only-worker", status: .awaitingApproval, createdAt: 3,
                pendingApprovals: 0, workerParent: "root", workerRoot: "root"),
            ProjectionFixture.session(
                "awaiting-input-worker", status: .awaitingInput,
                disposition: .awaitingInput, createdAt: 4,
                workerParent: "root", workerRoot: "root"),
        ]
        let host = ProjectionFixture.host(
            sessions: sessions,
            approvals: [SessionID(rawValue: "root"): [question]])
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([host]), localHostID: "host")
        let rootKey = key("root")
        let rollup = try #require(projection.supervisorRollups[rootKey])
        let row = try #require(projection.sessionRows.first { $0.id == rootKey })

        #expect(rollup.workerApprovalCount == 1)
        #expect(rollup.workerQuestionCount == 2)
        #expect(rollup.workerAttentionCount == 3)
        #expect(row.workerApprovalCount == 1)
        #expect(row.workerQuestionCount == 2)
        #expect(row.workerAttentionCount == 3)
        #expect(row.statusLabel == "Subagent Questions")

        let answered = NucleicViewerOverlays(sessions: [
            rootKey: NucleicViewerSessionOverlay(
                answeredApprovalIDs: [ApprovalID(rawValue: "question")])
        ])
        let afterAnswer = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([host]), localHostID: "host", overlays: answered)
        let afterRollup = try #require(afterAnswer.supervisorRollups[rootKey])
        // Overlay filtering retires only the presented body. Sidebar state remains authoritative
        // from the worker row until the owner publishes its zero pending count.
        #expect(afterRollup.workerApprovalCount == 1)
        #expect(afterRollup.workerQuestionCount == 2)
        #expect(afterRollup.workerAttentionCount == 3)
    }

    @Test("an unopened remote supervisor rolls up its blocked worker row")
    func unopenedRemoteSupervisorRollup() throws {
        let root = ProjectionFixture.session("remote-root", status: .running)
        let worker = ProjectionFixture.session(
            "remote-worker", status: .awaitingApproval, createdAt: 1,
            pendingApprovals: 1, workerParent: "remote-root", workerRoot: "remote-root")
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([
                ProjectionFixture.host(
                    "remote-host", label: "Remote Mac", sessions: [root, worker],
                    approvals: [:])
            ]),
            localHostID: "viewer-host")
        let rootKey = NucleicProjectionSessionKey(
            hostID: "remote-host", sessionID: SessionID(rawValue: "remote-root"))
        let workerKey = NucleicProjectionSessionKey(
            hostID: "remote-host", sessionID: SessionID(rawValue: "remote-worker"))

        #expect(projection.presentedApprovalsBySession[rootKey]?.isEmpty == true)
        #expect(projection.supervisorRollups[rootKey]?.workerApprovalCount == 1)
        #expect(projection.sessionRows.first { $0.id == rootKey }?.workerApprovalCount == 1)
        #expect(
            projection.workerTrees[rootKey]?.workers.first { $0.id == workerKey }?.runState
                == .blocked)
    }

    @Test("root rolls up its tree while an intermediate rolls up direct children only")
    func rootAndIntermediateScopes() {
        let approval = ProjectionFixture.approval("deep", session: "c")
        let sessions = [
            ProjectionFixture.session("r", status: .running),
            ProjectionFixture.session(
                "a", status: .running, createdAt: 1, workerParent: "r", workerRoot: "r"),
            ProjectionFixture.session(
                "b", status: .running, createdAt: 2, workerParent: "a", workerRoot: "r"),
            ProjectionFixture.session(
                "c", status: .awaitingApproval, createdAt: 3, pendingApprovals: 1,
                workerParent: "b", workerRoot: "r"),
        ]
        let projection = NucleicProjectionFold.fold(
            rows: ProjectionFixture.snapshot([
                ProjectionFixture.host(
                    sessions: sessions,
                    approvals: [
                        SessionID(rawValue: "r"): [approval],
                        SessionID(rawValue: "a"): [approval],
                        SessionID(rawValue: "c"): [approval],
                    ])
            ]),
            localHostID: "host")
        let rootKey = key("r")
        let intermediateKey = key("a")

        #expect(projection.supervisorRollups[rootKey]?.workerApprovalCount == 1)
        #expect(projection.supervisorRollups[intermediateKey]?.workerApprovalCount == 0)
        #expect(projection.sessionRows.first { $0.id == rootKey }?.workerApprovalCount == 1)
        #expect(projection.sessionRows.first { $0.id == intermediateKey }?.workerApprovalCount == 0)
        #expect(projection.presentedApprovalsBySession[intermediateKey]?.isEmpty == true)
    }

    private func key(_ id: String) -> NucleicProjectionSessionKey {
        NucleicProjectionSessionKey(hostID: "host", sessionID: SessionID(rawValue: id))
    }
}
