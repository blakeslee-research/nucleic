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

    private func strandReason(
        _ plan: HydrangeaEvacuationPlan, _ name: String
    ) -> HydrangeaStrandReason? {
        plan.rows.first { $0.sessionID.rawValue == name }?.stranded
    }

    // MARK: Classification and R13 reasons

    @Test func everyPlanningStrandReason() {
        func facts(
            turn: Bool = false, shared: Bool = false, worktree: Bool = true, nested: Bool = false,
            parent: Bool = false
        ) -> TransferSourceEligibilityFacts {
            TransferSourceEligibilityFacts(
                hasTurnInFlight: turn, nvrsionActive: shared, hasWorktree: worktree,
                hasBranch: true, hasBaseSHA: true, isNested: nested, isParentOfLiveChild: parent)
        }
        let candidates = [
            session("mid-turn", eligibility: facts(turn: true)),
            session("shared-trunk", eligibility: facts(shared: true)),
            session("no-worktree", eligibility: facts(worktree: false)),
            session("nested", eligibility: facts(nested: true)),
            session("parent", eligibility: facts(parent: true)),
            session("shallow", repoShape: .shallowRepo),
            session("partial", repoShape: .partialClone),
            session("lfs", repoShape: .lfsRepo),
            session("submodules", repoShape: .submoduleRepo),
        ]
        let result = plan(candidates, refuges: [refuge("a")])
        #expect(result.movable.isEmpty)
        #expect(strandReason(result, "mid-turn") == .notQuiescent)
        #expect(strandReason(result, "shared-trunk")?.rawValue
            == TransferClassifier.sourceReject(facts(shared: true))?.rawValue)
        #expect(strandReason(result, "no-worktree") == .noWorktree)
        #expect(strandReason(result, "nested") == .nestedOrParent)
        #expect(strandReason(result, "parent") == .nestedOrParent)
        #expect(strandReason(result, "shallow") == .shallowRepo)
        #expect(strandReason(result, "partial") == .partialClone)
        #expect(strandReason(result, "lfs") == .lfsRepo)
        #expect(strandReason(result, "submodules") == .submoduleRepo)

        // No refuge at all: battery-low, not holding the project, or only this host itself.
        let stranded = plan(
            [session("idle")],
            refuges: [refuge("low", power: .battery, bucket: .low), refuge("empty", holds: false)])
        #expect(strandReason(stranded, "idle") == .noRefuge)
    }

    // MARK: What moves, and in what order

    @Test func rebalanceExclusionsDoNotApply() {
        let result = plan(
            [session("started-here", startedLocally: true), session("busy", pipelineBusy: true),
             session("typing", draft: true)],
            refuges: [refuge("a")])
        #expect(result.stranded.isEmpty)
        let holds = Dictionary(uniqueKeysWithValues: result.rows.map {
            ($0.sessionID.rawValue, $0.holds)
        })
        #expect(holds["started-here"] == [])
        #expect(holds["busy"] == [.pipelineBusy])
        #expect(holds["typing"] == [.composerDraft])
    }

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

    @Test func fiveSessionsSpreadAcrossRefuges() {
        let five = (1...5).map { session("s\($0)", bytes: Int64($0)) }
        let result = plan(five, refuges: [refuge("a"), refuge("b", active: 1)])
        #expect(result.rows.map { $0.refuges.first } == ["a", "a", "b", "a", "b"])
        // Each row keeps the full ranking, so a refusal can fall through.
        #expect(result.rows.allSatisfy { Set($0.refuges) == ["a", "b"] })
    }

    @Test func aRefugeOnACIsPreferredOverOneOnBattery() {
        let result = plan(
            [session("idle"), session("dirty", unshipped: true)],
            refuges: [refuge("battery", power: .battery, bucket: .medium), refuge("ac", active: 3)])
        #expect(result.rows.map(\.sessionID.rawValue) == ["dirty", "idle"])
        #expect(result.rows.allSatisfy { $0.refuges.first == "ac" })
    }

    @Test func preferredRefugesComeFirst() {
        let result = plan(
            [session("idle")], refuges: [refuge("a"), refuge("b", active: 5)],
            preferred: ["b"])
        #expect(result.rows[0].refuges == ["b", "a"])
    }

    @Test func theUsersPickReplacesTheRanking() {
        let refuges = [refuge("a"), refuge("b", active: 5), refuge("low", power: .battery,
                                                                     bucket: .low)]
        var request = HydrangeaEvacuationRequest(sendAllTo: "b")
        request.refugeOverride[SessionID(rawValue: "two")] = "a"
        request.refugeOverride[SessionID(rawValue: "three")] = "low"
        let result = plan(
            [session("one"), session("two"), session("three")], refuges: refuges,
            request: request)
        let byName = Dictionary(uniqueKeysWithValues: result.rows.map {
            ($0.sessionID.rawValue, $0)
        })
        #expect(byName["one"]?.refuges == ["b"])
        #expect(byName["two"]?.refuges == ["a"])
        // A pick that fails a hard filter strands the row rather than going elsewhere.
        #expect(byName["three"]?.stranded == .noRefuge)
    }

    @Test func scopeLimitsTheCandidates() {
        let result = plan(
            [session("in"), session("out")], refuges: [refuge("a")],
            request: .init(scope: .sessions([SessionID(rawValue: "in")])))
        #expect(result.rows.map(\.sessionID.rawValue) == ["in"])
    }

    @Test func thePlanRoundTripsForTheSheet() throws {
        let result = plan(
            [session("idle"), session("lfs", repoShape: .lfsRepo)], refuges: [refuge("a")])
        let data = try JSONEncoder().encode(result)
        #expect(try JSONDecoder().decode(HydrangeaEvacuationPlan.self, from: data) == result)
    }

    // MARK: The node

    @Test func aNodeWithoutAnEvacuationDelegatePlansNothing() async {
        let node = NodeTestRuntime().makeNode(enabled: [])
        let result = await node.evacuationPlan(.init())
        #expect(result.rows.isEmpty)
    }
}
