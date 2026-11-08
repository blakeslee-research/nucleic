import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HydrangeaToolServer
import HydrangeaPluginCodex
import HydrangeaPluginGrok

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
/// Scope: the lease serves what the callbacks carry, the permission prompt (`approve`) and the
/// pre-tool-use gate, and — when the endpoint was built with ``PlatformServices`` — everything the host
/// registers: the platform tools (`host_exec`, `copy_artifact`, the VM tools, `linux_container`,
/// `nucleic_monitor`) through ``NucleicPlatformTools``, the product tools (Orchestra, mesh, knowledge,
/// Obsidian, PR review, ask-user, plan review, the bridged MCP servers) through
/// ``NucleicProductTools``, and the git/gh/command/shell report routes and publish gates through
/// ``NucleicReportRoutes``, each exactly as the Claude backend registers them on its own server
/// today. The lease's `tools` lists what is served.
///
/// The platform and product tools are held per session, not per lease: a turn's lease ends, but the
/// session's grants, scratch containers, armed monitors and Obsidian watch subscriptions persist across
/// turns, as they did on the Claude actor. `endSession` ends them.
public actor NucleicToolEndpoint: HydrangeaToolEndpointPort {
    /// Where a session's `linux_container exec` goes when another device lends the workspace (C5
    /// P10). The platform tools consult it before running a command here; the workspace port
    /// (``NucleicWorkspaceExec``) installs the router, the app configures it once the node runs.
    nonisolated let leasedExec = NucleicLeasedExecRoute()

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

    /// What a backend that keeps its own approval coordinator and tool limits hands the endpoint for
    /// one session, so the cards the leased tools raise are the cards that backend resolves.
    private struct SessionSettings {
        var approvals: ApprovalCoordinator
        var configuration: NucleicPlatformToolConfiguration
    }

    private let registry: ApprovalServerRegistry
    private let platform: PlatformServices?
    private var entries: [String: Entry] = [:]
    private var platformTools: [SessionID: NucleicPlatformTools] = [:]
    private var productTools: [SessionID: NucleicProductTools] = [:]
    private var sessionSettings: [SessionID: SessionSettings] = [:]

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

    /// The product tools held for a session, for tests.
    func productTools(for session: SessionID) -> NucleicProductTools? { productTools[session] }

    /// The session ended: unsubscribe its Obsidian watches, stop its armed monitors, reap its in-flight
    /// host and container commands, and drop its platform and product tools. Backends call this from
    /// `shutdown` once they lease their tools.
    public func endSession(_ session: SessionID) async {
        await leasedExec.end(session)
        sessionSettings.removeValue(forKey: session)
        if let product = productTools.removeValue(forKey: session) {
            await product.teardownObsidianWatches()
        }
        guard let tools = platformTools.removeValue(forKey: session) else { return }
        await tools.teardownMonitors()
        await tools.stopVMShellDrain()
        await tools.reapInFlightPlatformCommands()
    }

    /// A backend that owns its session's approval coordinator and tool limits (the Claude backend
    /// keeps both, and its `respond` resolves the coordinator) adopts them before it leases, so the
    /// session's tools raise their cards on that coordinator and read those limits instead of the
    /// host's defaults. Call it before the session's first lease; tools already built keep what they
    /// were built with, and `endSession` forgets it.
    func adopt(
        approvals: ApprovalCoordinator, configuration: NucleicPlatformToolConfiguration,
        for session: SessionID
    ) {
        sessionSettings[session] = SessionSettings(approvals: approvals, configuration: configuration)
    }

    private func approvals(for session: SessionID, platform: PlatformServices) -> ApprovalCoordinator {
        sessionSettings[session]?.approvals ?? platform.brokers.broker(for: session)
    }

    private func configuration(
        for session: SessionID, platform: PlatformServices
    ) -> NucleicPlatformToolConfiguration {
        sessionSettings[session]?.configuration ?? platform.configuration
    }

    // MARK: Session-keyed control
    //
    // The port's control calls take a lease, which ends with the run. The tools outlive it (armed
    // monitors, in-flight commands), so a backend that must act between turns (Stop, a stall alert's
    // Kill button, "is a watch still armed") reaches them by session, through the port's
    // session-keyed requirements.

    /// Whether any `nucleic_monitor` watch is armed for the session.
    public func hasArmedMonitors(session: SessionID) async -> Bool {
        guard let tools = platformTools[session] else { return false }
        return await tools.hasArmedMonitors
    }

    /// Whether the session's `nucleic_monitor` tool has an event sink wired.
    public func hasMonitorSink(session: SessionID) async -> Bool {
        guard let tools = platformTools[session] else { return false }
        return await tools.hasMonitorSink
    }

    /// The user asked to stop: mark it, so a command killed by the stop is not reported as a failure.
    public func noteStopRequested(session: SessionID) async {
        await platformTools[session]?.noteStopRequested()
    }

    /// Reap the commands the session's tools are running.
    public func interruptProcesses(session: SessionID) async {
        await platformTools[session]?.interruptProcesses()
    }

    public func stopArmedMonitors(session: SessionID) async -> [String] {
        guard let tools = platformTools[session] else { return [] }
        return await tools.stopArmedMonitors()
    }

    public func resolveProcessStall(session: SessionID, stallID: String, kill: Bool) async {
        await platformTools[session]?.resolveProcessStall(stallID: stallID, kill: kill)
    }

    /// A containerized lease's relayed control socket, once the workspace port has bound it. Host
    /// shells the platform tools spawn post their hydrashell events there.
    func noteHostShellSocket(forToken token: String, path: String?) async {
        guard let session = entries[token]?.session, let tools = platformTools[session] else { return }
        await tools.setHostShellSocketPath(path)
    }

    public func noteHostShellSocket(_ lease: ToolEndpointLease, path: String?) async {
        await noteHostShellSocket(forToken: lease.token, path: path)
    }

    /// Leases currently held.
    public var activeLeaseCount: Int { entries.count }

    /// The server a lease is registered on, for the workspace port to bind a container's control
    /// socket to it.
    func server(forToken token: String) -> MCPApprovalServer? { entries[token]?.server }

    /// The lease's ``MCPApprovalServer`` as the port's opaque handle. Host-side code that binds a
    /// container's control plane to it, or registers a host-owned route on it, casts it back.
    public func leasedServer(_ lease: ToolEndpointLease) -> (any ToolEndpointServerHandle)? {
        server(forToken: lease.token)
    }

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
            port = WorkspaceGuestContract.nucleicControl.bridgePort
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
        case .vm:
            // A guest cannot reach a host loopback listener, and C1's VM placements are exec-only:
            // a VM-placed run gets a tool endpoint once a guest-reachable listener lands (L2/D6).
            throw BackendError.spawnFailed("a VM placement has no tool endpoint yet")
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
        // The agent hook passthrough: the container's relay posts here only when the hook env names
        // the route (``hookEnv``), so registering it for every interceptor container is inert.
        if case .container(let spec) = request.placement, spec.installGitInterceptor {
            let session = request.sessionID
            await server.registerAgentHook(token: token) { call in
                AgentHookPassthrough.runner.dispatch(call, session: session)
            }
        }
        var launchSpec = request.extensions[MCPLaunchKey.self]
        var skippedServers: [SkippedServer] = []
        if let platform {
            // The report routes first: a plugin's own `shellObserved` below replaces the default
            // `/shell-event` handler when it supplies one.
            if let surface = NucleicReportRoutes.surface(forContainer: request.containerSpec) {
                await reportRoutes(request: request, callbacks: callbacks, platform: platform)
                    .register(on: server, token: token, surface: surface)
            }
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
            let product = await registerProductTools(
                on: server, token: token, request: request, callbacks: callbacks,
                platform: platform)
            tools += product.tools
            // A bridged server that could not be registered has no virtual path, so it is left out of
            // the config document.
            launchSpec = product.registration.advertised(in: launchSpec)
            skippedServers = product.registration.skipped.map {
                SkippedServer(name: $0.name, reason: product.registration.reason)
            }
        }
        await server.bindSession(request.sessionID, token: token)
        entries[token] = Entry(server: server, ownsServer: ownsServer, session: request.sessionID)
        tools = Self.withHostRisks(tools)

        return ToolEndpointLease(
            token: token, url: "http://127.0.0.1:\(port)/mcp",
            mcpConfigJSON: server.mcpConfigJSON(port: port, token: token, launchSpec: launchSpec),
            tools: tools,
            hookEnv: Self.hookEnv(for: request, port: port, token: token),
            serverName: Self.serverName, tokenEnvVar: Self.tokenEnvVar,
            servers: Self.servers(for: launchSpec, port: port), skipped: skippedServers,
            unattended: request.extensions[PlatformToolRunScopeKey.self]?.unattended ?? false,
            blockedNatives: Self.blockedNatives(for: request, tools: tools))
    }

    /// The other MCP servers a client connects to, from the launch document the lease rendered: the
    /// user's bridged servers (served on this endpoint, gated by the host itself) and the servers the
    /// agent launches inside its workspace. `env` is what the agent's process must carry for a
    /// workspace server's launch wrapper to read.
    static func servers(for spec: MCPLaunchSpec?, port: UInt16) -> [AdvertisedServer] {
        var servers: [AdvertisedServer] = []
        for bridged in spec?.bridged ?? [] where bridged.name != "nucleic" {
            servers.append(
                AdvertisedServer(
                    name: bridged.name,
                    transport: .http(
                        url: "http://127.0.0.1:\(port)" + MCPLaunchSpec.bridgedPath(for: bridged.name),
                        bearerEnv: nil),
                    autoApprove: true))
        }
        for local in spec?.containerLocal ?? [] where local.name != "nucleic" {
            let launch = local.harnessLaunch()
            servers.append(
                AdvertisedServer(
                    name: local.name,
                    transport: .stdio(
                        command: launch.command, args: launch.args, env: launch.harnessEnv),
                    workspace: WorkspaceServerLaunch(
                        command: local.command, args: local.args, cwd: local.cwd, env: local.env,
                        secretsPresent: !local.secretEnv.isEmpty)))
        }
        return servers
    }

    /// `tools` with the host's default card risk filled in for every tool `table` names (by its
    /// bare or qualified spelling), so a plugin can classify a leased tool without the app's
    /// classifier. The default is the table's verdict for a call with no arguments: a tool whose
    /// rule reads its input (Obsidian delete, destructive only when `permanent`) reports its
    /// ordinary case here, and `HydrangeaApprovalPolicy.risk` still decides each call.
    static func withHostRisks(
        _ tools: [AdvertisedTool], table: ToolRiskTable = RiskClassifier.hostToolRisks
    ) -> [AdvertisedTool] {
        tools.map { tool in
            let empty = JSONValue.object([:])
            guard tool.risk == nil,
                let risk = table.risk(toolName: tool.name, input: empty)
                    ?? table.risk(toolName: tool.qualifiedName, input: empty)
            else { return tool }
            return AdvertisedTool(
                name: tool.name, qualifiedName: tool.qualifiedName,
                approvalGated: tool.approvalGated, replacesNative: tool.replacesNative,
                longRunning: tool.longRunning, risk: risk)
        }
    }

    /// The native roles the plugin must block. It is every role an advertised tool replaces, plus
    /// `subagentSpawn` whenever the mode demands the block even though no spawner is advertised:
    /// ``NativeSubagentPolicy`` is fail-closed on an Orchestra supervisor whose spawner is missing
    /// this turn, and on a run with the blocking spawner, so the run never falls back to the
    /// provider's own sub-agents.
    static func blockedNatives(
        for request: ToolEndpointRequest, tools: [AdvertisedTool]
    ) -> [NativeToolRole] {
        var roles = Set(tools.flatMap(\.replacesNative))
        if request.extensions[OrchestraActiveKey.self]
            || request.extensions[BlockingWorkerSpawnerKey.self] != nil
        {
            roles.insert(.subagentSpawn)
        }
        let order: [NativeToolRole] = [.subagentSpawn, .monitor, .askUser, .planExit]
        return order.filter(roles.contains) + roles.subtracting(order).sorted { $0.rawValue < $1.rawValue }
    }

    /// Register the platform tools on the leased server, the way a Claude run registers them on its
    /// own, and return what they advertise.
    private func registerPlatformTools(
        on server: MCPApprovalServer, token: String, port: UInt16, request: ToolEndpointRequest,
        callbacks: ToolEndpointCallbacks, platform: PlatformServices
    ) async -> [AdvertisedTool] {
        var run = NucleicPlatformToolRun(request)
        // The container is brought up after the lease, under the spec's logical name, which is the
        // name the monitor spawns its watch in.
        run.activeContainerName = request.containerSpec?.name
        let tools: NucleicPlatformTools
        if let existing = platformTools[request.sessionID] {
            tools = existing
        } else {
            tools = NucleicPlatformTools(
                configuration: configuration(for: request.sessionID, platform: platform),
                processHost: platform.processHost,
                containerManager: platform.containerManager, macVMManager: platform.macVMManager,
                conflictCoordinator: platform.conflictCoordinator,
                approvals: approvals(for: request.sessionID, platform: platform),
                emit: { _, _ in }, cancelRun: {}, shellReport: { _ in })
            platformTools[request.sessionID] = tools
        }
        await tools.bindLeasedContainerExec(leasedExec.router)
        await tools.bindLeasedVMExec(leasedExec.vmRouter)
        // A scratch container's hydrashell events go to the plugin's observer when it has one, else to
        // the same report route the interceptors use.
        let observed = callbacks.shellObserved
        let routes = reportRoutes(request: request, callbacks: callbacks, platform: platform)
        await tools.bind(
            cancelRun: { await callbacks.cancelRun?() },
            shellReport: { calls in
                if let observed {
                    await observed(calls.map(\.observation))
                } else {
                    await routes.handleShellReport(calls)
                }
            })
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
        case .vm:
            break
        }
        await tools.register(on: server, token: token, run: run, link: link)
        await tools.registerMonitor(on: server, token: token, run: run)
        return NucleicPlatformTools.advertisedTools(
            for: run, hasContainerManager: platform.containerManager != nil,
            hasMacVMManager: platform.macVMManager != nil)
    }

    /// The git/gh/command/shell report routes for a leased run: the lock system and the session's
    /// approval broker, with the gates' cards going out through the lease's `emit`.
    private func reportRoutes(
        request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks, platform: PlatformServices
    ) -> NucleicReportRoutes {
        let session = request.sessionID
        let emit = callbacks.emit
        return NucleicReportRoutes(
            editGate: platform.conflictCoordinator,
            conflictCoordinator: platform.conflictCoordinator,
            approvals: approvals(for: session, platform: platform),
            sessionID: { session }, now: configuration(for: session, platform: platform).now,
            emit: { kind, nativeType in emit?(kind, nativeType) },
            autoApprove: NucleicPlatformToolRun(request).autoApprove)
    }

    /// Register the product tools on the leased server, the way a Claude run registers them on its own,
    /// and return what they advertise and what became of the run's bridged servers.
    private func registerProductTools(
        on server: MCPApprovalServer, token: String, request: ToolEndpointRequest,
        callbacks: ToolEndpointCallbacks, platform: PlatformServices
    ) async -> (tools: [AdvertisedTool], registration: MCPBridgedRegistration) {
        let run = NucleicProductToolRun(request)
        let product: NucleicProductTools
        if let existing = productTools[request.sessionID] {
            product = existing
        } else {
            product = NucleicProductTools(
                approvals: approvals(for: request.sessionID, platform: platform),
                now: configuration(for: request.sessionID, platform: platform).now,
                emit: { _, _ in }, cancelRun: {})
            productTools[request.sessionID] = product
        }
        await product.bind(cancelRun: { await callbacks.cancelRun?() })
        await product.configure(
            sessionID: request.sessionID, autoApprove: run.autoApprove, eventSink: callbacks.emit)
        let registration = await product.register(on: server, token: token, run: run)
        return (NucleicProductTools.advertisedTools(for: run), registration)
    }

    public func release(_ lease: ToolEndpointLease) async {
        guard let entry = entries.removeValue(forKey: lease.token) else { return }
        // Only this run's token: a shared control-container server keeps serving the other sessions.
        await entry.server.unregister(token: lease.token)
        // The run's agent is gone, so its host stand-in goes too (after any hooks still queued).
        AgentHookPassthrough.runner.endSession(entry.session)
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
        guard let session = entries[lease.token]?.session else { return }
        await resolveProcessStall(session: session, stallID: stallID, kill: kill)
    }

    public func interruptTools(_ lease: ToolEndpointLease) async {
        guard let session = entries[lease.token]?.session else { return }
        await noteStopRequested(session: session)
        await interruptProcesses(session: session)
    }

    public func stopMonitors(_ lease: ToolEndpointLease) async -> [String] {
        guard let session = entries[lease.token]?.session else { return [] }
        return await stopArmedMonitors(session: session)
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
                commandTracing: ContainerServiceSettings.commandTracingEnabled,
                agentHookPassthrough: AgentHookPassthrough.isEnabled)
        case .host:
            guard CommandInterceptor.hostIsHydrangeaOS else { return [:] }
            return CommandInterceptor.hookEnv(
                host: "127.0.0.1", port: port, token: token, sessionID: request.sessionID,
                commandTracing: false)
        case .vm:
            return [:]
        }
    }
}

