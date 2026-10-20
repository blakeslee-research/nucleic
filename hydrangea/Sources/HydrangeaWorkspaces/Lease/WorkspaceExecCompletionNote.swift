import HydrangeaProtocol

/// Completion metadata, available after `wait()`, separate from child output.
public enum WorkspaceExecCompletionNote: Sendable, Equatable {
    case writeBackPending(host: String)
    /// The command's write-back parked `paths` on the owner (C5 P9): each was edited on the owner
    /// concurrently, so the owner's version stayed and the guest's was set aside (the parked-edit
    /// surface). `writeBackPending` is also set when the rest of the write-back had not landed
    /// either.
    case parked(host: String, paths: [String], writeBackPending: Bool)
}

public protocol WorkspaceExecCompletionNoting: ProcessHandle {
    var completionNote: WorkspaceExecCompletionNote? { get }
}
