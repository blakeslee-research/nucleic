import Foundation
import Testing

@testable import NucleicCore

/// Platform plan A2, slice P5: the Claude backend leases its run's tool endpoint from the host
/// instead of registering on a server of its own. These pin what a leased run consumes from the lease:
/// the additive lease fields, the fail-closed native-subagent rule, the pre-allow filter, and the
/// RunSpec-keyed unattended flag.
@Suite struct LeasedClaudeRunTests {
    static func endpoint() -> NucleicToolEndpoint {
        RegisteredToolListGoldenTests.leaseEndpoint()
    }

    static func lease(
        _ run: RunSpec, on endpoint: NucleicToolEndpoint
    ) async throws -> ToolEndpointLease {
        try await endpoint.lease(
            RegisteredToolListGoldenTests.hostRequest(run), callbacks: ToolEndpointCallbacks())
    }

    static func plainRun(_ label: String, mcp: MCPLaunchSpec? = nil) -> RunSpec {
        RunSpec(
            sessionID: SessionID(rawValue: "p5-\(label)"), worktree: "/repo",
            prompt: AgentInput(parts: []), mcp: mcp)
    }

    // MARK: Fail-closed native sub-agent rule

    /// An Orchestra supervisor whose spawner is missing this turn advertises no `nucleic_worker`, so
    /// no tool carries `.subagentSpawn`; the lease still says to block it, which is what
    /// the retired `NativeSubagentPolicy.applies` always said.
    @Test func supervisorWithoutSpawnerStillBlocksNativeSubagents() async throws {
        let endpoint = Self.endpoint()
        let run = RunSpec(
            sessionID: SessionID(rawValue: "p5-nospawner"), worktree: "/repo",
            prompt: AgentInput(parts: []), orchestraActive: true)
        let lease = try await Self.lease(run, on: endpoint)
        #expect(!lease.tools.contains { $0.name == MCPApprovalServer.orchestraWorkerToolName })
        #expect(lease.tools.allSatisfy { !$0.replacesNative.contains(.subagentSpawn) })
        #expect(lease.blockedNatives.contains(.subagentSpawn))
        #expect(lease.nativeRolesToBlock.contains(.subagentSpawn))
        #expect(run.orchestraActive)
        #expect(NativeSubagentPolicy.codexLaunchArguments(blocking: lease.nativeRolesToBlock)
            == ["--disable", "multi_agent", "--disable", "multi_agent_v2"])
        await endpoint.release(lease)
        await endpoint.endSession(run.sessionID)
    }

    /// For every combination the lease's verdict is the fail-closed rule the retired
    /// `NativeSubagentPolicy.applies` stated (an Orchestra supervisor, or a run with the blocking
    /// spawner), and the launch switch rendered from it is the policy's own spelling.
    @Test func leaseVerdictMatchesTheNativeSubagentPolicy() async throws {
        let endpoint = Self.endpoint()
        let runs: [(String, RunSpec)] = [
            ("plain", Self.plainRun("plain")),
            ("supervisor", RegisteredToolListGoldenTests.supervisorRun(label: "verdict-sup")),
            ("worker", RegisteredToolListGoldenTests.workerRun(label: "verdict-worker")),
            (
                "supervisor-no-spawner",
                RunSpec(
                    sessionID: SessionID(rawValue: "p5-verdict-nospawn"), worktree: "/repo",
                    prompt: AgentInput(parts: []), orchestraActive: true)
            ),
        ]
        for (label, run) in runs {
            let lease = try await Self.lease(run, on: endpoint)
            let blocks = lease.nativeRolesToBlock.contains(.subagentSpawn)
            let expected = run.orchestraActive || run.blockingWorkerSpawner != nil
            #expect(blocks == expected, "verdict for \(label)")
            #expect(
                ClaudeCodeBackend.nativeLaunchArguments(blocking: lease.nativeRolesToBlock)
                    == NativeSubagentPolicy.claudeLaunchArguments(blocking: lease.nativeRolesToBlock),
                "launch arguments for \(label)")
            #expect(
                NativeSubagentPolicy.codexLaunchArguments(blocking: lease.nativeRolesToBlock).isEmpty
                    == !expected, "codex launch arguments for \(label)")
            #expect(
                NativeSubagentPolicy.grokLaunchArguments(blocking: lease.nativeRolesToBlock).isEmpty
                    == !expected, "grok launch arguments for \(label)")
            await endpoint.release(lease)
            await endpoint.endSession(run.sessionID)
        }
    }

    // MARK: servers / skipped / unattended

    @Test func bridgedAndWorkspaceServersArriveAsLeaseData() async throws {
        let bridged = MCPBridgedServer(
            config: MCPServerConfig(
                id: "linear-id", name: "linear", source: .nucleic,
                transport: .http(url: URL(string: "https://example.com/linear")!, headers: [:])))
        let local = MCPContainerServer(
            id: "fs-id", name: "fs", command: "/usr/bin/fs-server", args: ["--root", "/work"])
        let spec = MCPLaunchSpec(bridged: [bridged], containerLocal: [local])
        let servers = NucleicToolEndpoint.servers(for: spec, port: 4242)
        #expect(servers.map(\.name) == ["linear", "fs"])
        #expect(
            servers[0].transport
                == .http(url: "http://127.0.0.1:4242/mcp/servers/linear", bearerEnv: nil))
        #expect(servers[0].autoApprove)
        #expect(servers[1].transport == .stdio(command: "/usr/bin/fs-server", args: ["--root", "/work"], env: [:]))
        #expect(!servers[1].autoApprove)
        #expect(NucleicToolEndpoint.servers(for: nil, port: 1).isEmpty)

        // Through a real lease. No bridge is wired in a test, so the bridged server cannot be
        // registered: it is reported as skipped and left out of both the document and `servers`, while
        // the workspace server stays.
        let endpoint = Self.endpoint()
        let lease = try await Self.lease(Self.plainRun("servers", mcp: spec), on: endpoint)
        #expect(lease.servers.map(\.name) == ["fs"])
        #expect(lease.skipped.map(\.name) == ["linear"])
        let document = try JSONValue(parsing: Data(lease.mcpConfigJSON.utf8))
        #expect(document["mcpServers"]?["nucleic"] != nil)
        #expect(document["mcpServers"]?["fs"] != nil)
        #expect(document["mcpServers"]?["linear"] == nil)
        await endpoint.release(lease)
        await endpoint.endSession(SessionID(rawValue: "p5-servers"))
    }

    @Test func unattendedComesFromTheRunScope() async throws {
        let endpoint = Self.endpoint()
        let supervisor = RunSpec(
            sessionID: SessionID(rawValue: "p5-unattended"), worktree: "/repo",
            prompt: AgentInput(parts: []), orchestraActive: true)
        let unattended = try await Self.lease(supervisor, on: endpoint)
        #expect(unattended.unattended)
        #expect(PlatformToolRunScope(supervisor).unattended)
        await endpoint.release(unattended)
        await endpoint.endSession(supervisor.sessionID)

        let chat = Self.plainRun("attended")
        let attended = try await Self.lease(chat, on: endpoint)
        #expect(!attended.unattended)
        #expect(!PlatformToolRunScope(chat).unattended)
        await endpoint.release(attended)
        await endpoint.endSession(chat.sessionID)

        // The platform tools read the scope, not the Orchestra keys: a scope-less request is attended.
        let bare = ToolEndpointRequest(
            sessionID: SessionID(rawValue: "p5-bare"), backend: .claudeCode, placement: .host,
            grants: PlatformToolGrants(),
            extensions: RunExtensions().withPlatformToolRunScope(
                PlatformToolRunScope(worktree: "/repo", autoApprove: false, unattended: true)))
        #expect(NucleicPlatformToolRun(bare).unattended)
        #expect(!NucleicPlatformToolRun(RegisteredToolListGoldenTests.hostRequest(chat)).unattended)
    }

    // MARK: Pre-allow filter

    @Test func preAllowListIsLimitedToWhatTheLeaseAdvertises() {
        let advertised = [
            AdvertisedTool(
                name: "host_exec", qualifiedName: MCPApprovalServer.qualifiedHostExecToolName,
                approvalGated: true),
            AdvertisedTool(
                name: "nucleic_worker",
                qualifiedName: MCPApprovalServer.qualifiedOrchestraWorkerToolName,
                approvalGated: false, replacesNative: [.subagentSpawn]),
        ]
        let candidates = [
            "Read", "mcp__linear",
            MCPApprovalServer.qualifiedHostExecToolName,
            MCPApprovalServer.qualifiedMacVMExecToolName,
            MCPApprovalServer.qualifiedOrchestraWorkerToolName,
            MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName,
            MCPApprovalServer.qualifiedLinuxContainerToolName,
        ]
        #expect(
            ClaudeCodeBackend.leasedAllowedTools(
                candidates, advertised: advertised, serverName: "nucleic")
                == [
                    "Read", "mcp__linear", MCPApprovalServer.qualifiedHostExecToolName,
                    MCPApprovalServer.qualifiedOrchestraWorkerToolName,
                    MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName,
                ])
        // Without the current worker tool the legacy spelling goes too.
        #expect(
            ClaudeCodeBackend.leasedAllowedTools(
                [MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName],
                advertised: [], serverName: "nucleic").isEmpty)
    }

    // MARK: Session-keyed control

    @Test func monitorStateIsReachableBySessionAfterTheLeaseEnds() async throws {
        let endpoint = Self.endpoint()
        let run = RegisteredToolListGoldenTests.Scenario(label: "p5-monitor").runSpec()
        let lease = try await Self.lease(run, on: endpoint)
        #expect(await endpoint.hasMonitorSink(session: run.sessionID))
        #expect(!(await endpoint.hasArmedMonitors(session: run.sessionID)))
        await endpoint.release(lease)
        // The tools outlive the lease, like the actor they used to live on.
        #expect(await endpoint.hasMonitorSink(session: run.sessionID))
        #expect(await endpoint.stopArmedMonitors(session: run.sessionID).isEmpty)
        await endpoint.endSession(run.sessionID)
        #expect(!(await endpoint.hasMonitorSink(session: run.sessionID)))
    }

    // MARK: One resolution path (A2 P6 follow-up)

    /// Every backend, Claude included, resolves its endpoint through `NucleicToolEndpoint.resolved`: a
    /// threaded host's endpoint is used as is, and without a host each backend gets a private one.
    @MainActor @Test func resolvedEndpointIsTheHostsWhenThreadedElseAPrivateOne() {
        let host = AppStore.makeRuntimeHost(
            containerManager: nil, claudeCredentialBroker: nil, conflictCoordinator: nil)
        let approvals = ApprovalCoordinator()
        let shared = NucleicToolEndpoint.resolved(
            host: host, processHost: ProcessHost(), containerManager: nil, macVMManager: nil,
            conflictCoordinator: nil, approvalServerRegistry: nil, approvals: approvals,
            configuration: NucleicPlatformToolConfiguration())
        #expect((shared as? NucleicToolEndpoint) === host.toolEndpointAdapter)

        let first = NucleicToolEndpoint.resolved(
            host: nil, processHost: ProcessHost(), containerManager: nil, macVMManager: nil,
            conflictCoordinator: nil, approvalServerRegistry: nil, approvals: approvals)
        let second = NucleicToolEndpoint.resolved(
            host: nil, processHost: ProcessHost(), containerManager: nil, macVMManager: nil,
            conflictCoordinator: nil, approvalServerRegistry: nil, approvals: approvals)
        let firstEndpoint = first as? NucleicToolEndpoint
        #expect(firstEndpoint != nil)
        #expect(firstEndpoint !== host.toolEndpointAdapter)
        #expect(firstEndpoint !== (second as? NucleicToolEndpoint))
    }

    /// The workspace port a backend's container run launches through (A2 P6) resolves the same way:
    /// a threaded host's port as is, else a private port per run over the backend's own manager.
    @MainActor @Test func resolvedWorkspacesAreTheHostsWhenThreadedElseAPrivatePort() {
        let host = AppStore.makeRuntimeHost(
            containerManager: nil, claudeCredentialBroker: nil, conflictCoordinator: nil)
        let shared = NucleicWorkspaceExec.resolved(
            host: host, processHost: ProcessHost(), containerManager: nil,
            endpoint: host.toolEndpoint)
        #expect((shared as? NucleicWorkspaceExec) === host.workspaceExecAdapter)

        let endpoint = NucleicToolEndpoint(registry: ApprovalServerRegistry())
        let first = NucleicWorkspaceExec.resolved(
            host: nil, processHost: ProcessHost(), containerManager: nil, endpoint: endpoint)
        let second = NucleicWorkspaceExec.resolved(
            host: nil, processHost: ProcessHost(), containerManager: nil, endpoint: endpoint)
        let firstPort = first as? NucleicWorkspaceExec
        #expect(firstPort != nil)
        #expect(firstPort !== host.workspaceExecAdapter)
        #expect(firstPort !== (second as? NucleicWorkspaceExec))
        // The placement decision reads the resolved port (A2 P9 prep): no manager, no containers.
        #expect(!shared.servesContainers)
        #expect(!first.servesContainers)
    }

    /// The app alias is the plugin kit's host-neutral resolution: a host's port wins and the
    /// fallback is never built; without a host the fallback is the port.
    @Test func theKitResolutionBacksTheAppAlias() {
        let threaded = NucleicRuntimeHost(
            containerManager: nil,
            credentials: NucleicCredentialPort(sources: .init(claude: nil, codexPlan: { nil })),
            conflictCoordinator: nil)
        var built = 0
        let viaHost = RunWorkspaces.resolved(host: threaded) {
            built += 1
            return NucleicWorkspaceExec(containerManager: nil, endpoint: nil)
        }
        #expect(built == 0)
        #expect((viaHost as? NucleicWorkspaceExec) === threaded.workspaceExecAdapter)
        let fallback = NucleicWorkspaceExec(containerManager: nil, endpoint: nil)
        let hostless = RunWorkspaces.resolved(host: nil) { fallback }
        #expect((hostless as? NucleicWorkspaceExec) === fallback)
    }

    /// A backend holding only the port reaches what it used to reach by the concrete type: the lease's
    /// server handle (Claude's step hook; the container control plane binds through the workspace
    /// port since A2 P6), the cards on its own coordinator, and the session-keyed controls after the
    /// lease ends.
    @Test func thePortCarriesTheServerAndTheSessionControls() async throws {
        let approvals = ApprovalCoordinator()
        let port = NucleicToolEndpoint.resolved(
            host: nil, processHost: ProcessHost(), containerManager: nil, macVMManager: nil,
            conflictCoordinator: nil, approvalServerRegistry: nil, approvals: approvals,
            configuration: NucleicPlatformToolConfiguration())
        let endpoint = try #require(port as? NucleicToolEndpoint)
        let run = RegisteredToolListGoldenTests.Scenario(label: "p6-port").runSpec()
        let lease = try await port.leaseForRun(
            run, backend: .claudeCode, placement: .host, approvals: approvals,
            configuration: NucleicPlatformToolConfiguration(), callbacks: ToolEndpointCallbacks())

        let server = try #require(await port.leasedServer(lease) as? MCPApprovalServer)
        #expect(server === (await endpoint.server(forToken: lease.token)))
        #expect(await port.hasMonitorSink(session: run.sessionID))
        #expect(!(await port.hasArmedMonitors(session: run.sessionID)))

        await port.release(lease)
        #expect(await port.leasedServer(lease) == nil)
        #expect(await port.hasMonitorSink(session: run.sessionID))
        #expect(await port.stopArmedMonitors(session: run.sessionID).isEmpty)
        await port.endSession(run.sessionID)
        #expect(!(await port.hasMonitorSink(session: run.sessionID)))
    }

    // MARK: Approval policy through the host (A2 P7 follow-ups)

    /// The host fills each leased tool's default card risk from its table: the Obsidian tools carry
    /// theirs, every other tool keeps `nil` for the policy to decide at call time.
    @Test func leasedObsidianToolsCarryTheHostsDefaultRisk() async throws {
        let endpoint = Self.endpoint()
        let run = RegisteredToolListGoldenTests.supervisorRun(label: "risk-fill")
        let lease = try await Self.lease(run, on: endpoint)
        let risks = Dictionary(uniqueKeysWithValues: lease.tools.map { ($0.name, $0.risk) })
        #expect(risks[MCPApprovalServer.obsidianReadToolName] == .readOnly)
        #expect(risks[MCPApprovalServer.obsidianWriteToolName] == .write)
        #expect(risks[MCPApprovalServer.obsidianDeleteToolName] == .write)
        #expect(risks[MCPApprovalServer.obsidianPluginsToolName] == .execute)
        // Not in the table: left to the policy.
        for tool in lease.tools {
            #expect(
                (tool.risk != nil) == tool.name.hasPrefix("obsidian_"),
                "\(tool.name) risk \(String(describing: tool.risk))")
        }
        await endpoint.release(lease)
        await endpoint.endSession(run.sessionID)
    }

    /// Codex's review approval classifies and titles through the policy it is handed, so a host's
    /// own policy decides the card, not the app classifier.
    @Test func codexReviewApprovalGoesThroughThePolicy() {
        struct StubPolicy: HydrangeaApprovalPolicy {
            func risk(toolName: String, input: JSONValue) -> Risk { .network }
            func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool { false }
            func title(toolName: String, input: JSONValue) -> String { "host: \(toolName)" }
        }
        let request = JSONRPCConnection.InboundRequest(
            id: .string("1"), method: "item/commandExecution/requestApproval",
            params: .object(["command": .string("rm -rf build/")]))
        let viaHost = CodexAppServerBackend.reviewApprovalFields(request, policy: StubPolicy())
        #expect(viaHost.toolName == "Bash")
        #expect(viaHost.title == "host: Bash")
        #expect(viaHost.risk == .network)

        let viaApp = CodexAppServerBackend.reviewApprovalFields(
            request, policy: NucleicApprovalPolicyAdapter.resolved(nil))
        #expect(viaApp.title == RiskClassifier.title(toolName: "Bash", input: viaApp.input))
        #expect(viaApp.risk == RiskClassifier.classify(toolName: "Bash", input: viaApp.input))
        #expect(viaApp.risk == .destructive)

        // A file-change approval is not classified at all.
        let patch = JSONRPCConnection.InboundRequest(
            id: .string("2"), method: "item/fileChange/requestApproval",
            params: .object(["reason": .string("tidy")]))
        let fields = CodexAppServerBackend.reviewApprovalFields(patch, policy: StubPolicy())
        #expect(fields.toolName == "Edit" && fields.title == "tidy" && fields.risk == .write)
    }
}
