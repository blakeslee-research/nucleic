import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import HydrangeaPluginCodex

/// `CodexLoginFlow` (A2 P10) is the same sign-in as `CodexOAuth`, seen through the kit, and
/// `CodexCredentialFile` is the `auth.json` codec the host's mirror delegates to.
@Suite struct CodexLoginFlowTests {
    private let flow = CodexLoginFlow()
    private let pkce = CodexOAuth.PKCE(verifier: "v", state: "the-state")

    @Test func aRejectedRefreshIsADeadLineage() async {
        let transport: AgentLoginTransport = { request in
            (Data("revoked".utf8), HTTPURLResponse(
                url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        #expect(await flow.refresh(refreshToken: "r", transport: transport, now: Date())
            == .invalidGrant)
    }
}
