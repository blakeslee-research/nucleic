import Foundation

/// Workspaces and process launch behind the SDK's workspace-exec port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
/// §3.3), over the same pieces the backends call directly today: ``ProcessHost`` for host runs and
/// ``ContainerManager`` plus ``ContainerControlPlane`` for containerized ones.
///
/// - `prepare` brings a container up and binds its control socket to the server the run's endpoint
///   lease is registered on (`ContainerControlPlane.bringUp`); a host workspace needs nothing.
/// - `launch` runs the process on the host, or `exec`s it in the container as the spec's user. The
///   workspace's instrumentation env sits under the spec's own env, which wins.
/// - `attachRun`/`release` carry the container's attached-run registration (macOS) and the
///   `finished(name:)` bookkeeping that arms its idle timer.
/// - `diagnoseAbnormalExit` is `diagnoseContainerKill` in the port's DTO.
///
/// The port's `attachRun` does not name the session, but the manager's registration does, so `prepare`
/// records it in the workspace's instrumentation env under a private key that `launch` strips before
/// anything is spawned.
public final class NucleicWorkspaceExec: HydrangeaWorkspaceExecPort, @unchecked Sendable {
    /// Carries the session from `prepare` to `attachRun`; never reaches a launched process.
    static let sessionEnvKey = "NUCLEIC_RUNTIME_SESSION_ID"

    private let processHost: ProcessHost
    private let containerManager: ContainerManager?
    private let endpoint: NucleicToolEndpoint?
    private let lock = NSLock()
    #if os(macOS)
    private var registrations: [String: ContainerAttachedRunRegistration] = [:]
    #endif

    /// - Parameters:
    ///   - containerManager: nil for hosts with no sandbox; a containerized placement then throws.
    ///   - endpoint: the endpoint whose leases bind a container's control socket. Without it a
    ///     container is brought up with no control plane, as the registry-less backend paths do.
    public init(
        processHost: ProcessHost = ProcessHost(), containerManager: ContainerManager?,
        endpoint: NucleicToolEndpoint?
    ) {
        self.processHost = processHost
        self.containerManager = containerManager
        self.endpoint = endpoint
    }

    public func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint lease: ToolEndpointLease?
    ) async throws -> PreparedWorkspace {
        switch placement {
        case .host:
            return PreparedWorkspace(
                placement: placement, workdir: FileManager.default.currentDirectoryPath,
                instrumentationEnv: lease?.hookEnv ?? [:])
        case .container(let spec):
            guard let containerManager else {
                throw BackendError.spawnFailed("no sandbox container service on this host")
            }
            var server: MCPApprovalServer?
            if let lease, let endpoint { server = await endpoint.server(forToken: lease.token) }
            let ready = try await ContainerControlPlane.bringUp(
                spec: spec, manager: containerManager, server: server)
            // The platform tools (host shells, scratch containers) read the relayed socket's host path.
            if let lease, let endpoint {
                await endpoint.noteHostShellSocket(
                    forToken: lease.token, path: ready.hostShellSocketPath)
            }
            var env = lease?.hookEnv ?? [:]
            env[Self.sessionEnvKey] = session.rawValue
            return PreparedWorkspace(
                placement: placement, workdir: spec.workdir, containerName: ready.containerName,
                instrumentationEnv: env, hostShellSocketPath: ready.hostShellSocketPath)
        }
    }

    public func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    {
        var instrumentation = workspace.instrumentationEnv
        instrumentation.removeValue(forKey: Self.sessionEnvKey)
        switch workspace.placement {
        case .host:
            return try await processHost.launch(
                ProcessSpec(
                    executable: spec.executable, args: spec.args, cwd: spec.cwd,
                    env: instrumentation.merging(spec.env) { _, new in new },
                    stdinMode: spec.stdinMode,
                    removeFromEnvironment: spec.removeFromEnvironment))
        case .container(let container):
            guard let containerManager else {
                throw BackendError.spawnFailed("no sandbox container service on this host")
            }
            return try await containerManager.exec(
                name: workspace.containerName ?? container.name, workdir: workspace.workdir,
                env: instrumentation.merging(spec.env) { _, new in new },
                argv: [spec.executable] + spec.args,
                uid: user?.uid ?? container.runAsUID, gid: user?.gid ?? container.runAsGID)
        }
    }

    public func attachRun(
        _ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void
    ) async -> WorkspaceRunAttachment? {
        #if os(macOS)
        guard case .container = workspace.placement, let containerManager,
            let name = workspace.containerName,
            let session = workspace.instrumentationEnv[Self.sessionEnvKey]
        else { return nil }
        guard
            let registration = await containerManager.registerContainerAttachedRun(
                sessionID: SessionID(rawValue: session), containerName: name,
                deliverRestartOutcome: { _ in await onLost() })
        else { return nil }
        let attachment = WorkspaceRunAttachment(id: registration.id.uuidString)
        lock.withLock { registrations[attachment.id] = registration }
        return attachment
        #else
        _ = (workspace, onLost)
        return nil
        #endif
    }

    public func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {
        guard case .container = workspace.placement, let containerManager else { return }
        #if os(macOS)
        if let attachment, let registration = lock.withLock({ registrations.removeValue(forKey: attachment.id) }) {
            await containerManager.unregisterContainerAttachedRun(registration)
        }
        #endif
        if let name = workspace.containerName { await containerManager.finished(name: name) }
    }

    public func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? {
        guard case .container = workspace.placement, let containerManager,
            let name = workspace.containerName
        else { return nil }
        let diagnosis = await containerManager.diagnoseContainerKill(name: name)
        return WorkspaceExitDiagnosis(
            running: diagnosis.containerRunning, probeUnanswered: diagnosis.probeUnanswered,
            oomKills: diagnosis.oomKills,
            sample: diagnosis.sample.map {
                WorkspaceResourceSample(
                    memoryUsedBytes: $0.memoryUsedBytes, memoryTotalBytes: $0.memoryTotalBytes)
            })
    }
}
