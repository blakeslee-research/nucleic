import Foundation
import HydrangeaWorkspaceRuntime

/// Workspaces and process launch behind the SDK's workspace-exec port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §3.3): the SDK's ``WorkspaceExecAdapter`` (C1 D5) over the app's pieces, ``ProcessHost`` for host
/// runs, ``ContainerManager`` (through ``NucleicContainerExecProvider``) for containerized ones, and
/// the tool endpoint as the control-socket binder (``NucleicEndpointBinder``).
///
/// - `prepare` takes a local lease on the container: the provider brings it up and binds its control
///   socket to the server the run's endpoint lease is registered on (`ContainerControlPlane.bringUp`);
///   a host workspace needs nothing. The prepared workspace carries the lease id.
/// - `launch` runs the process on the host, or `exec`s it in the container as the spec's user, with
///   the lease's owner as the exec's typed attribution. The workspace's instrumentation env sits
///   under the spec's own env, which wins.
/// - `attachRun`/`release` carry the container's attached-run registration (macOS) and the
///   `finished(name:)` bookkeeping that arms its idle timer, as the lease's attach and release.
/// - `diagnoseAbnormalExit` is `diagnoseContainerKill` in the port's DTO.
///
/// The SDK's errors become ``BackendError/spawnFailed(_:)`` with the same wording as before. A `.vm`
/// placement fails as a spawn failure until the VM manager serves one (D4/D6).
public final class NucleicWorkspaceExec: HydrangeaWorkspaceExecPort, @unchecked Sendable {
    /// The SDK adapter every call goes through.
    public let adapter: WorkspaceExecAdapter

    /// - Parameters:
    ///   - containerManager: nil for hosts with no sandbox; a containerized placement then throws.
    ///   - endpoint: the endpoint whose leases bind a container's control socket. Without it a
    ///     container is brought up with no control plane, as the registry-less backend paths do.
    public init(
        processHost: ProcessHost = ProcessHost(), containerManager: ContainerManager?,
        endpoint: NucleicToolEndpoint?
    ) {
        self.adapter = WorkspaceExecAdapter(
            launcher: processHost,
            providers: WorkspaceExecAdapter.Providers(
                containers: containerManager.map { NucleicContainerExecProvider(manager: $0) }),
            binder: endpoint.map { NucleicEndpointBinder(endpoint: $0) })
    }

    public func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint lease: ToolEndpointLease?
    ) async throws -> PreparedWorkspace {
        do {
            return try await adapter.prepare(placement, session: session, endpoint: lease)
        } catch let error as WorkspaceExecError {
            throw BackendError.spawnFailed(error.description)
        }
    }

    public func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    {
        do {
            return try await adapter.launch(spec, in: workspace, as: user)
        } catch let error as WorkspaceExecError {
            throw BackendError.spawnFailed(error.description)
        }
    }

    public func attachRun(
        _ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void
    ) async -> WorkspaceRunAttachment? {
        await adapter.attachRun(workspace, onLost: onLost)
    }

    public func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {
        await adapter.release(workspace, attachment: attachment)
    }

    public func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? {
        await adapter.diagnoseAbnormalExit(workspace)
    }
}

extension ProcessHost: WorkspaceProcessLauncher {}

/// The app's container manager as the adapter's container provider (C1 D5): a lease is the manager's
/// `ensureRunning` (with the control plane brought up in the platform's order) and its release is
/// `finished(name:)`, exactly the busy count the backends keep today. The portable
/// `ContainerWorkspaceManager` (W5) replaces this with a native conformance.
///
/// Leases carry generation 0: the attached-run registration captures the container's emergency
/// generation itself. A `.pin` lease is served like a run lease; the app's background-wait pins are
/// `holdForBackgroundWait`, which no port call reaches.
final class NucleicContainerExecProvider: WorkspaceExecProvider, @unchecked Sendable {
    let manager: ContainerManager
    #if os(macOS)
    private let lock = NSLock()
    private var registrations: [String: ContainerAttachedRunRegistration] = [:]
    #endif

