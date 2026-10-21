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

    /// JSON equality regardless of key order (`JSONSerialization` does not sort keys).
    private func sameJSON(_ a: String, _ b: String) -> Bool {
        guard let x = try? JSONSerialization.jsonObject(with: Data(a.utf8)) as? NSDictionary,
              let y = try? JSONSerialization.jsonObject(with: Data(b.utf8)) as? NSDictionary
        else { return false }
        return x == y
    }

    @Test func theManifestVendsTheFlow() {
        #expect(ClaudePlugin.manifest.loginFlow?.credentialKind == .claudeOAuth)
        #expect(flow.credentialFile.homeRelativePath == ".claude/.credentials.json")
    }

    @Test func theRedirectIsLocalhostWithTheConsolePasteFallback() {
        #expect(flow.redirect.loopbackURI(port: 5599) == "http://localhost:5599/callback")
        #expect(flow.redirect.fixedPort == nil)
        #expect(flow.redirect.pasteRedirectURI == ClaudeOAuth.consoleRedirect)
    }

    @Test func pkceRoundTripsThroughTheKitForm() {
        #expect(ClaudeOAuth.PKCE(pkce.login) == pkce)
        let fresh = flow.makePKCE()
        #expect(fresh.challenge == ClaudeOAuth.PKCE.challenge(for: fresh.verifier))
        #expect(fresh.nonce == nil)
    }

    @Test func theAuthorizationURLIsTheBrokersURL() {
        let redirect = "http://localhost:5599/callback"
        #expect(flow.authorizationURL(pkce: pkce.login, redirectURI: redirect)
            == ClaudeOAuth.authorizeURL(redirectURI: redirect, pkce: pkce))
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

    @Test func theRefreshRequestAndDecoderKeepTheLineage() throws {
        let request = try flow.refreshRequest(refreshToken: "old")
        #expect(try json(request.httpBody) == [
            "grant_type": "refresh_token", "refresh_token": "old",
            "client_id": ClaudeOAuth.clientID,
        ])
        let now = Date(timeIntervalSince1970: 1_000_000)
        let body = Data(#"{"access_token":"a","expires_in":60}"#.utf8)
        let decoded = try #require(flow.decodeRefresh(body, now: now, refreshToken: "old"))
        let direct = try #require(ClaudeOAuth.credentialJSON(
            fromTokenResponse: body, requestedScopes: ClaudeOAuth.scopes, now: now,
            fallbackRefreshToken: "old"))
        #expect(sameJSON(decoded, direct))
        #expect(flow.credentialFile.isValidLogin(decoded))
        #expect(flow.credentialFile.refreshToken(decoded) == "old")
        #expect(flow.credentialFile.freshness(decoded) == Double((1_000_000 + 60) * 1000))
        #expect(flow.refreshRejected(status: 401))
        #expect(flow.refreshRejected(status: 400))
        #expect(!flow.refreshRejected(status: 429))
    }

    @Test func aHostDrivesTheFlowWithItsOwnTransport() async throws {
        let transport: AgentLoginTransport = { request in
            let body = Data(#"{"access_token":"live","refresh_token":"r","expires_in":120}"#.utf8)
            return (body, HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let json = try await flow.exchange(
            code: "c", pkce: pkce.login, redirectURI: "http://localhost:1/callback",
            transport: transport, now: Date(timeIntervalSince1970: 3_000_000))
        #expect(ClaudeCredentialFile().accessToken(json) == "live")
        #expect(ClaudeCredentialFile().freshness(json) == Double((3_000_000 + 120) * 1000))
    }
}
