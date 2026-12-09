import Foundation
import HydrangeaProtocol

// Moved verbatim from the app's ClaudeStepBoundary.swift in platform plan A2 P9a, so the Codex
// plugin's step boundary can throw it; the Claude adapter (P9d) keeps throwing the same type.

/// Why `resume(at:spec:)` refused a checkpoint (A5). Typed so B2 can tell "this checkpoint cannot
/// be resumed here" (fall back to a quiescent move or a prompted resume) from a CLI failure.
/// Shared by the Claude and Codex adapters.
public enum StepResumeError: Error, Equatable, Sendable {
    case wrongBackend(BackendID)
    /// The checkpoint's boundary is the other backend's kind.
    case wrongBoundary
    /// Claude: the checkpoint names a deferred `tool_use` but carries no matching pending call.
    case missingPendingCall(String)
    case sessionMismatch(checkpoint: String, spec: String)
    /// A step resume continues the turn; a new user message would make it a different turn.
    case promptNotAllowed
    /// `--fork-session` mints a new session id, which the deferred marker does not follow.
    case forkNotAllowed
    /// Claude: the transcript here has no live `hook_deferred_tool` marker for the call (never
    /// shipped, truncated, or already resumed once).
    case markerMissing(toolUseID: String, transcript: String)
    /// Codex: the rollout is not at `<CODEX_HOME>/<relativePath>` here.
    case rolloutMissing(path: String)
    /// Codex: the rollout here is shorter than, or differs from, what the checkpoint recorded.
    case rolloutMismatch(path: String)
    /// Codex: the checkpoint's call output is not in the rollout's first `byteLength` bytes.
    case boundaryMissing(callID: String)
}

extension StepResumeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .wrongBackend(let backend):
            return "Checkpoint is for \(backend.rawValue), not this backend."
        case .wrongBoundary:
            return "Checkpoint's step boundary does not belong to this backend."
        case .missingPendingCall(let id):
            return "Checkpoint defers tool call \(id) but carries no pending call."
        case .sessionMismatch(let checkpoint, let spec):
            return "Resume targets session \(spec) but the checkpoint is for \(checkpoint)."
        case .promptNotAllowed:
            return "A step resume continues the paused turn and takes no new prompt."
        case .forkNotAllowed:
            return "A step resume cannot fork the session."
        case .markerMissing(let id, let transcript):
            return "No deferred-tool marker for \(id) in \(transcript); the session was never "
                + "paused there or was already resumed."
        case .rolloutMissing(let path):
            return "The shipped Codex rollout is not at \(path)."
        case .rolloutMismatch(let path):
            return "The saved session file at \(path) does not match the checkpoint, "
                + "or could not be read safely."
        case .boundaryMissing(let id):
            return "The checkpoint's call output \(id) is not in the shipped rollout."
        }
    }
}
