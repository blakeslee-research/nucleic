import Foundation
import HydrangeaProtocol

// MARK: - Edit gate (HYDRANGEA_RUNTIME_PORT §3.6)

/// Whether an edit may proceed under the host's lock arbitration.
public enum EditClearance: Sendable, Equatable {
    case clear
    /// Held back for now; the host reports when the lock frees. `note` is agent-facing.
    case wait(note: String)
    /// Refused; `reason` is the agent-facing message.
    case deny(reason: String)
}

/// The host judged that a call targets paths outside the session's own project.
public struct ScopeMismatch: Sendable, Equatable {
    /// Agent-facing explanation.
    public let message: String
    public let paths: [String]

    public init(message: String, paths: [String]) {
        self.message = message
        self.paths = paths
    }
}

/// Something a workspace's instrumentation saw, reported to the host's lock system.
public enum WorkspaceObservation: Sendable, Equatable {
    case gitOp(argv: [String], exitCode: Int)
    case ghOp(argv: [String], exitCode: Int)
    case command(argv: [String], cwd: String?, exitCode: Int)
    case shell([ShellObservation])
}

/// Lock arbitration and observation, for hosts that run a lock system.
public protocol HydrangeaEditGatePort: Sendable {
    /// Clear an edit to `files` described as `task`.
    func clearEdit(session: SessionID, task: String, files: [String], toolCallID: String?) async
        -> EditClearance
    /// Clear the worktree writes of a raw shell `command`.
    func clearShellWrites(session: SessionID, command: String, workdir: String?, toolCallID: String?)
        async -> EditClearance
    /// nil when every path is in scope.
    func checkScope(session: SessionID, paths: [String]) async -> ScopeMismatch?
    func observe(_ observation: WorkspaceObservation, session: SessionID) async
}
