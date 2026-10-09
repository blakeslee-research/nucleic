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

/// The user a process runs as inside a workspace. `nil` on `launch` means the workspace default.
public struct WorkspaceUser: Sendable, Equatable {
    public let uid: Int
    public let gid: Int
    public init(uid: Int, gid: Int) {
        self.uid = uid
        self.gid = gid
    }
}

/// One resource reading inside a workspace, for an abnormal-exit post-mortem.
public struct WorkspaceResourceSample: Sendable, Equatable {
    public let memoryUsedBytes: UInt64
    public let memoryTotalBytes: UInt64
    public init(memoryUsedBytes: UInt64, memoryTotalBytes: UInt64) {
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
    }
}

/// What the host could find out about a workspace after an agent died abnormally (SIGKILL): the
/// input a backend turns into a user-facing message.
public struct WorkspaceExitDiagnosis: Sendable, Equatable {
    /// Whether the workspace was still up when probed.
    public let running: Bool
    /// Still registered, but did not answer a probe even after a retry.
    public let probeUnanswered: Bool
    /// Kernel OOM-kill count, when the workspace exposes one.
    public let oomKills: Int?
    public let sample: WorkspaceResourceSample?

    public init(
        running: Bool, probeUnanswered: Bool = false, oomKills: Int?,
        sample: WorkspaceResourceSample?
    ) {
        self.running = running
        self.probeUnanswered = probeUnanswered
        self.oomKills = oomKills
        self.sample = sample
    }
}

/// A live run registered against a workspace, so losing the workspace settles the run.
public struct WorkspaceRunAttachment: Sendable, Hashable {
    public let id: String
    public init(id: String) { self.id = id }
}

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
