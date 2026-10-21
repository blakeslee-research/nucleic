import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime

/// A stored provider key reaching a run (D1 slice 5). The backends ask the credential port for an
/// agent environment only on their prewarm paths, so a cold run would start its CLI with the
/// daemon's own environment and never see a key the node holds. The daemon closes that gap on its
/// side of the kit's ports instead of in any plugin: the host a backend is built with launches
/// every process through wrappers that merge `credentials.agentEnvironment(for:placement:)` into the
/// spec first. A host run, a container run, a first turn and a resumed one all pass through the same
/// two wrappers, and a port that holds nothing changes nothing.
///
/// A value the backend set itself wins over the credential's, so a backend (or a host policy) that
/// deliberately points a variable elsewhere is not overridden.
public enum HydrangeadCredentialEnvironment {
    /// `spec` with the backend's credential environment under its own `env`.
    public static func merged(
        _ spec: ProcessSpec, credentials: any HydrangeaCredentialPort, backend: BackendID,
        placement: WorkspacePlacement
    ) async throws -> ProcessSpec {
        let credential = try await credentials.agentEnvironment(for: backend, placement: placement)
        guard !credential.isEmpty else { return spec }
        return ProcessSpec(
            executable: spec.executable, args: spec.args, cwd: spec.cwd,
            env: credential.merging(spec.env) { _, backendValue in backendValue },
            stdinMode: spec.stdinMode, removeFromEnvironment: spec.removeFromEnvironment)
    }
}

/// Host runs, with the backend's credential environment merged into each spawn.
public struct HydrangeadCredentialHostRuns: AgentHostRunLauncher {
    public let inner: any AgentHostRunLauncher
    public let credentials: any HydrangeaCredentialPort
    public let backend: BackendID

    public init(
        inner: any AgentHostRunLauncher, credentials: any HydrangeaCredentialPort, backend: BackendID
    ) {
        self.inner = inner
        self.credentials = credentials
        self.backend = backend
    }

    public func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle {
        try await inner.launch(
            HydrangeadCredentialEnvironment.merged(
                spec, credentials: credentials, backend: backend, placement: .host))
    }
}

/// The workspace port, with the backend's credential environment merged into each launch (for the
/// placement the workspace has). Every other requirement is forwarded, the defaulted ones included,
/// so the wrapped port answers `servesContainers`, recovery and run supervision as itself.
public struct HydrangeadCredentialWorkspaces: HydrangeaWorkspaceExecPort {
    public let inner: any HydrangeaWorkspaceExecPort
    public let credentials: any HydrangeaCredentialPort
    public let backend: BackendID

    public init(
        inner: any HydrangeaWorkspaceExecPort, credentials: any HydrangeaCredentialPort,
        backend: BackendID
    ) {
        self.inner = inner
        self.credentials = credentials
        self.backend = backend
    }

    public func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint: ToolEndpointLease?
    ) async throws -> PreparedWorkspace {
        try await inner.prepare(placement, session: session, endpoint: endpoint)
    }

    public func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    {
        try await inner.launch(try await merged(spec, workspace), in: workspace, as: user)
    }

    public func launch(
        _ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?,
        observing observation: WorkspaceSpawnObservation
    ) async throws -> any ProcessHandle {
        try await inner.launch(
            try await merged(spec, workspace), in: workspace, as: user, observing: observation)
    }

    private func merged(_ spec: ProcessSpec, _ workspace: PreparedWorkspace) async throws
        -> ProcessSpec
    {
        try await HydrangeadCredentialEnvironment.merged(
            spec, credentials: credentials, backend: backend, placement: workspace.placement)
    }

    public func attachRun(
        _ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void
    ) async -> WorkspaceRunAttachment? {
        await inner.attachRun(workspace, onLost: onLost)
    }

    public func attachRun(
        _ workspace: PreparedWorkspace, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment? {
        await inner.attachRun(workspace, onLoss: onLoss)
    }

    public func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {
        inner.noteRunActivity(
            attachment, kind, atUptimeNanos: atUptimeNanos, expectsActivity: expectsActivity)
    }

    public func detachRun(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment) async {
        await inner.detachRun(workspace, attachment: attachment)
    }

    public func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {
        await inner.release(workspace, attachment: attachment)
    }

    public func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? {
        await inner.diagnoseAbnormalExit(workspace)
    }

    public var servesContainers: Bool { inner.servesContainers }

    public func probeControlPlane(_ workspace: PreparedWorkspace) async -> WorkspaceControlPlaneProbe? {
        await inner.probeControlPlane(workspace)
    }

    public func requestRecovery(_ workspace: PreparedWorkspace, _ recovery: WorkspaceRecovery) async {
        await inner.requestRecovery(workspace, recovery)
    }
}

/// The runtime host one backend sees: the daemon's, with its workspace port wrapped so every launch
/// carries that backend's credential environment. The credential port itself is the daemon's.
public struct HydrangeadScopedRuntimeHost: HydrangeaRuntimeHost {
    public let base: any HydrangeaRuntimeHost
    public let backend: BackendID

    public init(base: any HydrangeaRuntimeHost, backend: BackendID) {
        self.base = base
        self.backend = backend
    }

    public func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
        base.approvals(for: session)
    }
    public var approvalPolicy: any HydrangeaApprovalPolicy { base.approvalPolicy }
    public var credentials: any HydrangeaCredentialPort { base.credentials }
    public var toolEndpoint: any HydrangeaToolEndpointPort { base.toolEndpoint }
    public var supervision: any HydrangeaProcessSupervisionPort { base.supervision }
    public var editGate: (any HydrangeaEditGatePort)? { base.editGate }

    public var workspaces: any HydrangeaWorkspaceExecPort {
        HydrangeadCredentialWorkspaces(
            inner: base.workspaces, credentials: base.credentials, backend: backend)
    }
}
