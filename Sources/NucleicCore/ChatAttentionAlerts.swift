import Foundation
import HydrangeaNode
import HydrangeaProtocol

/// A takeover's question to the user (platform plan B7): this Mac took over a chat whose host
/// stopped in the middle of a step, and the trace would not let it re-run that step unasked. The
/// chat waits, untouched, until the user picks "Re-run" or "Resume without re-running"
/// (`AppStore.answerResuscitationRedo`). Listed in `AppStore.pendingResuscitationRedos`, rendered
/// by Settings ▸ Remote ▸ Interrupted steps, announced by a transcript note and the `.blocked`
/// status cue.
public struct ResuscitationRedoPrompt: Sendable, Equatable, Identifiable {
    public var id: SessionID { sessionID }
    public let sessionID: SessionID
    /// The chat's title, for the prompt.
    public let title: String
    /// The Mac that stopped, resolved to a friendly name by the view.
    public let previousOwnerDeviceID: String
    /// The first step a re-run repeats (the one the previous host was in).
    public let step: Int
    public let reasons: [HydrangeaRedoReason]
    /// What a re-run resumes from (A5), as the previous host recorded it.
    public let checkpoint: AgentStepCheckpoint
    /// Where the native resume file was placed here, for localizing the checkpoint.
    public let nativeTranscriptPath: String?
    /// The transcript's last sequence once the prompt's note was written: a chat that moved on
    /// since (the user sent a message) is no longer re-run from the old checkpoint.
    public let askedAtSeq: UInt64?
    public let askedAt: Date

    public init(
        sessionID: SessionID, title: String, previousOwnerDeviceID: String, step: Int,
        reasons: [HydrangeaRedoReason], checkpoint: AgentStepCheckpoint,
        nativeTranscriptPath: String?, askedAtSeq: UInt64?, askedAt: Date
    ) {
        self.sessionID = sessionID
        self.title = title
        self.previousOwnerDeviceID = previousOwnerDeviceID
        self.step = step
        self.reasons = reasons
        self.checkpoint = checkpoint
        self.nativeTranscriptPath = nativeTranscriptPath
        self.askedAtSeq = askedAtSeq
        self.askedAt = askedAt
    }

    /// Why the step was not re-run, as one clause ("it reached the network").
    public var reasonText: String { Self.describe(reasons) }

    static func describe(_ reasons: [HydrangeaRedoReason]) -> String {
        let clauses = reasons.map { reason -> String in
            switch reason {
            case .networkReach: return "it reached the network"
            case .outsideWorktreeWrite: return "it wrote outside its worktree"
            case .credentialRead: return "it read a credential"
            case .traceUnavailable: return "the trace can't show what it did"
            }
        }
        switch clauses.count {
        case 0: return "the trace can't show what it did"
        case 1: return clauses[0]
        default: return clauses.dropLast().joined(separator: ", ") + " and " + clauses.last!
        }
    }
}
