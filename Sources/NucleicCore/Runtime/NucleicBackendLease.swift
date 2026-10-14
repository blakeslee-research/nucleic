import Foundation

// How a runtime that does not own the platform tools gets them: it leases an endpoint from the host
// (platform plan A2, P5/P6). Codex exec, Codex app-server, Grok build and ACP used to nest a whole
// `ClaudeCodeBackend` just to call its registration; they now lease from the host's
// ``NucleicToolEndpoint`` and render the lease into their own client's MCP configuration with the
// plugin kit's `MCPClientConfig`. Claude's backend keeps its own copy of the endpoint resolution until
// a follow-up collapses it onto `resolved(...)`.

extension NucleicToolEndpoint {
    /// The endpoint a runtime leases its tools from: the composed host's when it has one, else a
    /// private endpoint over the services the runtime was built with (tests and the spike). The private
    /// endpoint binds no listener of its own: a lease on it owns the server it creates and stops it on
    /// `release`, and `endSession` drops the session's tools. Its approval brokers hand back
    /// `approvals`, the coordinator the runtime's own `respond` resolves, so no second coordinator is
    /// ever built.
    static func resolved(
        host: (any HydrangeaRuntimeHost)?, processHost: ProcessHost,
        containerManager: ContainerManager?, macVMManager: MacVMManager?,
        conflictCoordinator: ConflictCoordinator?, approvalServerRegistry: ApprovalServerRegistry?,
        approvals: ApprovalCoordinator, now: @escaping @Sendable () -> Date = { Date() }
    ) -> NucleicToolEndpoint {
        if let shared = host?.toolEndpoint as? NucleicToolEndpoint { return shared }
        return NucleicToolEndpoint(
            registry: approvalServerRegistry ?? ApprovalServerRegistry(),
            platform: PlatformServices(
                processHost: processHost, containerManager: containerManager,
                macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
                brokers: NucleicApprovalBrokers(make: { approvals }),
                configuration: NucleicPlatformToolConfiguration(now: now)))
    }

    /// Lease the endpoint for `run`. The runtime's own approval coordinator is adopted first, so the
    /// cards the leased tools raise are the ones its `respond` resolves. The runtime contributes only
    /// its native gates and the transcript hand-off in `callbacks`.
    func leaseForRun(
        _ run: RunSpec, backend: BackendID, placement: WorkspacePlacement,
        approvals: ApprovalCoordinator, now: @escaping @Sendable () -> Date,
        callbacks: ToolEndpointCallbacks
    ) async throws -> ToolEndpointLease {
        adopt(
            approvals: approvals, configuration: NucleicPlatformToolConfiguration(now: now),
            for: run.sessionID)
        return try await lease(
            ToolEndpointRequest(
                sessionID: run.sessionID, backend: backend, placement: placement,
                grants: PlatformToolGrants(run),
                extensions: run.extensions.withPlatformToolRunScope(PlatformToolRunScope(run))),
            callbacks: callbacks)
    }

    /// The native tool roles a run must have blocked when it takes no lease (a host run with no
    /// bridged servers still has its provider's own sub-agents turned off under Orchestra). It is the
    /// lease's fail-closed rule without any advertised tool, which is what a lease's own
    /// `nativeRolesToBlock` reduces to for a run whose spawner is the only tool that replaces a role.
    static func nativeRolesToBlock(for run: RunSpec, backend: BackendID) -> Set<NativeToolRole> {
        let request = ToolEndpointRequest(
            sessionID: run.sessionID, backend: backend, placement: .host,
            grants: PlatformToolGrants(run), extensions: run.extensions)
        return Set(blockedNatives(for: request, tools: []))
    }

    /// The server a lease is registered on, for a containerized run to bind its relayed control socket
    /// to once the container is up.
    func leasedServer(_ lease: ToolEndpointLease) -> MCPApprovalServer? {
        server(forToken: lease.token)
    }
}
