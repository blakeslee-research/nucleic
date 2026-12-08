import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic approvals and supervisor rollups")
struct NucleicApprovalRollupTests {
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

    private func key(_ id: String) -> NucleicProjectionSessionKey {
        NucleicProjectionSessionKey(hostID: "host", sessionID: SessionID(rawValue: id))
    }
}
