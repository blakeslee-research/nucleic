import Foundation
import HydrangeaProtocol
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

@testable import HydrangeaPluginGrok

/// The pure half of Grok sign-in: PKCE, the authorize URL x.ai's consent page is opened with, and
/// the `~/.grok/auth.json` entry the token response is shaped into. The two networked calls run
/// through the injected `Transport`, so nothing here touches auth.x.ai.
///
/// The persisted shape is the part worth locking down: it was pinned by probing the shipping CLI
/// (v0.2.117), and four of its fields are load-bearing in ways no compiler catches — see
/// `authFileHasTheFieldsTheCLIRequires` and `authModeMustBeOIDC`.
struct GrokOAuthTests {
    // MARK: - PKCE / URL

    @Test func challengeIsBase64URLSHA256OfVerifier() {
        let pkce = GrokOAuth.PKCE(verifier: "grok-verifier-abcdef", state: "st", nonce: "nc")
        let expected = GrokOAuth.base64URL(Data(SHA256.hash(data: Data(pkce.verifier.utf8))))
        #expect(pkce.challenge == expected)
        #expect(!pkce.challenge.contains("="))
        #expect(!pkce.challenge.contains("+"))
        #expect(!pkce.challenge.contains("/"))
    }

    // MARK: - Helpers

    /// A JWT whose payload carries x.ai's account claims, as the id_token does.
    private func idToken(sub: String, email: String? = nil) -> String {
        let header = GrokOAuth.base64URL(Data(#"{"alg":"none"}"#.utf8))
        var claims: [String: Any] = ["sub": sub]
        if let email { claims["email"] = email }
        let payload = GrokOAuth.base64URL(try! JSONSerialization.data(withJSONObject: claims))
        return "\(header).\(payload).sig"
    }

    // MARK: - auth.json shaping

    private func tokenResponse(
        access: String = "acc", refresh: String? = "ref", sub: String = "user-1",
        email: String? = "grok@x.ai", expiresIn: Int? = 3_600
    ) -> Data {
        var obj: [String: Any] = [
            "access_token": access, "id_token": idToken(sub: sub, email: email),
            "token_type": "Bearer",
        ]
        if let refresh { obj["refresh_token"] = refresh }
        if let expiresIn { obj["expires_in"] = expiresIn }
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func entry(_ json: String) throws -> [String: Any] {
        let obj = try #require(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return try #require(obj[GrokOAuth.scopeID] as? [String: Any])
    }

    @Test func rejectsResponsesWithNoAccessOrRefreshToken() {
        // No access token at all.
        #expect(GrokOAuth.authFileJSON(
            fromTokenResponse: Data(#"{"refresh_token":"r"}"#.utf8), now: Date()) == nil)
        // Empty access token.
        #expect(GrokOAuth.authFileJSON(
            fromTokenResponse: tokenResponse(access: ""), now: Date()) == nil)
        // No refresh lineage and no fallback — persisting this would strand the user at expiry.
        #expect(GrokOAuth.authFileJSON(
            fromTokenResponse: tokenResponse(refresh: nil), now: Date()) == nil)
        #expect(GrokOAuth.authFileJSON(fromTokenResponse: Data("not json".utf8), now: Date()) == nil)
    }

    // MARK: - Exchange / refresh over an injected transport
}
