import Foundation
import HydrangeaProtocol
import HydrangeaTrace

/// The two trace reads the redo decision needs (C3 N5). `HydrangeaNodeTrace` is the production
/// source; a drill supplies a fake.
///
/// On a standby the production source reads the dead owner's open trace tail as well as its
/// sealed segments (B5 lane tail): every summary is judged at the completeness the tail earned,
/// `liveThrough(ownerClock)` once it joins the chain, so an interrupted step the tail covered
/// reads by its evidence rather than `unknown(openTail)`. Without a joined tail (none streamed,
/// the owner traced nothing, the standby restarted, or the owner died mid backlog) it reads as
/// before, and an interrupted tool step asks with `traceUnavailable`.
public protocol HydrangeaRedoTraceSource: Sendable {
    func steps(sessionID: SessionID, turn: Int?) async throws -> [HydrangeaTraceStepIndexEntry]
    func stepSummary(
        sessionID: SessionID, turn: Int, step: Int
    ) async throws -> HydrangeaTraceStepSummary
}

extension HydrangeaNodeTrace: HydrangeaRedoTraceSource {}

/// Reads the trace for a promoted session and applies the redo policy (B7). Any read failure
/// (a missing project key, a store error) is "no trace": the decision asks.
public struct HydrangeaRedoEvaluator: Sendable {
    public var trace: (any HydrangeaRedoTraceSource)?
    public var policy: HydrangeaRedoPolicy

    public init(trace: (any HydrangeaRedoTraceSource)?, policy: HydrangeaRedoPolicy = .init()) {
        self.trace = trace
        self.policy = policy
    }

    /// The decision for the steps after `checkpoint` in its turn.
    public func decide(
        sessionID: SessionID, checkpoint: AgentStepCheckpoint
    ) async -> HydrangeaRedoDecision {
        let after = checkpoint.turn.turnIndex.map {
            HydrangeaRedoStep(turn: $0, step: checkpoint.stepIndex)
        }
        guard let after, let trace else { return policy.decide(after: after, trace: nil) }
        do {
            let index = try await trace.steps(sessionID: sessionID, turn: after.turn)
            var summaries: [Int: HydrangeaTraceStepSummary] = [:]
            for entry in index where entry.turn == after.turn && entry.index > after.step {
                summaries[entry.index] = try await trace.stepSummary(
                    sessionID: sessionID, turn: after.turn, step: entry.index)
            }
            return policy.decide(
                after: after, trace: HydrangeaRedoTraceView(index: index, summaries: summaries))
        } catch {
            return policy.decide(after: after, trace: nil)
        }
    }
}

/// A takeover's redo decision, handed to the host once the session is active here (B7).
public struct HydrangeaResuscitationRedo: Sendable, Equatable {
    public var sessionID: SessionID
    /// The owner that died.
    public var ownerDeviceID: String
    public var decision: HydrangeaRedoDecision
    /// The lane's accepted checkpoint, as the dead owner recorded it: a re-run resumes from it
    /// (A5), localized by the host for where the native file now lives.
    public var checkpoint: AgentStepCheckpoint
    /// Where the native resume file was placed here, if anywhere.
    public var nativeTranscriptPath: String?
    public var worktreePath: String

    public init(
        sessionID: SessionID, ownerDeviceID: String, decision: HydrangeaRedoDecision,
        checkpoint: AgentStepCheckpoint, nativeTranscriptPath: String?, worktreePath: String
    ) {
        self.sessionID = sessionID
        self.ownerDeviceID = ownerDeviceID
        self.decision = decision
        self.checkpoint = checkpoint
        self.nativeTranscriptPath = nativeTranscriptPath
        self.worktreePath = worktreePath
    }
}

/// The host's half of B7. The resuscitator finds it on its transfer payload delegate (as the node
/// finds `HydrangeaStepHandoffDelegate`); a delegate without it gets no redo decision, and a
/// resuscitated session waits for the user as before.
///
/// Only a session promoted from a lane rolled back to a backend checkpoint gets a decision: that
/// checkpoint is what a re-run resumes from. A session rebuilt from shards or the remote, or a
/// lane kept at its tip, has nothing to re-run from.
public protocol HydrangeaResuscitationRedoDelegate: Sendable {
    /// The trace and policy the decision reads; nil means no trace here, so the decision asks.
    func resuscitationRedoEvaluator() async -> HydrangeaRedoEvaluator?
    /// The session is active here and the decision made. `.rerun`: resume from the checkpoint.
    /// `.ask`: put the reasons to the owner and do nothing until they answer.
    func resuscitatedSessionRedo(_ redo: HydrangeaResuscitationRedo) async
}

public extension HydrangeaNode {
    /// The node's redo evaluator: its trace (other hosts' chains replicate here whether or not
    /// this host records its own) and `Configuration.redoPolicy`.
    func redoEvaluator() -> HydrangeaRedoEvaluator {
        HydrangeaRedoEvaluator(trace: trace, policy: configuration.redoPolicy)
    }
}