/// A lease's server travels through the port as an opaque handle (``HydrangeaToolEndpointPort/leasedServer(_:)``).
extension MCPApprovalServer: ToolEndpointServerHandle {}

// MARK: - Leased exec routing (C5 P10)

/// One `linux_container exec` the session may run on another device's workspace: the container the
/// agent named, the command's shell argv and its working directory. The command's environment is
/// the guest's own: a leased workspace has no control socket to hook (§7).
struct LeasedContainerExec: Sendable {
    let session: SessionID
    let logicalName: String
    let spec: ContainerSpec
    let workdir: String
    let argv: [String]
}

/// Runs a session's container exec on a leased workspace, or answers nil to run it here.
typealias LeasedContainerExecRouter = @Sendable (LeasedContainerExec) async throws -> (any ProcessHandle)?

/// One `mac_vm_exec` / `linux_vm_exec` the session may run on another device's VM (C5, §8.20): the
/// guest OS, the session's VM name here, the resources it would have been given, the command's
/// argv and the guest working directory (the owner's worktree path, where the lease mounts the
/// session's checkout). The shell-event drain, the VM console tail and the computer-use tools stay
/// with a VM on this Mac; a leased command is a command, its output and its exit.
struct LeasedVMExec: Sendable {
    let session: SessionID
    let guestOS: WorkspaceGuestOS
    let logicalName: String
    let cpus: Int
    let memoryGiB: Int
    let workdir: String
    let argv: [String]
    /// This Mac tried to boot the VM and was refused for capacity (the VM cap), so the command
    /// asks a lender instead of failing.
    let localRefused: Bool
}

