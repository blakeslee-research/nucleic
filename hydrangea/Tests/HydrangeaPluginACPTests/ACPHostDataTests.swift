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

}
