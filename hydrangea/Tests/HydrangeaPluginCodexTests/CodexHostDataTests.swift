import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport

@testable import HydrangeaPluginCodex

/// A2 P11b: what the Codex backends take from their host as data, and the rules they keep. The
/// embedding app's `CodexAppServerBackendTests`/`CodexRuntimeEnvironmentTests` pin the same rules
/// through its forwarders.
@Suite struct CodexHostDataTests {
    private let session = SessionID(rawValue: "codex-host-session")

    private func host(policy: AgentHostPolicy = AgentHostPolicy()) -> AgentBackendHost {
        let runtime = FakeRuntimeHost()
        return AgentBackendHost(
            runtime: runtime, hostRuns: AgentProcessHost(), approvals: FakeApprovalBroker(),
            policy: policy, toolEndpoint: { runtime.endpoint },
            workspaces: { _ in runtime.workspaceExec }, approvalPolicy: runtime.policy)
    }

    // MARK: Isolation inside a host's container

    @Test func theContainerIsTheIsolationBoundary() {
        #expect(CodexSandbox.sandboxMode(containerized: true, requested: .readOnly) == .fullAccess)
        #expect(CodexSandbox.sandboxMode(containerized: false, requested: nil) == .workspaceWrite)
        #expect(CodexSandbox.sandboxMode(containerized: false, requested: .readOnly) == .readOnly)
        #expect(CodexSandbox.execIsolationArgs(containerized: true, requested: .readOnly)
            == ["--dangerously-bypass-approvals-and-sandbox"])
        #expect(CodexSandbox.execIsolationArgs(containerized: false, requested: nil)
            == ["--sandbox", "workspace-write", "--ask-for-approval", "never"])
    }

    @Test func onlyTheSubagentRoleDisablesCodexsMultiAgentFeatures() {
        #expect(CodexSandbox.nativeLaunchArguments(blocking: []).isEmpty)
        #expect(CodexSandbox.nativeLaunchArguments(blocking: [.subagentSpawn])
            == ["--disable", "multi_agent", "--disable", "multi_agent_v2"])
    }

    // MARK: Effort and gated servers

    @Test func maxEffortIsTheHostsCallAndUnknownEffortsAreDropped() {
        func accepted(_ effort: String?, _ model: String? = "gpt", pro: Bool = false, max: Bool) -> String? {
            CodexAppServerBackend.acceptedReasoningEffort(
                effort, model: model, codexPro: pro, supportsMaxEffort: { _ in max })
        }
        #expect(accepted("max", max: true) == "max")
        #expect(accepted("max", max: false) == nil)
        #expect(accepted("HIGH", max: false) == "high")
        #expect(accepted("turbo", max: true) == nil)
        #expect(accepted(nil, max: true) == nil)
        #expect(accepted("ultra", "gpt-6.1-sol", pro: true, max: false) == "ultra")
        #expect(accepted("ultra", "gpt-6.1-sol", pro: false, max: true) == nil)
    }

    @Test func anApprovalNamingAGatedServerIsRecognizedWhereverItSaysSo() {
        func concerns(_ params: JSONValue, _ servers: Set<String> = ["host"]) -> Bool {
            CodexAppServerBackend.concernsGatedServer(
                JSONRPCConnection.InboundRequest(id: .number(1), method: "x", params: params),
                serverNames: servers)
        }
        #expect(concerns(["server": "host"]))
        #expect(concerns(["toolName": "mcp__host__run"]))
        #expect(concerns(["permissions": [["mcpToolCall": ["connectorName": "host"]]]]))
        #expect(concerns(["toolTitle": "mcp__bridged__x"], ["bridged"]))
        // A generic key never matches a bare server name, and a title needs the qualified prefix.
        #expect(!concerns(["name": "host"]))
        #expect(!concerns(["toolTitle": "host: push"]))
        #expect(!concerns(["server": "other"]))
    }

    // MARK: Host data

    @Test func thePlainHostDataIsAHostWithNoneOfItsOwn() async {
        let data = CodexHostData()
        let run = RunSpec(
            sessionID: session, worktree: "/w", prompt: AgentInput(parts: []),
            appendSystemPrompt: "base", extensions: RunExtensions())
        #expect(data.developerInstructions(run, true) == "base")
        #expect(data.contextWindowArguments("gpt").isEmpty)
        #expect(!data.supportsMaxEffort("gpt"))
        #expect(data.subscriptionPlanWithoutHost() == nil)
        #expect(data.joinsLockSystem)
        #expect(!data.hostRunLeasesTools(run))
        let call = PreToolUseCall(toolName: "apply_patch", input: [:], toolUseID: nil, cwd: "/w")
        #expect(await data.preToolUseGate(call, session, "/w") == .allow)
    }

    @Test func stepBoundariesFollowTheHostUnlessTheConfigurationSays() {
        func supports(_ configured: Bool?, host value: Bool) -> Bool {
            CodexAppServerBackend(
                configuration: .init(stepBoundaries: configured),
                backendHost: host(policy: AgentHostPolicy(stepBoundaries: value))
            ).supportsStepBoundaries
        }
        #expect(supports(nil, host: true))
        #expect(!supports(nil, host: false))
        #expect(!supports(false, host: true))
        #expect(supports(true, host: false))
        #expect(CodexAppServerBackend.Configuration().stepBoundarySetting == nil)
    }

    @Test func thePlainResumeRunKeepsTheResumesExtensions() {
        var extensions = RunExtensions()
        extensions[CodexResumeMarker.self] = "kept"
        let run = CodexHostData.plainResumeRun(ResumeSpec(
            sessionID: session, backendSessionID: "thread", worktree: "/w", model: "gpt",
            effort: "high", autoApprove: true, extensions: extensions))
        #expect(run.sessionID == session && run.worktree == "/w")
        #expect(run.model == "gpt" && run.effort == "high" && run.autoApprove)
        #expect(run.prompt.parts.isEmpty)
        #expect(run.extensions[CodexResumeMarker.self] == "kept")
    }
}

private enum CodexResumeMarker: RunExtensionKey { static let defaultValue = "" }
