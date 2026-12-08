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
