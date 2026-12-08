import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaTrace
@testable import HydrangeaCore
@testable import HydrangeaNode

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

/// B7 (owner decision 2026-10-08): after a takeover the standby re-runs the interrupted step
/// unless the trace shows network reach or a write outside the worktree (or a credential read the
/// summary flags), and asks with `traceUnavailable` whenever the trace cannot vouch for the step.
@Suite struct HydrangeaRedoPolicyTests {
    private let id = SessionID(rawValue: "redo-session")
    /// Lane accepted step 4 of turn 1; the owner died in step 5.
    private let after = HydrangeaRedoStep(turn: 1, step: 4)

    private func decide(
        _ trace: DrillRedoTrace?, policy: HydrangeaRedoPolicy = .init(),
        after: HydrangeaRedoStep? = HydrangeaRedoStep(turn: 1, step: 4)
    ) async -> HydrangeaRedoDecision {
        let checkpoint = Self.checkpoint(turn: after?.turn, step: after?.step ?? 4)
        return await HydrangeaRedoEvaluator(trace: trace, policy: policy)
            .decide(sessionID: id, checkpoint: checkpoint)
    }

    static func checkpoint(turn: Int?, step: Int) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: SessionID(rawValue: "redo-session"), backend: .codex,
            turn: .init(turnIndex: turn, nativeTurnID: "turn"), stepIndex: step,
            native: .init(
                backendSessionID: "rollout-1", relativePath: "sessions/rollout-1.jsonl",
                byteLength: 10, sha256: nil, boundary: .codexFunctionCallOutput(callID: "call-\(step)")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(path: "/dead/worktree", branch: "nucleic/redo", headCommit: nil,
                            uncommittedDigest: nil),
            resume: .init(model: "gpt-6.1", effort: "medium", autoApprove: true, sandbox: .fullAccess),
            createdAt: epoch)
    }

    private func trace(_ interrupted: [HydrangeaTraceBody] = [], tool: String = "apply_patch")
        -> DrillRedoTrace
    {
        .takeover(sessionID: id, turn: 1, completed: 4, toolName: tool, interrupted: interrupted)
    }

    // MARK: Re-run

    @Test func aCleanInterruptedStepReruns() async {
        let decision = await decide(trace())
        #expect(decision.action == .rerun)
        #expect(decision.reruns)
        #expect(decision.reasons.isEmpty)
        #expect(decision.after == after)
        #expect(decision.steps == [HydrangeaRedoStep(turn: 1, step: 5)])
        #expect(decision.toolNames == ["apply_patch"])
    }

    // MARK: Ask on what the trace shows

    @Test func aWriteOutsideTheWorktreeAsks() async {
        let decision = await decide(trace([DrillRedoTrace.write("/home/agent/x", .sharedMount)]))
        #expect(decision.reasons == [.outsideWorktreeWrite])
    }

    @Test func aCredentialReadTheSummaryFlagsAsks() async {
        let decision = await decide(trace([
            .credentialRead(HydrangeaTraceCredentialRead(path: "/home/agent/.netrc", via: .known(.kernel))),
        ]))
        #expect(decision.reasons == [.credentialRead])
    }

    // MARK: Never a silent re-run

    @Test func noTraceAsksTraceUnavailable() async {
        let decision = await decide(nil)
        #expect(decision.action == .ask)
        #expect(decision.reasons == [.traceUnavailable])
    }

    // MARK: Configuration

}

