import Foundation

/// The host-owned tool endpoint behind the SDK's port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md §3.4),
/// over ``ApprovalServerRegistry`` and ``MCPApprovalServer``.
///
/// `lease` picks the server exactly as the Claude backend's run loop does today. A run in a shared
/// Nucleic Control container joins that container's one token-multiplexed server from the registry
/// (a container has a single relayed control socket); any other run gets a server of its own, which
/// the lease owns and stops on `release`. It then registers the backend's native gates under a fresh
/// bearer token. A containerized run's server is bound later, by the workspace port's `prepare`
/// (``ContainerControlPlane`` binds the relayed socket after the container exists), so its lease only
/// names the in-guest loopback bridge; a host run's server is bound here, on loopback.
///
/// Scope of A1: the lease serves what the callbacks carry, the permission prompt (`approve`), the
/// pre-tool-use gate and the shell-event report. The platform and product tools are still registered
/// by the backends themselves; A2 moves them behind this endpoint (`NucleicPlatformTools`), and the
/// lease's `tools` will then list them. Until then `tools` advertises only what is actually served.
public actor NucleicToolEndpoint: HydrangeaToolEndpointPort {
    private struct Entry {
        let server: MCPApprovalServer
        /// The lease created this server, so it stops it on release; a registry server is shared.
        let ownsServer: Bool
    }

    private let registry: ApprovalServerRegistry
    private var entries: [String: Entry] = [:]

    public init(registry: ApprovalServerRegistry) {
        self.registry = registry
    }

    /// Leases currently held.
    public var activeLeaseCount: Int { entries.count }

    /// The server a lease is registered on, for the workspace port to bind a container's control
    /// socket to it.
    func server(forToken token: String) -> MCPApprovalServer? { entries[token]?.server }

    public func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
        -> ToolEndpointLease
    {
        let token = UUID().uuidString
        let server: MCPApprovalServer
        let ownsServer: Bool
        let port: UInt16
        switch request.placement {
        case .container(let spec):
            if ContainerManager.allSharedControlContainerNames.contains(spec.name) {
                server = await registry.server(for: spec.name)
                ownsServer = false
            } else {
                server = MCPApprovalServer()
                ownsServer = true
            }
            // The guest reaches the host through the supervised in-guest bridge; the host end is
            // bound by `ContainerControlPlane.bringUp` once the container is up.
            port = ContainerSpec.controlBridgePort
        case .host:
            server = MCPApprovalServer()
            ownsServer = true
            port = try await server.start(host: "127.0.0.1")
            // A bound listener always reports a non-zero ephemeral port; 0 means it did not bind, so
            // the agent could never reach it and would silently stall on its first gated tool.
            guard port != 0 else {
                await server.stop()
                throw BackendError.spawnFailed(
                    "approval server did not bind a port (control endpoint unreachable)")
            }
        }

        var tools: [AdvertisedTool] = []
        if let permissionPrompt = callbacks.permissionPrompt {
            await server.register(token: token) { call in await permissionPrompt(call) }
            tools.append(
                AdvertisedTool(
                    name: MCPApprovalServer.toolName,
                    qualifiedName: MCPApprovalServer.qualifiedToolName, approvalGated: false))
        }
        if let preToolUse = callbacks.preToolUse {
            await server.registerPreToolUse(token: token) { call in await preToolUse(call) }
        }
        if let shellObserved = callbacks.shellObserved {
            // Fire-and-forget, like the route's own contract: a report never blocks the agent.
            await server.registerShellReport(token: token) { calls in
                let observations = calls.map(\.observation)
                Task { await shellObserved(observations) }
            }
        }
        entries[token] = Entry(server: server, ownsServer: ownsServer)

        return ToolEndpointLease(
            token: token, url: "http://127.0.0.1:\(port)/mcp",
            mcpConfigJSON: server.mcpConfigJSON(
                port: port, token: token, launchSpec: request.extensions[MCPLaunchKey.self]),
            tools: tools,
            hookEnv: Self.hookEnv(for: request, port: port, token: token))
    }

    public func release(_ lease: ToolEndpointLease) async {
        guard let entry = entries.removeValue(forKey: lease.token) else { return }
        // Only this run's token: a shared control-container server keeps serving the other sessions.
        await entry.server.unregister(token: lease.token)
        if entry.ownsServer { await entry.server.stop() }
    }

    public func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async {
        // Only the host/VM exec tools are skippable, and each carries a `command`. A call that is
        // not skippable, or has already finished, matches nothing and the skip is a no-op.
        guard let entry = entries[lease.token], MCPApprovalServer.isSkippable(toolName: call.name),
            let command = call.input["command"]?.stringValue
        else { return }
        await entry.server.skipToolCall(name: call.name, command: command)
    }

    /// The env the git/gh/command interceptors and the hydrashell exec gate read, for the placements
    /// that install them: a container with the interceptor, and a host run on a hydrangeaOS host.
    /// Empty for every other placement, as the backends leave it today.
    private static func hookEnv(
        for request: ToolEndpointRequest, port: UInt16, token: String
    ) -> [String: String] {
        switch request.placement {
        case .container(let spec):
            guard spec.installGitInterceptor else { return [:] }
            return CommandInterceptor.hookEnv(
                host: "127.0.0.1", port: port, token: token, sessionID: request.sessionID,
                commandTracing: ContainerServiceSettings.commandTracingEnabled)
        case .host:
            guard CommandInterceptor.hostIsHydrangeaOS else { return [:] }
            return CommandInterceptor.hookEnv(
                host: "127.0.0.1", port: port, token: token, sessionID: request.sessionID,
                commandTracing: false)
        }
    }
}
