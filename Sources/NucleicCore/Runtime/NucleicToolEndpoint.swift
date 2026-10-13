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
/// Scope: the lease serves what the callbacks carry, the permission prompt (`approve`), the
/// pre-tool-use gate and the shell-event report, and — when the endpoint was built with
/// ``PlatformServices`` — the platform tools (`host_exec`, `copy_artifact`, the VM tools,
/// `linux_container`, `nucleic_monitor`), registered by ``NucleicPlatformTools`` exactly as the Claude
/// backend registers them on its own server today. The lease's `tools` lists what is served. The
/// product tools (Orchestra, knowledge, Obsidian, mesh, PR review, ask-user, plan review) are still
/// registered by the backends themselves until P4.
///
/// The platform tools are held per session, not per lease: a turn's lease ends, but the session's
/// grants, scratch containers and armed monitors persist across turns, as they did on the Claude
/// actor. `endSession` ends them.
public actor NucleicToolEndpoint: HydrangeaToolEndpointPort {
    /// The MCP server name every tool lives under (`mcp__nucleic__<tool>`); lease data, so a plugin
    /// never spells it.
    public static let serverName = GrokMCPConfig.serverName
    /// The env var a plugin exports the lease's token under for its hook shims.
    public static let tokenEnvVar = CodexGateOwnership.tokenEnvVar

    /// What the platform tools need from the host beyond the lease.
    struct PlatformServices: Sendable {
        var processHost: ProcessHost
        var containerManager: ContainerManager?
        var macVMManager: MacVMManager?
        var conflictCoordinator: ConflictCoordinator?
        var brokers: NucleicApprovalBrokers
        var configuration = NucleicPlatformToolConfiguration()
    }

    private struct Entry {
        let server: MCPApprovalServer
        /// The lease created this server, so it stops it on release; a registry server is shared.
        let ownsServer: Bool
        let session: SessionID
    }

    private let registry: ApprovalServerRegistry
    private let platform: PlatformServices?
    private var entries: [String: Entry] = [:]
    private var platformTools: [SessionID: NucleicPlatformTools] = [:]

    public init(registry: ApprovalServerRegistry) {
        self.registry = registry
        self.platform = nil
    }

    init(registry: ApprovalServerRegistry, platform: PlatformServices?) {
        self.registry = registry
        self.platform = platform
    }

    /// The platform tools held for a session, for tests and for `endSession`.
    func platformTools(for session: SessionID) -> NucleicPlatformTools? { platformTools[session] }

    /// The session ended: stop its armed monitors, reap its in-flight host and container commands, and
    /// drop its platform tools. Backends call this from `shutdown` once they lease their tools.
    public func endSession(_ session: SessionID) async {
        guard let tools = platformTools.removeValue(forKey: session) else { return }
        await tools.teardownMonitors()
        await tools.stopVMShellDrain()
        await tools.reapInFlightPlatformCommands()
    }

    /// A containerized lease's relayed control socket, once the workspace port has bound it. Host
    /// shells the platform tools spawn post their hydrashell events there.
    func noteHostShellSocket(forToken token: String, path: String?) async {
        guard let session = entries[token]?.session, let tools = platformTools[session] else { return }
        await tools.setHostShellSocketPath(path)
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
        if let platform {
            tools += await registerPlatformTools(
                on: server, token: token, port: port, request: request, callbacks: callbacks,
                platform: platform)
        }
        entries[token] = Entry(server: server, ownsServer: ownsServer, session: request.sessionID)

        return ToolEndpointLease(
            token: token, url: "http://127.0.0.1:\(port)/mcp",
            mcpConfigJSON: server.mcpConfigJSON(
                port: port, token: token, launchSpec: request.extensions[MCPLaunchKey.self]),
            tools: tools,
            hookEnv: Self.hookEnv(for: request, port: port, token: token),
            serverName: Self.serverName, tokenEnvVar: Self.tokenEnvVar)
    }

    /// Register the platform tools on the leased server, the way a Claude run registers them on its
    /// own, and return what they advertise.
    private func registerPlatformTools(
        on server: MCPApprovalServer, token: String, port: UInt16, request: ToolEndpointRequest,
        callbacks: ToolEndpointCallbacks, platform: PlatformServices
    ) async -> [AdvertisedTool] {
        let run = NucleicPlatformToolRun(request)
        let tools: NucleicPlatformTools
        if let existing = platformTools[request.sessionID] {
            tools = existing
        } else {
            tools = NucleicPlatformTools(
                configuration: platform.configuration, processHost: platform.processHost,
                containerManager: platform.containerManager, macVMManager: platform.macVMManager,
                conflictCoordinator: platform.conflictCoordinator,
                approvals: platform.brokers.broker(for: request.sessionID),
                emit: { _, _ in }, cancelRun: {}, shellReport: { _ in })
            platformTools[request.sessionID] = tools
        }
        let observed = callbacks.shellObserved
        await tools.bind(
            cancelRun: { await callbacks.cancelRun?() },
            shellReport: { calls in await observed?(calls.map(\.observation)) })
        await tools.configure(
            sessionID: request.sessionID, autoApprove: run.autoApprove, eventSink: callbacks.emit)
        await tools.beginRun(sessionID: request.sessionID, autoApprove: run.autoApprove)

        var link = NucleicPlatformToolRunLink(server: server, token: token)
        switch request.placement {
        case .host:
            link.hostControlEndpoint = ("127.0.0.1", port, token)
        case .container:
            // The relayed socket is bound later, by the workspace port's `prepare`, which reports it
            // through `noteHostShellSocket`.
            break
        }
        await tools.register(on: server, token: token, run: run, link: link)
        await tools.registerMonitor(on: server, token: token, run: run)
        return NucleicPlatformTools.advertisedTools(
            for: run, hasContainerManager: platform.containerManager != nil,
            hasMacVMManager: platform.macVMManager != nil)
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

    public func resolveProcessStall(_ lease: ToolEndpointLease, stallID: String, kill: Bool) async {
        guard let session = entries[lease.token]?.session, let tools = platformTools[session] else {
            return
        }
        await tools.resolveProcessStall(stallID: stallID, kill: kill)
    }

    public func interruptTools(_ lease: ToolEndpointLease) async {
        guard let session = entries[lease.token]?.session, let tools = platformTools[session] else {
            return
        }
        await tools.noteStopRequested()
        await tools.interruptProcesses()
    }

    public func stopMonitors(_ lease: ToolEndpointLease) async -> [String] {
        guard let session = entries[lease.token]?.session, let tools = platformTools[session] else {
            return []
        }
        return await tools.stopArmedMonitors()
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
