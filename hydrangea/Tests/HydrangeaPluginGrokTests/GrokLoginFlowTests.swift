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

    /// JSON equality regardless of key order (`JSONSerialization` does not sort keys).
    private func sameJSON(_ a: String, _ b: String) -> Bool {
        guard let x = try? JSONSerialization.jsonObject(with: Data(a.utf8)) as? NSDictionary,
              let y = try? JSONSerialization.jsonObject(with: Data(b.utf8)) as? NSDictionary
        else { return false }
        return x == y
    }

    @Test func theManifestVendsTheFlow() {
        #expect(GrokPlugin.manifest.loginFlow?.credentialKind == .grokAuth)
        #expect(flow.credentialFile.homeRelativePath == ".grok/auth.json")
    }

    @Test func anyBoundPortOnTheLoopbackLiteral() {
        #expect(flow.redirect.fixedPort == nil)
        #expect(flow.redirect.loopbackURI(port: 5150) == "http://127.0.0.1:5150/callback")
        #expect(flow.redirect.loopbackURI(port: 5150) == GrokOAuth.redirectURI(port: 5150))
        #expect(flow.redirect.pasteRedirectURI == nil)
    }

    @Test func theNonceSurvivesTheKitForm() {
        #expect(pkce.login.nonce == "n")
        #expect(GrokOAuth.PKCE(pkce.login) == pkce)
        let redirect = GrokOAuth.redirectURI(port: 1)
        #expect(flow.authorizationURL(pkce: pkce.login, redirectURI: redirect)
            == GrokOAuth.authorizeURL(pkce: pkce, redirectURI: redirect))
    }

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

    @Test func theDecodersProduceTheEntryTheCodecReads() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let claims = GrokOAuth.base64URL(
            try JSONSerialization.data(withJSONObject: ["sub": "u", "email": "grok@x.ai"]))
        let body = try JSONSerialization.data(withJSONObject: [
            "access_token": "a", "id_token": "h.\(claims).s", "expires_in": 900,
        ])
        let decoded = try #require(flow.decodeRefresh(body, now: now, refreshToken: "kept"))
        let direct = try #require(GrokOAuth.authFileJSON(
            fromTokenResponse: body, now: now, fallbackRefreshToken: "kept"))
        #expect(sameJSON(decoded, direct))
        let codec = GrokCredentialFile()
        #expect(codec.isValidLogin(decoded))
        #expect(codec.refreshToken(decoded) == "kept")
        #expect(codec.freshness(decoded) == now.addingTimeInterval(900).timeIntervalSince1970)
        #expect(codec.accountLabel(decoded) == "grok@x.ai")
        #expect(codec.shouldReplace(candidate: decoded, current: nil))
    }
}
