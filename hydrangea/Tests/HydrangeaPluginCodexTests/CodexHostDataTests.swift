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

    // MARK: Effort and gated servers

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

}
