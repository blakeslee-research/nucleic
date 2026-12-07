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
        #expect(
            ACPAgent.all.map(\.backend) == [.opencode, .openclaw, .hermes, .cursorAgent, .antigravity])
        #expect(ACPAgent.all.filter { $0.backend != .antigravity }.allSatisfy { $0.launchArgs == ["acp"] })
    }

    /// Antigravity's terms forbid using its OAuth tokens outside its runtime, so the profile must
    /// never give the host a reason to touch that login: no credential file, no seeded home dirs,
    /// no handshake-driven sign-in. It runs the unmodified `agy` in its documented ACP mode, in the
    /// sandbox like every other agent.
    @Test func antigravityNeverHandlesItsOwnLogin() {
        let agent = ACPAgent.antigravity
        #expect(agent.backend == .antigravity)
        #expect(agent.executable == "agy")
        #expect(agent.launchArgs == ["acp", "--process-per-session"])
        #expect(agent.sku == "antigravity")
        #expect(BackendID.forModel(agent.sku) == .antigravity)
        #expect(agent.containerHomeDirs.isEmpty)
        #expect(agent.credentialFile == nil)
        #expect(agent.authenticationIsManagedByAgent)
        #expect(!agent.authenticatesOnHandshake)
        #expect(agent.supportsContainerizedRuns)
        #expect(
            agent.apiKeyAuthentication
                == .init(environmentVariable: "GEMINI_API_KEY", methodID: "gemini-api-key"))
    }

    /// `agy acp`'s real `initialize` reply (1.5.25) lists every method even when signed in, with
    /// browser OAuth first.
    private static let antigravityInitialize: JSONValue = .object([
        "authMethods": .array(
            ["oauth-personal", "oauth-business", "gemini-api-key", "agent-platform"].map {
                .object(["id": .string($0)])
            })
    ])

    @Test func antigravityHandshakeNeverStartsASignIn() {
        #expect(
            ACPProtocol.handshakeAuthMethod(
                agent: .antigravity, initializeResult: Self.antigravityInitialize,
                launchEnvironment: [:]) == nil)
        #expect(
            ACPProtocol.handshakeAuthMethod(
                agent: .antigravity, initializeResult: Self.antigravityInitialize,
                launchEnvironment: ["GEMINI_API_KEY": "  \n"]) == nil)
    }

    @Test func antigravityHandshakeSelectsTheAPIKeyMethodWhenTheKeyIsPresent() {
        #expect(
            ACPProtocol.handshakeAuthMethod(
                agent: .antigravity, initializeResult: Self.antigravityInitialize,
                launchEnvironment: ["GEMINI_API_KEY": "k"]) == "gemini-api-key")
        // A method the agent didn't advertise is never sent.
        #expect(
            ACPProtocol.handshakeAuthMethod(
                agent: .antigravity,
                initializeResult: .object(["authMethods": .array([.object(["id": .string("oauth-personal")])])]),
                launchEnvironment: ["GEMINI_API_KEY": "k"]) == nil)
    }

    @Test func otherAgentsStillTakeTheFirstAdvertisedMethod() {
        #expect(
            ACPProtocol.handshakeAuthMethod(
                agent: .opencode, initializeResult: Self.antigravityInitialize,
                launchEnvironment: [:]) == "oauth-personal")
        #expect(
            ACPProtocol.handshakeAuthMethod(
                agent: .opencode, initializeResult: .object([:]), launchEnvironment: [:]) == nil)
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
