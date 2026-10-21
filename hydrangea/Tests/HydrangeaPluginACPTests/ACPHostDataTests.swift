import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport

@testable import HydrangeaPluginACP

/// A2 P11b: the ACP backend's profiles and host data. The built-in profiles moved with the backend;
/// where the user's custom agent is configured is the host's, which hands the plugin the values.
@Suite struct ACPHostDataTests {
    private let session = SessionID(rawValue: "acp-host-session")

    @Test func theBuiltInProfilesKeepTheirOrderAndIds() {
        #expect(ACPAgent.all.map(\.backend) == [.opencode, .openclaw, .hermes, .cursorAgent])
        #expect(ACPAgent.all.allSatisfy { $0.launchArgs == ["acp"] })
    }

    @Test func theCustomProfileComesFromTheHostsValues() {
        let custom = ACPAgent.custom(
            executable: "  /opt/bin/my-agent  ", arguments: #"--mode acp --name "two words" ''"#)
        #expect(custom.backend == .acp)
        #expect(custom.executable == "/opt/bin/my-agent")
        #expect(custom.launchArgs == ["--mode", "acp", "--name", "two words", ""])
        #expect(custom.sku == "acp-agent")
        #expect(custom.authenticationIsManagedByAgent)
        #expect(custom.containerHomeDirs.isEmpty && custom.authEnvVars.isEmpty)
        #expect(custom.credentialFile == nil)
        // An unset or blank executable falls back to the generic name.
        #expect(ACPAgent.custom(executable: nil, arguments: "").executable == "acp-agent")
        #expect(ACPAgent.custom(executable: "   ", arguments: "").launchArgs.isEmpty)
    }

    @Test func argumentsSplitWithoutAShell() {
        #expect(ACPAgent.splitArguments(#"a\ b 'c d' "e\"f""#) == ["a b", "c d", #"e"f"#])
        #expect(ACPAgent.splitArguments("  ") == [])
    }

    @Test func thePlainResumeRunKeepsTheResumesExtensions() {
        var extensions = RunExtensions()
        extensions[ACPResumeMarker.self] = 3
        let run = ACPHostData.plainResumeRun(ResumeSpec(
            sessionID: session, backendSessionID: "acp-native", worktree: "/w",
            prompt: AgentInput(text: "next"), autoApprove: true, extensions: extensions))
        #expect(run.sessionID == session && run.worktree == "/w" && run.autoApprove)
        #expect(run.prompt.parts.count == 1)
        #expect(run.extensions[ACPResumeMarker.self] == 3)
    }

    @Test func aHostBuiltBackendLeavesTheClientNameToItsHost() {
        let runtime = FakeRuntimeHost()
        let backend = ACPBackend(
            configuration: .init(agent: .hermes),
            backendHost: AgentBackendHost(
                runtime: runtime, hostRuns: AgentProcessHost(), approvals: FakeApprovalBroker(),
                policy: AgentHostPolicy(clientName: "host-app"),
                toolEndpoint: { runtime.endpoint }, workspaces: { _ in runtime.workspaceExec },
                approvalPolicy: runtime.policy))
        // The configuration names no client of its own: the handshake reports the host's.
        #expect(ACPBackend.Configuration().clientName == nil)
        #expect(backend.capabilities.nativeResume)
    }
}

private enum ACPResumeMarker: RunExtensionKey { static let defaultValue = 0 }
