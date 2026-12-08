import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

/// The evacuation planner (docs/AGENT_EVACUATION.md R5, R6, R13).
@Suite struct HydrangeaEvacuationPlannerTests {
    private static let project = ProjectDescriptor(
        projectID: ProjectID(rawValue: "p-local"), name: "demo",
        rootCommitSHA: "root-sha", normalizedRemote: "github.com/x/demo", defaultBranch: "main")

    private static let quiescent = TransferSourceEligibilityFacts(
        hasTurnInFlight: false, nvrsionActive: false, hasWorktree: true, hasBranch: true,
        hasBaseSHA: true, isNested: false, isParentOfLiveChild: false)

    private func session(
        _ name: String, unshipped: Bool = false, bytes: Int64 = 100,
        eligibility: TransferSourceEligibilityFacts = Self.quiescent,
        repoShape: TransferRejectReason? = nil, startedLocally: Bool = false,
        pipelineBusy: Bool = false, draft: Bool = false
    ) -> HydrangeaEvacuationCandidate {
        HydrangeaEvacuationCandidate(
            sessionID: SessionID(rawValue: name), projectDescriptor: Self.project,
            backend: .claudeCode, eligibility: eligibility, repoShapeReject: repoShape,
            hasUnshippedWork: unshipped, estimatedPayloadBytes: bytes,
            startedLocally: startedLocally, postTurnPipelineBusy: pipelineBusy,
            composerDraftActive: draft)
    }

    private func refuge(
        _ hostID: String, active: Int = 0, power: HydrangeaPowerSource? = .ac,
        bucket: HydrangeaBatteryBucket? = nil, holds: Bool = true
    ) -> MeshDispatchScorer.Candidate {
        MeshDispatchScorer.Candidate(
            hostID: hostID,
            presence: RunnerPresence(
                hostName: hostID, kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
                activeSessionCount: active, backends: [.claudeCode],
                projects: holds
                    ? [ProjectDescriptor(
                        projectID: ProjectID(rawValue: "p-\(hostID)"), name: "demo",
                        rootCommitSHA: "root-sha", normalizedRemote: nil, defaultBranch: "main")]
                    : [],
                updatedAt: Date(timeIntervalSince1970: 0), powerSource: power,
                batteryBucket: bucket),
            live: true, canAcknowledgeDispatch: true, canReceiveSessionTransfer: true)
    }

    private func plan(
        _ candidates: [HydrangeaEvacuationCandidate], refuges: [MeshDispatchScorer.Candidate],
        request: HydrangeaEvacuationRequest = .init(), preferred: [String] = []
    ) -> HydrangeaEvacuationPlan {
        HydrangeaEvacuationPlanner.plan(
            id: HydrangeaEvacuationID(rawValue: "evac-test"), request: request,
            candidates: candidates, refuges: refuges + [refuge("self")], selfHostID: "self",
            preferredRefugeHostIDs: preferred)
    }

    // MARK: Classification and R13 reasons

    // MARK: What moves, and in what order

    @Test func unshippedWorkFirstThenSmallestPayload() {
        let result = plan(
            [session("big", bytes: 900), session("small", bytes: 10),
             session("dirty-big", unshipped: true, bytes: 800),
             session("dirty-small", unshipped: true, bytes: 50),
             session("stuck", repoShape: .lfsRepo)],
            refuges: [refuge("a"), refuge("b")])
        #expect(result.rows.map(\.sessionID.rawValue)
            == ["dirty-small", "dirty-big", "small", "big", "stuck"])
    }

    // MARK: The node

}