/// Runs a session's VM exec on a leased guest, or answers nil to run it here.
typealias LeasedVMExecRouter = @Sendable (LeasedVMExec) async throws -> (any ProcessHandle)?

/// The endpoint's seam for leased execs. Tools registered before the app has configured leasing
/// still consult whatever is installed when a command runs, so leasing never depends on order.
final class NucleicLeasedExecRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var route: LeasedContainerExecRouter?
    private var vmRoute: LeasedVMExecRouter?
    private var ender: (@Sendable (SessionID) async -> Void)?

    /// The VM tools' router (C5 §8.20), installed beside the container one.
    func installVM(route: LeasedVMExecRouter?) {
        lock.withLock { self.vmRoute = route }
    }

    var vmRouter: LeasedVMExecRouter {
        { [self] exec in
            guard let route = lock.withLock({ self.vmRoute }) else { return nil }
            return try await route(exec)
        }
    }

    func install(
        route: LeasedContainerExecRouter?, end: (@Sendable (SessionID) async -> Void)?
    ) {
        lock.withLock {
            self.route = route
            self.ender = end
        }
    }

    var router: LeasedContainerExecRouter {
        { [self] exec in
            guard let route = lock.withLock({ self.route }) else { return nil }
            return try await route(exec)
        }
    }

    /// The session ended: its leased workspaces are released.
    func end(_ session: SessionID) async {
        guard let ender = lock.withLock({ self.ender }) else { return }
        await ender(session)
    }
}

