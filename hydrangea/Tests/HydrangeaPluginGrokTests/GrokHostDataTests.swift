import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport

@testable import HydrangeaPluginGrok

/// A2 P11b: what the Grok Build backend takes from its host as data. The defaults are a host with
/// none of its own; the embedding app supplies its file names, markers, route and wording.
@Suite struct GrokHostDataTests {
    private let session = SessionID(rawValue: "grok-host-session")

    @Test func thePlainEffortMappingPassesThroughAndMapsAuto() {
        #expect(GrokHostData.plainReasoningEffort(nil) == nil)
        #expect(GrokHostData.plainReasoningEffort("") == nil)
        #expect(GrokHostData.plainReasoningEffort("auto") == "high")
        #expect(GrokHostData.plainReasoningEffort("low") == "low")
        #expect(GrokHostData().reasoningEffort("auto") == "high")
    }

    @Test func thePlainHostDataNamesNothingOfAProduct() {
        let data = GrokHostData()
        #expect(data.hookNaming.filePrefix == "agent")
        #expect(data.hookNaming.configEnvironmentKey == "GROK_AGENT_HOOK_CONFIG")
        #expect(data.hookNaming.bridgeName == "the host")
        #expect(data.mcpMarkers.begin == "# >>> host (managed; do not edit) >>>")
        #expect(data.mcpMarkers.end == "# <<< host <<<")
        #expect(data.preToolUsePath == "/pre-tool-use")
        #expect(data.deniedReason == "Denied by the user")
        #expect(data.cancelledReason == "Run cancelled by the user")
    }

    @Test func thePlainResumeRunKeepsTheResumesExtensions() {
        var extensions = RunExtensions()
        extensions[GrokResumeMarker.self] = true
        let run = GrokHostData.plainResumeRun(ResumeSpec(
            sessionID: session, backendSessionID: "grok-native", worktree: "/w", model: "grok-5",
            allowHostExec: true, extensions: extensions))
        #expect(run.sessionID == session && run.worktree == "/w" && run.model == "grok-5")
        #expect(run.allowHostExec)
        #expect(run.extensions[GrokResumeMarker.self])
    }

    @Test func aHostBuiltBackendTakesItsApprovalsFromItsHost() async throws {
        let runtime = FakeRuntimeHost()
        let broker = FakeApprovalBroker()
        let backend = GrokBuildBackend(
            configuration: .init(),
            backendHost: AgentBackendHost(
                runtime: runtime, hostRuns: AgentProcessHost(), approvals: broker,
                toolEndpoint: { runtime.endpoint }, workspaces: { _ in runtime.workspaceExec },
                approvalPolicy: runtime.policy))
        #expect(backend.capabilities.interactiveApprovals)
        // `respond` resolves the host-supplied broker: an id it never issued is refused.
        await #expect(throws: BackendError.self) {
            try await backend.respond(to: .generate(), .allow(), by: "test")
        }
    }
}

private enum GrokResumeMarker: RunExtensionKey { static let defaultValue = false }
