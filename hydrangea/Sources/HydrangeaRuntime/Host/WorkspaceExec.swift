import Foundation
import HydrangeaProtocol

/// A command's completion, including optional metadata separate from child output.
public struct WorkspaceCommandCompletion: Sendable, Equatable {
    public let exitCode: Int32
    public let note: WorkspaceExecCompletionNote?

    public init(exitCode: Int32, note: WorkspaceExecCompletionNote? = nil) {
        self.exitCode = exitCode
        self.note = note
    }

    public static func wait(for handle: any ProcessHandle) async -> Self {
        let code = await handle.wait()
        return Self(exitCode: code, note: (handle as? any WorkspaceExecCompletionNoting)?.completionNote)
    }
}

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

    // Capability, spawn observation and recovery (A2 P9 prerequisites). A plugin asks the port
    // whether a run can be containerized and reaches the host's post-mortem and repair through it,
    // so it never holds the host's container service.

    /// Whether this port can bring up a `.container` placement. A plugin places a run in a container
    /// only when this is true (and the run carries a container spec). Defaulted: `false`, so a port
    /// that never says it serves containers is never handed one.
    var servesContainers: Bool { get }
    /// `launch` with the run's spawn observer: the host reports each phase it passes while it starts
    /// the process (`observation.onPhase`, on no particular executor) and attributes the exec to
    /// `observation.attemptID` for spawn diagnostics. Defaulted over `launch`, reporting nothing.
    func launch(
        _ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?,
        observing observation: WorkspaceSpawnObservation
    ) async throws -> any ProcessHandle
    /// End-to-end probe of the workspace's control channel, run the way the agent reaches it. Pure
    /// lookup. Answers by workspace identity, so it works after `release`. Defaulted: `nil` (no
    /// verdict).
    func probeControlPlane(_ workspace: PreparedWorkspace) async -> WorkspaceControlPlaneProbe?
    /// Ask the host to repair the workspace (`recovery` names what the run saw fail). The host owns
    /// the policy: it may wait for other runs to drain, re-probe, and do nothing. Fire-and-forget
    /// from the run's side. Defaulted: no-op.
    func requestRecovery(_ workspace: PreparedWorkspace, _ recovery: WorkspaceRecovery) async
}

/// The spawn observer a run hands `launch(_:in:as:observing:)` (A2 P9 prerequisites): the attempt
/// the exec is attributed to and the callback the host reports the exec's start phases to.
public struct WorkspaceSpawnObservation: Sendable {
    /// The run's spawn attempt, carried on the exec's attribution.
    public let attemptID: String
    /// Each phase the host passes while it starts the process, with the workspace generation.
    public let onPhase: @Sendable (WorkspaceExecPhaseReport) -> Void

    public init(attemptID: String, onPhase: @escaping @Sendable (WorkspaceExecPhaseReport) -> Void) {
        self.attemptID = attemptID
        self.onPhase = onPhase
    }
}

/// What a run saw fail in its workspace, for ``HydrangeaWorkspaceExecPort/requestRecovery(_:_:)``.
public enum WorkspaceRecovery: Sendable, Equatable {
    /// The control channel into the workspace is dead (a failed control-plane probe).
    case controlPlane
    /// The workspace's network could not resolve `hostname` (a concrete resolver failure).
    case network(hostname: String)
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

    public var servesContainers: Bool { false }

    public func launch(
        _ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?,
        observing observation: WorkspaceSpawnObservation
    ) async throws -> any ProcessHandle {
        try await launch(spec, in: workspace, as: user)
    }

    public func probeControlPlane(_ workspace: PreparedWorkspace) async -> WorkspaceControlPlaneProbe? {
        nil
    }

    public func requestRecovery(_ workspace: PreparedWorkspace, _ recovery: WorkspaceRecovery) async {}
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
