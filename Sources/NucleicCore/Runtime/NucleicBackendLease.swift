import Foundation

// How a runtime gets the host's tools: it leases an endpoint from the host (platform plan A2, P5/P6).
// Claude, Codex exec, Codex app-server, Grok build and ACP all resolve their endpoint through
// `resolved(...)` and lease through `leaseForRun(...)`, and hold it only as the SDK port
// (`any HydrangeaToolEndpointPort`): the session-keyed controls, `endSession` and the lease's server
// handle are port requirements, so no backend names `NucleicToolEndpoint` as a type. The non-Claude
// runtimes render the lease into their own client's MCP configuration with the plugin kit's
// `MCPClientConfig`.
//
// Two app-side seams remain here, each in one place:
// - `adopt`: a backend that still owns its `ApprovalCoordinator` and tool limits hands them to the
//   endpoint before it leases. That is the Nucleic endpoint's concern only (A3's broker ownership
//   retires it), so `leaseForRun` casts to reach it and a foreign host's endpoint skips it.
// - `controlPlaneServer`: `ContainerControlPlane.bringUp` binds a container's relayed control socket to
//   the lease's `MCPApprovalServer`, which the port hands out as an opaque handle. The workspace port's
//   `prepare`/`attachRun` takes that over once the backends launch through `host.workspaces` (A2 P6,
//   on C1's workspace model).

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
    ) -> any HydrangeaToolEndpointPort {
        resolved(
            host: host, processHost: processHost, containerManager: containerManager,
            macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
            approvalServerRegistry: approvalServerRegistry, approvals: approvals,
            configuration: NucleicPlatformToolConfiguration(now: now))
    }

    /// `resolved(...)` for a runtime that carries its own tool limits (Claude's command timeouts and
    /// stall thresholds), which the private endpoint's tools then read.
    static func resolved(
        host: (any HydrangeaRuntimeHost)?, processHost: ProcessHost,
        containerManager: ContainerManager?, macVMManager: MacVMManager?,
        conflictCoordinator: ConflictCoordinator?, approvalServerRegistry: ApprovalServerRegistry?,
        approvals: ApprovalCoordinator, configuration: NucleicPlatformToolConfiguration
    ) -> any HydrangeaToolEndpointPort {
        if let shared = host?.toolEndpoint { return shared }
        return NucleicToolEndpoint(
            registry: approvalServerRegistry ?? ApprovalServerRegistry(),
            platform: PlatformServices(
                processHost: processHost, containerManager: containerManager,
                macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
                brokers: NucleicApprovalBrokers(make: { approvals }),
                configuration: configuration))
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
}

extension HydrangeaToolEndpointPort {
    /// Lease the endpoint for `run`. The runtime's own approval coordinator is adopted first, so the
    /// cards the leased tools raise are the ones its `respond` resolves. The runtime contributes only
    /// its native gates and the transcript hand-off in `callbacks`.
    func leaseForRun(
        _ run: RunSpec, backend: BackendID, placement: WorkspacePlacement,
        approvals: ApprovalCoordinator, now: @escaping @Sendable () -> Date,
        callbacks: ToolEndpointCallbacks
    ) async throws -> ToolEndpointLease {
        try await leaseForRun(
            run, backend: backend, placement: placement, approvals: approvals,
            configuration: NucleicPlatformToolConfiguration(now: now), callbacks: callbacks)
    }

    /// `leaseForRun(...)` for a runtime that carries its own tool limits.
    func leaseForRun(
        _ run: RunSpec, backend: BackendID, placement: WorkspacePlacement,
        approvals: ApprovalCoordinator, configuration: NucleicPlatformToolConfiguration,
        callbacks: ToolEndpointCallbacks
    ) async throws -> ToolEndpointLease {
        if let endpoint = self as? NucleicToolEndpoint {
            await endpoint.adopt(
                approvals: approvals, configuration: configuration, for: run.sessionID)
        }
        return try await lease(
            ToolEndpointRequest(
                sessionID: run.sessionID, backend: backend, placement: placement,
                grants: PlatformToolGrants(run),
                extensions: run.extensions.withPlatformToolRunScope(PlatformToolRunScope(run))),
            callbacks: callbacks)
    }

    /// The server a lease is registered on, for a containerized run to bind its relayed control socket
    /// to once the container is up. `nil` from an endpoint whose servers are not Nucleic's.
    func controlPlaneServer(_ lease: ToolEndpointLease) async -> MCPApprovalServer? {
        await leasedServer(lease) as? MCPApprovalServer
    }
}