extension NucleicToolEndpoint {
    /// The plugin kit's adoption seam (A2 P11b, A3's broker ownership) for a backend that owns its
    /// approval coordinator and tool limits: before the session's lease, the endpoint adopts them
    /// (``adopt(approvals:configuration:for:)``), so the leased tools raise their cards on the
    /// coordinator the backend's `respond` resolves. A foreign host's endpoint is left alone.
    struct Adoption: AgentLeaseAdoption {
        let approvals: ApprovalCoordinator
        let configuration: NucleicPlatformToolConfiguration

        func adopt(session: SessionID, on endpoint: any HydrangeaToolEndpointPort) async {
            guard let endpoint = endpoint as? NucleicToolEndpoint else { return }
            await endpoint.adopt(approvals: approvals, configuration: configuration, for: session)
        }
    }
}

private extension ToolEndpointRequest {
    /// The container the run executes in, or nil for a host run.
    var containerSpec: ContainerSpec? {
        if case .container(let spec) = placement { return spec }
        return nil
    }
}

// C5 P11: owner-side tunnel acceptance. The grantor supplies only a path and body; this owner
// selects the live per-run token and loopback address from its own endpoint lease.
extension NucleicToolEndpoint {
    public func acceptRunLease(_ lease: ToolEndpointLease, path: String, body: Data)
        async throws -> HydrangeaToolServer.RunLeaseHTTPReply {
        guard entries[lease.token] != nil, path.hasPrefix("/"), !path.hasPrefix("//"),
              var target = URLComponents(string: lease.url),
              target.host == "127.0.0.1", target.scheme == "http"
        else { throw BackendError.notRunning }
        target.path = path
        target.query = nil
        guard let url = target.url else { throw BackendError.notRunning }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12 * 60 * 60 // A card may wait; lease teardown owns cancellation.
        request.httpMethod = "POST"
        request.setValue("Bearer \(lease.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BackendError.notRunning }
        return HydrangeaToolServer.RunLeaseHTTPReply(status: http.statusCode,
            contentType: http.value(forHTTPHeaderField: "Content-Type"), body: data)
    }
}
