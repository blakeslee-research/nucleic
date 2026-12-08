import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import HydrangeaPluginGrok

/// `GrokLoginFlow` (A2 P10) is the same sign-in as `GrokOAuth`, seen through the kit, and
/// `GrokCredentialFile` is the `auth.json` codec the host's locked mirror delegates to.
@Suite struct GrokLoginFlowTests {
    private let flow = GrokLoginFlow()
    private let pkce = GrokOAuth.PKCE(verifier: "v", state: "s", nonce: "n")

    @Test func theTokenRequestsAreTheOAuthRequests() {
        let redirect = GrokOAuth.redirectURI(port: 5150)
        let exchange = flow.exchangeRequest(code: "c", pkce: pkce.login, redirectURI: redirect)
        #expect(exchange.url?.absoluteString == GrokOAuth.tokenEndpoint)
        #expect(String(decoding: exchange.httpBody ?? Data(), as: UTF8.self)
            == GrokOAuth.formURLEncode([
                "grant_type": "authorization_code", "code": "c", "redirect_uri": redirect,
                "client_id": GrokOAuth.clientID, "code_verifier": "v",
            ]))
        let refresh = flow.refreshRequest(refreshToken: "old")
        #expect(String(decoding: refresh.httpBody ?? Data(), as: UTF8.self)
            == GrokOAuth.formURLEncode([
                "grant_type": "refresh_token", "refresh_token": "old",
                "client_id": GrokOAuth.clientID, "scope": GrokOAuth.scopes.joined(separator: " "),
            ]))
    }
}
