import Foundation
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

import HydrangeaPluginKit
import HydrangeaProtocol

@testable import HydrangeaPluginClaude

struct ClaudeOAuthTests {
    // MARK: - PKCE

    @Test func challengeIsBase64URLSHA256OfVerifier() {
        let pkce = ClaudeOAuth.PKCE(verifier: "test-verifier-1234567890", state: "state-abc")
        let expected = ClaudeOAuth.base64URL(Data(SHA256.hash(data: Data(pkce.verifier.utf8))))
        #expect(pkce.challenge == expected)
        // URL-safe, unpadded.
        #expect(!pkce.challenge.contains("+"))
        #expect(!pkce.challenge.contains("/"))
        #expect(!pkce.challenge.contains("="))
    }

    // MARK: - Authorize URL

    // MARK: - Credential JSON shaping

    private func tokenResponse(
        access: String = "acc", refresh: String? = "ref",
        expiresIn: Int? = 3600, scope: String? = "user:profile user:inference"
    ) -> Data {
        var obj: [String: Any] = ["access_token": access]
        if let refresh { obj["refresh_token"] = refresh }
        if let expiresIn { obj["expires_in"] = expiresIn }
        if let scope { obj["scope"] = scope }
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    // MARK: - Exchange / refresh over an injected transport

    private func oauth(
        status: Int = 200, body: Data, now: Date = Date()
    ) -> ClaudeOAuth {
        ClaudeOAuth(transport: { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == ClaudeOAuth.tokenEndpoint)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (body, response)
        }, now: { now })
    }

    @Test func exchangeRejectsMismatchedStateInPastedCode() async {
        let client = oauth(body: tokenResponse())
        let pkce = ClaudeOAuth.PKCE(verifier: "v", state: "expected")
        await #expect(throws: ClaudeOAuth.OAuthError.stateMismatch) {
            _ = try await client.exchange(
                rawCode: "code#wrong", pkce: pkce, redirectURI: ClaudeOAuth.consoleRedirect)
        }
    }

    @Test func refreshReportsInvalidGrantOnServerRejection() async {
        // A rejected refresh token (400/401) is a dead lineage — re-login, not a retry.
        #expect(await oauth(status: 401, body: Data("revoked".utf8)).refresh(refreshToken: "r")
            == .invalidGrant)
        #expect(await oauth(status: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8))
            .refresh(refreshToken: "r") == .invalidGrant)
    }
}