    init(manager: ContainerManager) {
        self.manager = manager
    }

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        endpoint: WorkspaceEndpointBinding?
    ) async throws -> WorkspaceAcquisition {
        guard case .container(let container) = spec else {
            throw WorkspaceExecError.unsupportedSpec(spec.workspaceClass)
        }
        let ready = try await ContainerControlPlane.bringUp(
            spec: container, manager: manager, binding: endpoint)
        #if os(Linux)
        let physical = ready.containerName
        #else
        let physical = await manager.physicalName(of: ready.containerName)
        #endif
        let lease = WorkspaceLease(
            workspace: WorkspaceID(name: ready.containerName, workspaceClass: container.role),
            physicalName: physical, generation: 0, owner: owner, ownerGeneration: ownerGeneration,
            kind: .run, acquiredAt: Date())
        return WorkspaceAcquisition(lease: lease, hostShellSocketPath: ready.hostShellSocketPath)
    }

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        try await acquire(spec, for: owner, ownerGeneration: ownerGeneration, endpoint: nil).lease
    }

    func release(_ lease: WorkspaceLease) async {
        await manager.finished(name: lease.workspace.name)
    }

    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        #if os(macOS)
        guard
            let registration = await manager.registerContainerAttachedRun(
                sessionID: lease.owner, containerName: lease.workspace.name,
                deliverRestartOutcome: { _ in await onLost() })
        else { return nil }
        let attachment = WorkspaceRunAttachment(id: registration.id.uuidString, leaseID: lease.id)
        lock.withLock { registrations[attachment.id] = registration }
        return attachment
        #else
        _ = (lease, onLost)
        return nil
        #endif
    }

    func detach(_ attachment: WorkspaceRunAttachment) async {
        #if os(macOS)
        if let registration = lock.withLock({ registrations.removeValue(forKey: attachment.id) }) {
            await manager.unregisterContainerAttachedRun(registration)
        }
        #else
        _ = attachment
        #endif
    }

    /// The spawn-attempt key a backend puts in the exec env is the app's last env convention: it is
    /// stripped from the child env and becomes the exec's spawn attribution and phase observer, as
    /// at the engine boundary before. The session comes from the lease, never from the env.
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        var exec = exec
        let spawnAttemptID = exec.env.removeValue(forKey: ContainerSpawnPhaseHooks.environmentKey)
        exec.attribution = exec.attribution.map {
            WorkspaceExecAttribution(sessionID: $0.sessionID, spawnAttemptID: spawnAttemptID)
        }
        exec.onPhaseReport = ContainerSpawnPhaseHooks.shared.phaseObserver(attemptID: spawnAttemptID)
        #if os(Linux)
        // The LinuxSupport stub has only the app-shaped exec (and refuses every call).
        return try await manager.exec(
            name: lease.workspace.name, workdir: exec.workdir, env: exec.env, argv: exec.argv,
            uid: exec.user?.uid, gid: exec.user?.gid)
        #else
        return try await manager.exec(lease.workspace.name, exec)
        #endif
    }

    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? {
        guard workspace.workspaceClass.isContainer else { return nil }
        let diagnosis = await manager.diagnoseContainerKill(name: workspace.name)
        return WorkspaceExitDiagnosis(
            running: diagnosis.containerRunning, probeUnanswered: diagnosis.probeUnanswered,
            oomKills: diagnosis.oomKills,
            sample: diagnosis.sample.map {
                WorkspaceResourceSample(
                    memoryUsedBytes: $0.memoryUsedBytes, memoryTotalBytes: $0.memoryTotalBytes)
            })
    }
}

/// The tool endpoint as the control-socket binder (C1 plan §5.2): a run's lease token resolves to
/// the approval server it is registered on, which ``ApprovalServerBinder`` binds. D1 swaps this for
/// the SDK endpoint's binder; nothing on the workspace side changes.
struct NucleicEndpointBinder: WorkspaceEndpointBinder {
    let endpoint: NucleicToolEndpoint

    func serves(_ ref: WorkspaceEndpointRef) async -> Bool {
        await endpoint.server(forToken: ref.token) != nil
    }

    func bind(_ ref: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    {
        guard let server = await endpoint.server(forToken: ref.token) else {
            throw BackendError.spawnFailed(
                "the run's tool endpoint lease was released (control endpoint unreachable)")
        }
        return try await ApprovalServerBinder(server: server).bind(ref, to: channel)
    }

    func isListening(_ ref: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async -> Bool {
        guard let server = await endpoint.server(forToken: ref.token) else { return false }
        return await ApprovalServerBinder(server: server).isListening(ref, on: channel)
    }

    func noteHostShellSocket(_ ref: WorkspaceEndpointRef, path: String?) async {
        await endpoint.noteHostShellSocket(forToken: ref.token, path: path)
    }
}
