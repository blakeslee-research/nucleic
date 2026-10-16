import Foundation
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// B7 over the real trace on a standby (B5 lane tail): the redo decision for the step the owner
/// died in reads the owner's open tail joined to the sealed segments, so a step the tail covered
/// re-runs or asks by its evidence; `traceUnavailable` is left for a tail that is genuinely
/// missing or that the owner had not finished sending.
@Suite("Hydrangea redo over the lane tail", .serialized)
struct HydrangeaRedoTailTests {
    typealias Tails = HydrangeaTraceFollowedTailTests

    /// The lane's accepted checkpoint: step 1 of turn 1 completed.
    static func checkpoint() -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: Tails.session, backend: .codex,
            turn: .init(turnIndex: 1, nativeTurnID: "turn-1"), stepIndex: 1,
            native: .init(
                backendSessionID: "rollout-1", relativePath: "sessions/rollout-1.jsonl",
                byteLength: 10, sha256: nil, boundary: .codexFunctionCallOutput(callID: "c1")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(path: "/wt", branch: "nucleic/redo", headCommit: nil,
                            uncommittedDigest: nil),
            resume: .init(model: "gpt-6.1", effort: "medium", autoApprove: true, sandbox: .fullAccess),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    static func decide(_ standby: HydrangeaNodeTrace) async -> HydrangeaRedoDecision {
        await HydrangeaRedoEvaluator(trace: standby).decide(
            sessionID: Tails.session, checkpoint: checkpoint())
    }

    @Test func aStepTheTailCoveredRerunsWithoutAsking() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let owner = Tails.owner(rig)
        try await Tails.ownerTurn(rig, owner)
        let standby = try Tails.standby(of: rig)
        await standby.receiveFollowedTail(
            try #require(await owner.laneTail(sessionID: Tails.session)), projectUUID: Tails.project)

        let decision = await Self.decide(standby)
        #expect(decision.action == .rerun, "\(decision)")
        #expect(decision.reasons.isEmpty)
        #expect(decision.after == HydrangeaRedoStep(turn: 1, step: 1))
        #expect(decision.steps == [HydrangeaRedoStep(turn: 1, step: 2)])
    }

    @Test func withoutTheTailTheStepIsUnavailable() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let owner = Tails.owner(rig)
        try await Tails.ownerTurn(rig, owner)
        let standby = try Tails.standby(of: rig)

        let decision = await Self.decide(standby)
        #expect(decision.action == .ask)
        #expect(decision.reasons == [.traceUnavailable])
    }

    @Test func aTailTheOwnerHadNotFinishedSendingStillAsks() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let owner = Tails.owner(rig)
        try await Tails.ownerTurn(rig, owner)
        let standby = try Tails.standby(of: rig)
        let full = try #require(await owner.laneTail(sessionID: Tails.session))
        // The owner died with events still queued behind a partial frame.
        await standby.receiveFollowedTail(
            HydrangeaTraceTail(
                sessionID: full.sessionID, generation: full.generation, events: full.events,
                liveThroughMs: 0, afterSeq: full.afterSeq, partial: true),
            projectUUID: Tails.project)

        let decision = await Self.decide(standby)
        #expect(decision.action == .ask)
        #expect(decision.reasons == [.traceUnavailable])
        #expect(decision.unknown.contains(.openTail))
    }

    @Test func aConnectTheTailCarriedAsksWithNetworkReach() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let owner = Tails.owner(rig)
        try await Tails.ownerTurn(rig, owner, connect: true)
        let standby = try Tails.standby(of: rig)
        await standby.receiveFollowedTail(
            try #require(await owner.laneTail(sessionID: Tails.session)), projectUUID: Tails.project)

        let decision = await Self.decide(standby)
        #expect(decision.action == .ask)
        #expect(decision.reasons == [.networkReach])
        #expect(decision.evidence.count == 1)
    }
}
