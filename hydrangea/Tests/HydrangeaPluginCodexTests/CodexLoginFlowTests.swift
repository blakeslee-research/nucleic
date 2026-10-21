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

    private func idToken(_ claims: [String: Any]) -> String {
        let header = CodexOAuth.base64URL(Data(#"{"alg":"none"}"#.utf8))
        let payload = CodexOAuth.base64URL(try! JSONSerialization.data(withJSONObject: claims))
        return "\(header).\(payload).sig"
    }

    /// JSON equality regardless of key order (`JSONSerialization` does not sort keys).
    private func sameJSON(_ a: String, _ b: String) -> Bool {
        guard let x = try? JSONSerialization.jsonObject(with: Data(a.utf8)) as? NSDictionary,
              let y = try? JSONSerialization.jsonObject(with: Data(b.utf8)) as? NSDictionary
        else { return false }
        return x == y
    }

    @Test func theManifestVendsTheFlow() {
        #expect(CodexPlugin.manifest.loginFlow?.credentialKind == .codexAuth)
        #expect(flow.credentialFile.homeRelativePath == ".codex/auth.json")
    }

    @Test func theRedirectIsTheOneFixedLoopback() {
        #expect(flow.redirect.fixedPort == 1455)
        #expect(flow.redirect.loopbackURI(port: 1455) == CodexOAuth.redirectURI)
        #expect(flow.redirect.pasteRedirectURI == nil)
        #expect(flow.authorizationURL(pkce: pkce.login, redirectURI: "ignored")
            == CodexOAuth.authorizeURL(pkce: pkce))
        #expect(CodexOAuth.PKCE(pkce.login) == pkce)
    }

    @Test func theTokenRequestsAreFormEncoded() throws {
        let exchange = flow.exchangeRequest(code: " c\n", pkce: pkce.login, redirectURI: "ignored")
        #expect(exchange.url?.absoluteString == CodexOAuth.tokenEndpoint)
        #expect(exchange.value(forHTTPHeaderField: "Content-Type")
            == "application/x-www-form-urlencoded")
        #expect(String(decoding: exchange.httpBody ?? Data(), as: UTF8.self)
            == CodexOAuth.formURLEncode([
                "grant_type": "authorization_code", "code": "c",
                "redirect_uri": CodexOAuth.redirectURI, "client_id": CodexOAuth.clientID,
                "code_verifier": "v",
            ]))
        let refresh = flow.refreshRequest(refreshToken: "old")
        #expect(String(decoding: refresh.httpBody ?? Data(), as: UTF8.self)
            == CodexOAuth.formURLEncode([
                "grant_type": "refresh_token", "refresh_token": "old",
                "client_id": CodexOAuth.clientID, "scope": "openid profile email offline_access",
            ]))
    }

    @Test func theDecodersProduceTheAuthFileTheCodecReads() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let body = try JSONSerialization.data(withJSONObject: [
            "access_token": "a", "id_token": idToken(["chatgpt_plan_type": "Pro"]),
        ])
        let decoded = try #require(flow.decodeRefresh(body, now: now, refreshToken: "kept"))
        let direct = try #require(CodexOAuth.authFileJSON(
            fromTokenResponse: body, now: now, fallbackRefreshToken: "kept"))
        #expect(sameJSON(decoded, direct))
        let codec = CodexCredentialFile()
        #expect(codec.isValidLogin(decoded))
        #expect(codec.refreshToken(decoded) == "kept")
        #expect(codec.freshness(decoded) == now.timeIntervalSince1970)
        #expect(codec.subscriptionPlanType(decoded) == "pro")
        #expect(flow.decodeExchange(body, now: now) == nil)  // no refresh lineage to keep
    }

    @Test func aRejectedRefreshIsADeadLineage() async {
        let transport: AgentLoginTransport = { request in
            (Data("revoked".utf8), HTTPURLResponse(
                url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        #expect(await flow.refresh(refreshToken: "r", transport: transport, now: Date())
            == .invalidGrant)
    }
}
