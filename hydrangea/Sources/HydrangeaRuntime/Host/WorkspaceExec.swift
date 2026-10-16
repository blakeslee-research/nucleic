import Foundation
import HydrangeaProtocol

// MARK: - Workspace exec (HYDRANGEA_RUNTIME_PORT §3.3)

/// Where an agent process runs.
public enum WorkspacePlacement: Sendable, Equatable {
    case host
    case container(ContainerSpec)
    /// A macOS or Linux guest (C1 D5). Exec-only in C1: the guest has no channel to the host's
    /// tool endpoint yet, so a run placed here carries no endpoint.
    case vm(VMSpec)
    // C5 adds the leased (remote) placement; additive.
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
    /// The local `WorkspaceLease` `prepare` took on the workspace (C1 D5); `launch`, `attachRun`
    /// and `release` resolve it. `nil` for host runs and for ports that keep no leases.
    public let leaseID: UUID?

    public init(
        placement: WorkspacePlacement, workdir: String, containerName: String? = nil,
        instrumentationEnv: [String: String] = [:], hostShellSocketPath: String? = nil,
        leaseID: UUID? = nil
    ) {
        self.placement = placement
        self.workdir = workdir
        self.containerName = containerName
        self.instrumentationEnv = instrumentationEnv
        self.hostShellSocketPath = hostShellSocketPath
        self.leaseID = leaseID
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

    // Run supervision (A2 P6). The host watches an attached run's workspace and its turn activity,
    // and tells the run when it replaced the workspace under it; the run settles itself.

    /// `attachRun` with the host's reason: `onLoss` fires when the host replaced or restarted the
    /// workspace under the run. Defaulted over `attachRun(_:onLost:)` with a generic message.
    func attachRun(
        _ workspace: PreparedWorkspace, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment?
    /// One of the run's own progress milestones, which the host's expected-activity lease reads.
    /// Called on the decode path for every line, so it does not suspend: the host only records a
    /// timestamp (uptime nanoseconds; `nil` = now). `expectsActivity` opens (`true`) or closes
    /// (`false`) an expectation of further progress. Defaulted: the host keeps no activity record.
    func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?)
    /// Stop supervising the run ahead of `release` (no loss is reported once this returns), for a
    /// run that tears its process down before it gives the workspace back. Idempotent. Defaulted:
    /// `release` detaches.
    func detachRun(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment) async
}

/// The host lost an attached run's workspace under it (A2 P6): it replaced or restarted the
/// workspace, so the run's process is gone or about to be. The run decides whether it still
/// applies (`isCurrent`, evaluated where the run's own state is) and settles with `message`.
public struct WorkspaceRunLoss: Sendable {
    /// The attachment the loss is for, as `attachRun` returned it.
    public let attachment: WorkspaceRunAttachment
    /// Retryable, user-facing reason.
    public let message: String
    /// Whether the loss still applies: the run is still attached and the silence the host acted on
    /// has not since been broken by new activity.
    public let isCurrent: @Sendable () -> Bool

    public init(
        attachment: WorkspaceRunAttachment, message: String,
        isCurrent: @escaping @Sendable () -> Bool = { true }
    ) {
        self.attachment = attachment
        self.message = message
        self.isCurrent = isCurrent
    }

    /// The message a port with no reason of its own reports.
    public static let genericMessage = "The run's workspace was lost. Run it again."
}

extension HydrangeaWorkspaceExecPort {
    public func attachRun(
        _ workspace: PreparedWorkspace, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment? {
        let attached = WorkspaceRunAttachmentCell()
        let attachment = await attachRun(workspace) {
            guard let attachment = attached.value else { return }
            await onLoss(WorkspaceRunLoss(attachment: attachment, message: WorkspaceRunLoss.genericMessage))
        }
        attached.value = attachment
        return attachment
    }

    public func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {}

    public func detachRun(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment) async {}
}

/// The attachment a loss callback reports, set once `attachRun` returns it.
private final class WorkspaceRunAttachmentCell: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: WorkspaceRunAttachment?
    var value: WorkspaceRunAttachment? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
