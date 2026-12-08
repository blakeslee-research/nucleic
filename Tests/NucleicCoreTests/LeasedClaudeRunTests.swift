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

    // MARK: Approval policy through the host (A2 P7 follow-ups)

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
