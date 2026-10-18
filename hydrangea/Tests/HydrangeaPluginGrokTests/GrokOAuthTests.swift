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

    @Test func generatedPKCEIsUniquePerAttempt() {
        let a = GrokOAuth.PKCE.generate()
        let b = GrokOAuth.PKCE.generate()
        #expect(a.verifier != b.verifier)
        #expect(a.state != b.state)
        #expect(a.nonce != b.nonce)
    }

    @Test func redirectURIUsesTheLoopbackLiteralAndBoundPort() {
        // RFC 8252 §7.3: the literal IP, not `localhost`, and whichever port we managed to bind.
        #expect(GrokOAuth.redirectURI(port: 51_234) == "http://127.0.0.1:51234/callback")
    }

    @Test func authorizeURLCarriesTheCLIsParameterSet() throws {
        let pkce = GrokOAuth.PKCE(verifier: "v", state: "the-state", nonce: "the-nonce")
        let redirect = GrokOAuth.redirectURI(port: 4242)
        let url = GrokOAuth.authorizeURL(pkce: pkce, redirectURI: redirect)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value) })
        #expect(url.absoluteString.hasPrefix(GrokOAuth.authorizeEndpoint))
        #expect(items["response_type"] == "code")
        #expect(items["client_id"] == GrokOAuth.clientID)
        #expect(items["redirect_uri"] == redirect)
        #expect(items["code_challenge"] == pkce.challenge)
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["state"] == "the-state")
        // OIDC: x.ai binds the id_token to the nonce, so it is not optional the way it is for Codex.
        #expect(items["nonce"] == "the-nonce")
        #expect(items["referrer"] == "grok-build")
        // Asking for less than the CLI does risks a token the containerized `grok` can't use.
        #expect(items["scope"] == GrokOAuth.scopes.joined(separator: " "))
        #expect(GrokOAuth.scopes.contains("offline_access"))  // no refresh lineage without it
        #expect(GrokOAuth.scopes.contains("grok-cli:access"))
    }

    @Test func scopeIDIsIssuerAndClientID() {
        // The top-level key of `auth.json`, and the one `GrokUsageFetcher` reads the bearer from.
        #expect(GrokOAuth.scopeID == "\(GrokOAuth.issuer)::\(GrokOAuth.clientID)")
        // HydrangeaProtocol carries its own copy for the phone (which doesn't link this plugin);
        // they must not drift.
        #expect(GrokOAuth.scopeID == GrokCredentialFormat.xaiScopeID)
    }

    // MARK: - Helpers

    @Test func formURLEncodeEscapesAndSorts() {
        let encoded = GrokOAuth.formURLEncode(["b": "two words", "a": "x/y"])
        #expect(encoded == "a=x%2Fy&b=two%20words")
    }

    @Test func base64URLRoundTripsThroughTheDecoder() throws {
        let bytes = Data([0xFB, 0xFF, 0x00, 0x3E, 0x7A])
        let encoded = GrokOAuth.base64URL(bytes)
        #expect(GrokOAuth.base64URLDecode(encoded) == bytes)
    }

    /// A JWT whose payload carries x.ai's account claims, as the id_token does.
    private func idToken(sub: String, email: String? = nil) -> String {
        let header = GrokOAuth.base64URL(Data(#"{"alg":"none"}"#.utf8))
        var claims: [String: Any] = ["sub": sub]
        if let email { claims["email"] = email }
        let payload = GrokOAuth.base64URL(try! JSONSerialization.data(withJSONObject: claims))
        return "\(header).\(payload).sig"
    }

    @Test func jwtClaimsDecodeWithoutPaddingAndTolerateJunk() throws {
        let claims = try #require(GrokOAuth.jwtClaims(idToken(sub: "u-1", email: "a@x.ai")))
        #expect(claims["sub"] as? String == "u-1")
        #expect(claims["email"] as? String == "a@x.ai")
        #expect(GrokOAuth.jwtClaims("not-a-jwt") == nil)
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

    /// The four fields the CLI's serde deserializer *requires* — omit any one and it fails the whole
    /// file with "missing field", which reads to the user as being signed out. Pinned against
    /// v0.2.117; this test is the tripwire if the writer is ever trimmed.
    @Test func authFileHasTheFieldsTheCLIRequires() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let json = try #require(GrokOAuth.authFileJSON(fromTokenResponse: tokenResponse(), now: now))
        let entry = try entry(json)
        #expect(entry["key"] as? String == "acc")
        #expect(entry["create_time"] is String)
        #expect(entry["user_id"] as? String == "user-1")
        #expect(entry["auth_mode"] as? String == "oidc")
        // …and it reads back as a login through the accessors the sync path and the phone use.
        #expect(GrokCredentialFile().isValidLogin(json))
        #expect(GrokCredentialFile().accountLabel(json) == "grok@x.ai")
    }

    /// `oidc_issuer` + `oidc_client_id` are what gate the CLI's own refresh; without them it logs
    /// "oidc try_refresh skipped: missing fields" and lets the token expire instead of rotating.
    @Test func authFileCarriesTheRefreshDiscoveryFields() throws {
        let json = try #require(
            GrokOAuth.authFileJSON(fromTokenResponse: tokenResponse(), now: Date()))
        let entry = try entry(json)
        #expect(entry["oidc_issuer"] as? String == GrokOAuth.issuer)
        #expect(entry["oidc_client_id"] as? String == GrokOAuth.clientID)
        #expect(entry["refresh_token"] as? String == "ref")
    }

    /// Timestamps must be RFC 3339 strings — an integer epoch is rejected by the CLI's `chrono`
    /// deserializer — and `expires_at` must reflect the response's own lifetime.
    @Test func timestampsAreRFC3339AndHonorExpiresIn() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let json = try #require(GrokOAuth.authFileJSON(
            fromTokenResponse: tokenResponse(expiresIn: 900), now: now))
        let entry = try entry(json)
        #expect(entry["create_time"] as? String == "2023-11-14T22:13:20Z")
        #expect(entry["expires_at"] as? String == "2023-11-14T22:28:20Z")
        // The mesh's freshness stamp reads straight off that field.
        #expect(GrokCredentialFile().freshness(json) == now.addingTimeInterval(900).timeIntervalSince1970)
    }

    @Test func missingExpiresInFallsBackToAnHour() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let json = try #require(GrokOAuth.authFileJSON(
            fromTokenResponse: tokenResponse(expiresIn: nil), now: now))
        #expect(GrokCredentialFile().freshness(json) == now.addingTimeInterval(3_600).timeIntervalSince1970)
    }

    @Test func grantedScopesOverrideTheRequestedListWhenPresent() throws {
        var obj = try JSONSerialization.jsonObject(with: tokenResponse()) as! [String: Any]
        obj["scope"] = "openid api:access"
        let json = try #require(GrokOAuth.authFileJSON(
            fromTokenResponse: try JSONSerialization.data(withJSONObject: obj), now: Date()))
        #expect(try entry(json)["scopes"] as? [String] == ["openid", "api:access"])
    }

    @Test func refreshResponseWithoutRefreshTokenReusesPriorLineage() throws {
        let json = try #require(GrokOAuth.authFileJSON(
            fromTokenResponse: tokenResponse(refresh: nil), now: Date(),
            fallbackRefreshToken: "kept"))
        #expect(try entry(json)["refresh_token"] as? String == "kept")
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

    @Test func absentEmailIsOmittedRatherThanEmpty() throws {
        let json = try #require(GrokOAuth.authFileJSON(
            fromTokenResponse: tokenResponse(email: nil), now: Date()))
        let entry = try entry(json)
        #expect(entry["email"] == nil)
        #expect(entry["principal_display_name"] == nil)
        #expect(GrokCredentialFile().accountLabel(json) == nil)
        // Still a valid login: the label is cosmetic.
        #expect(GrokCredentialFile().isValidLogin(json))
    }

    // MARK: - Exchange / refresh over an injected transport

    private func oauth(
        status: Int = 200, body: Data, capture: (@Sendable (String) -> Void)? = nil
    ) -> GrokOAuth {
        GrokOAuth(transport: { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == GrokOAuth.tokenEndpoint)
            #expect(request.value(forHTTPHeaderField: "Content-Type")
                == "application/x-www-form-urlencoded")
            capture?(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (body, response)
        })
    }

    @Test func exchangePostsTheVerifierAndExactRedirect() async throws {
        let form = Mutex<String>("")
        let client = oauth(body: tokenResponse(access: "live"), capture: { form.set($0) })
        let pkce = GrokOAuth.PKCE(verifier: "the-verifier", state: "s", nonce: "n")
        let redirect = GrokOAuth.redirectURI(port: 5150)
        let json = try await client.exchange(code: " the-code\n", pkce: pkce, redirectURI: redirect)

        let posted = form.get()
        #expect(posted.contains("grant_type=authorization_code"))
        #expect(posted.contains("code_verifier=the-verifier"))
        #expect(posted.contains("client_id=\(GrokOAuth.clientID)"))
        // x.ai binds the code to the exact redirect the authorize request carried.
        #expect(posted.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A5150%2Fcallback"))
        // Surrounding whitespace from a pasted/parsed redirect is trimmed, not sent.
        #expect(posted.contains("code=the-code&"))
        #expect(try entry(json)["key"] as? String == "live")
    }

    @Test func exchangeSurfacesHTTPFailure() async {
        let client = oauth(status: 400, body: Data("invalid_grant".utf8))
        let pkce = GrokOAuth.PKCE(verifier: "v", state: "s", nonce: "n")
        await #expect(throws: GrokOAuth.OAuthError.self) {
            _ = try await client.exchange(
                code: "c", pkce: pkce, redirectURI: GrokOAuth.redirectURI(port: 1))
        }
    }

    @Test func exchangeRejectsAGarbledSuccess() async {
        let client = oauth(body: Data(#"{"hello":"world"}"#.utf8))
        let pkce = GrokOAuth.PKCE(verifier: "v", state: "s", nonce: "n")
        await #expect(throws: GrokOAuth.OAuthError.malformedResponse) {
            _ = try await client.exchange(
                code: "c", pkce: pkce, redirectURI: GrokOAuth.redirectURI(port: 1))
        }
    }

    @Test func refreshReturnsNilOnRejection() async {
        let client = oauth(status: 401, body: Data("revoked".utf8))
        #expect(await client.refresh(refreshToken: "r") == nil)
    }

    @Test func refreshRotatesTheCredential() async throws {
        let form = Mutex<String>("")
        let client = oauth(
            body: tokenResponse(access: "rotated", refresh: "new-ref"), capture: { form.set($0) })
        let json = try #require(await client.refresh(refreshToken: "old-ref"))
        #expect(form.get().contains("grant_type=refresh_token"))
        #expect(form.get().contains("refresh_token=old-ref"))
        let entry = try entry(json)
        #expect(entry["key"] as? String == "rotated")
        #expect(entry["refresh_token"] as? String == "new-ref")
    }

    /// Minimal `@Sendable` box so the transport closure can hand the posted body back out.
    private final class Mutex<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func set(_ newValue: Value) { lock.lock(); value = newValue; lock.unlock() }
        func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    }
}
