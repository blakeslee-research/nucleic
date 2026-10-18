import HydrangeaProtocol

/// Completion metadata, available after `wait()`, separate from child output.
public enum WorkspaceExecCompletionNote: Sendable, Equatable {
    case writeBackPending(host: String)
}

public protocol WorkspaceExecCompletionNoting: ProcessHandle {
    var completionNote: WorkspaceExecCompletionNote? { get }
}
