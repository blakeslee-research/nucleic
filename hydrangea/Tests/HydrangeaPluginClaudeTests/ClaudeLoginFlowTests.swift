import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import HydrangeaPluginClaude

/// `ClaudeLoginFlow` (A2 P10) is the same sign-in as `ClaudeOAuth`, seen through the kit: identical
/// consent URL, token requests and credential bytes, and the manifest vends it.
@Suite struct ClaudeLoginFlowTests {
    private let flow = ClaudeLoginFlow()
    private let pkce = ClaudeOAuth.PKCE(verifier: "v", state: "the-state")

    private func json(_ data: Data?) throws -> [String: String] {
        let object = try JSONSerialization.jsonObject(with: try #require(data))
        return try #require(object as? [String: String])
    }

    @Test func theExchangeRequestPostsJSONAndChecksAPastedState() throws {
        let request = try flow.exchangeRequest(
            code: " the-code#the-state ", pkce: pkce.login, redirectURI: ClaudeOAuth.consoleRedirect)
        #expect(request.url?.absoluteString == ClaudeOAuth.tokenEndpoint)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(try json(request.httpBody) == [
            "grant_type": "authorization_code", "code": "the-code", "state": "the-state",
            "client_id": ClaudeOAuth.clientID, "redirect_uri": ClaudeOAuth.consoleRedirect,
            "code_verifier": "v",
        ])
        #expect(throws: AgentLoginError.stateMismatch) {
            _ = try flow.exchangeRequest(
                code: "code#forged", pkce: pkce.login, redirectURI: ClaudeOAuth.consoleRedirect)
        }
    }
}
