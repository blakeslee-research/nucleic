import Foundation
import HydrangeaProtocol

// MARK: - Workspace exec (HYDRANGEA_RUNTIME_PORT §3.3)

/// Where an agent process runs.
public enum WorkspacePlacement: Sendable, Equatable {
    case host
    case container(ContainerSpec)
    // Later items add VM and leased placements; additive.
}

/// A workspace the host brought up for a run.
public struct PreparedWorkspace: Sendable, Equatable {
    public let placement: WorkspacePlacement
    public let workdir: String
    /// Logical container name when containerized.
    public let containerName: String?
    /// Env that instruments commands in this workspace (interceptor hook URL/token, shell socket).
    public let instrumentationEnv: [String: String]
    public let hostShellSocketPath: String?

    public init(
        placement: WorkspacePlacement, workdir: String, containerName: String? = nil,
        instrumentationEnv: [String: String] = [:], hostShellSocketPath: String? = nil
    ) {
        self.placement = placement
        self.workdir = workdir
        self.containerName = containerName
        self.instrumentationEnv = instrumentationEnv
        self.hostShellSocketPath = hostShellSocketPath
    }
}

// `WorkspaceUser`, `WorkspaceResourceSample`, `WorkspaceExitDiagnosis` and `WorkspaceRunAttachment`
// live in HydrangeaWorkspaces (C1 W1), re-exported by this module.

/// Bringing workspaces up and running processes in them.
public protocol HydrangeaWorkspaceExecPort: Sendable {
    /// Bring the workspace up and bind it to `endpoint` (when the run has one).
    func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint: ToolEndpointLease?
    ) async throws -> PreparedWorkspace
    /// Launch `spec` inside `workspace`, as `user` when given.
    func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    /// Register a live run so a workspace loss calls `onLost`. Returns nil when the placement has no
    /// such notion (host runs).
    func attachRun(_ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void)
        async -> WorkspaceRunAttachment?
    /// The run in `workspace` ended; `attachment` is what `attachRun` returned, if anything.
    func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async
    /// Post-mortem input for an abnormal exit; nil for host runs or when nothing could be probed.
    func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis?
}
