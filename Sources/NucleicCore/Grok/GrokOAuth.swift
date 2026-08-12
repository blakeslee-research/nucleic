import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The OAuth 2.0 + PKCE mechanics Nucleic uses to sign a user into their Grok subscription
/// **itself**, without shelling out to `grok login` or requiring an external terminal — the Grok
/// counterpart to ``ClaudeOAuth`` and ``CodexOAuth``.
///
/// Grok's login is a public-client Authorization-Code-with-PKCE flow against x.ai's OIDC provider:
/// `auth.x.ai/oauth2/authorize` (consent) and `auth.x.ai/oauth2/token` (exchange + refresh). Unlike
/// Codex — whose client pins one fixed redirect — x.ai registers a loopback redirect per RFC 8252,
/// so the port is whatever Nucleic (or the phone) manages to bind and only the `/callback` path is
/// fixed. Nucleic mints the PKCE pair, opens consent in the browser, catches the redirect, exchanges
/// the code, and writes the `~/.grok/auth.json` entry ``GrokAuthFile`` reconciles — which the
/// credential mesh then seals to runners and paired devices over Hydrangea.
///
/// The persisted shape was pinned against the shipping CLI (v0.2.117) rather than guessed; see
/// ``authFileJSON(fromTokenResponse:now:fallbackRefreshToken:)`` for what each field is for and
/// which four the CLI's deserializer actually requires.
///
/// The parsing/URL-building surface is pure and unit-tested; the two networked calls run through an
/// injectable ``Transport`` so tests exercise the flow without touching x.ai.
public struct GrokOAuth: Sendable {
    // MARK: - Public client constants

    /// The Grok CLI's public OAuth client id (a public client — PKCE is the proof, no secret).
    /// x.ai's discovery document advertises `none` in `token_endpoint_auth_methods_supported`.
    public static let clientID = "b1a00492-073a-47ea-816f-4c329264a828"
    /// x.ai's OIDC issuer. Also stamped into the persisted entry as `oidc_issuer`, which is what
    /// the CLI's refresher rediscovers the token endpoint from.
    public static let issuer = "https://auth.x.ai"
    public static let authorizeEndpoint = issuer + "/oauth2/authorize"
    public static let tokenEndpoint = issuer + "/oauth2/token"
    /// The key `~/.grok/auth.json` files an entry under: `{issuer}::{client_id}`. This is the
    /// *current* form — the older `https://accounts.x.ai/sign-in` key is the legacy WebLogin scope
    /// the CLI now strips on load ("auth: removed stale WebLogin scope from auth.json").
    public static let scopeID = "\(issuer)::\(clientID)"
    /// The redirect path; the port is whichever loopback the flow managed to bind.
    public static let loopbackPath = "/callback"
    /// The CLI's own scope list — asking for less risks a token the containerized `grok` can't use.
    public static let scopes = [
        "openid", "profile", "email", "offline_access", "grok-cli:access", "api:access",
        "conversations:read", "conversations:write", "workspaces:read", "workspaces:write",
    ]
    /// x.ai attributes the consent screen from this; the CLI sends the same value.
    public static let referrer = "grok-build"

    /// The loopback redirect for a bound `port`. The literal IP (not `localhost`) is what the CLI
    /// registers and what RFC 8252 §7.3 calls for.
    public static func redirectURI(port: UInt16) -> String {
        "http://127.0.0.1:\(port)\(loopbackPath)"
    }

    // MARK: - Dependencies

    /// A single HTTP round-trip: request in, `(body, response)` out. Injectable so tests never hit
    /// the network; the default drives `URLSession`.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let transport: Transport
    private let now: @Sendable () -> Date

    public init(
        transport: @escaping Transport = GrokOAuth.liveTransport,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.now = now
    }

    public enum OAuthError: Error, CustomStringConvertible, Equatable {
        case network(String)
        case httpStatus(Int, String)
        case malformedResponse
        case stateMismatch

        public var description: String {
            switch self {
            case .network(let m): return "Network error: \(m)"
            case .httpStatus(let code, _): return "Sign-in server returned HTTP \(code)"
            case .malformedResponse: return "Sign-in server returned an unexpected response"
            case .stateMismatch: return "Sign-in response did not match this request"
            }
        }
    }

    // MARK: - PKCE

    /// A one-shot PKCE + anti-forgery bundle for a single login attempt. Carries a `nonce` as well
    /// as `state` because x.ai's authorize endpoint is OIDC and binds the id_token to it.
    public struct PKCE: Sendable, Equatable {
        public let verifier: String
        public let challenge: String
        public let state: String
        public let nonce: String

        public static func generate() -> PKCE {
            PKCE(
                verifier: GrokOAuth.base64URL(randomBytes(32)),
                state: GrokOAuth.base64URL(randomBytes(32)),
                nonce: GrokOAuth.base64URL(randomBytes(16)))
        }

        /// Deterministic constructor for tests.
        public init(verifier: String, state: String, nonce: String) {
            self.verifier = verifier
            self.challenge = GrokOAuth.PKCE.challenge(for: verifier)
            self.state = state
            self.nonce = nonce
        }

        static func challenge(for verifier: String) -> String {
            let digest = SHA256.hash(data: Data(verifier.utf8))
            return GrokOAuth.base64URL(Data(digest))
        }

        private static func randomBytes(_ count: Int) -> Data {
            var g = SystemRandomNumberGenerator()
            var bytes = Data(count: count)
            for i in 0..<count { bytes[i] = UInt8.random(in: 0...255, using: &g) }
            return bytes
        }
    }

    // MARK: - Authorize URL

    /// The consent URL to open in the browser, redirecting to `redirectURI` (whose port is the
    /// loopback this attempt bound). Parameter set matches the CLI's own authorize request.
    public static func authorizeURL(pkce: PKCE, redirectURI: String) -> URL {
        var components = URLComponents(string: authorizeEndpoint)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "nonce", value: pkce.nonce),
            URLQueryItem(name: "referrer", value: referrer),
        ]
        return components.url!
    }

    // MARK: - Code exchange / refresh

    /// Exchange an authorization `code` for a credential, returning a one-entry `auth.json` body.
    /// `redirectURI` must be the exact one the authorize request carried — x.ai binds the code to it.
    public func exchange(code: String, pkce: PKCE, redirectURI: String) async throws -> String {
        let form = [
            "grant_type": "authorization_code",
            "code": code.trimmingCharacters(in: .whitespacesAndNewlines),
            "redirect_uri": redirectURI,
            "client_id": Self.clientID,
            "code_verifier": pkce.verifier,
        ]
        let data = try await post(form)
        guard let json = Self.authFileJSON(fromTokenResponse: data, now: now()) else {
            throw OAuthError.malformedResponse
        }
        return json
    }

    /// Rotate a `refreshToken` into a fresh one-entry `auth.json` body. Returns nil when the server
    /// rejects/garbles the exchange (the caller treats nil as "re-login required").
    ///
    /// Nucleic does not normally drive this — the CLI refreshes in place and hot-reloads, and
    /// ``GrokAuthFile/copyIfNewer(from:to:)`` mirrors the result — but the mesh needs a way to
    /// revive a credential on a host that has no `grok` process running.
    public func refresh(refreshToken: String) async -> String? {
        let form = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": Self.clientID,
            "scope": Self.scopes.joined(separator: " "),
        ]
        guard let data = try? await post(form) else { return nil }
        return Self.authFileJSON(
            fromTokenResponse: data, now: now(), fallbackRefreshToken: refreshToken)
    }

    private func post(_ form: [String: String]) async throws -> Data {
        var request = URLRequest(url: URL(string: Self.tokenEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formURLEncode(form).utf8)
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport(request)
        } catch {
            throw OAuthError.network(String(describing: error))
        }
        guard (200..<300).contains(response.statusCode) else {
            throw OAuthError.httpStatus(response.statusCode, String(decoding: data, as: UTF8.self))
        }
        return data
    }

    // MARK: - Response → auth.json shape

    /// Build a one-entry `auth.json` body from a token-endpoint response.
    ///
    /// The shape was pinned by probing the shipping CLI (v0.2.117) with synthetic entries and
    /// reading its own `AuthManager::new auth.json load result` log line, so each field below is
    /// there for a reason:
    ///
    /// - **`key`, `create_time`, `user_id`, `auth_mode` are required** — omitting any one makes the
    ///   CLI fail the whole file with a serde "missing field" error. Everything else defaults.
    /// - **`auth_mode` must be `oidc`.** The `grok` and `web_login` variants parse but are then
    ///   filtered out of the credential lookup (the CLI reports `found: false` and behaves as if
    ///   signed out) — they are the legacy grok.com web session, not this flow.
    /// - **`oidc_issuer` + `oidc_client_id` gate refresh.** Without them the CLI logs
    ///   "oidc try_refresh skipped: missing fields" and lets the token expire instead of rotating.
    /// - **`expires_at` / `create_time` must be RFC 3339 strings**; an integer epoch is rejected.
    ///
    /// A refresh response may omit `refresh_token` — the lineage is unchanged, so
    /// `fallbackRefreshToken` preserves it.
    static func authFileJSON(
        fromTokenResponse data: Data,
        now: Date,
        fallbackRefreshToken: String? = nil
    ) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = obj["access_token"] as? String, !accessToken.isEmpty
        else { return nil }

        let refreshToken = (obj["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? fallbackRefreshToken
        guard let refreshToken, !refreshToken.isEmpty else { return nil }

        let claims = (obj["id_token"] as? String).flatMap(jwtClaims)
            ?? jwtClaims(accessToken) ?? [:]
        let userID = (claims["sub"] as? String) ?? ""
        let email = claims["email"] as? String
        let grantedScopes = (obj["scope"] as? String)?
            .split(separator: " ").map(String.init) ?? scopes

        let lifetime = (obj["expires_in"] as? Double)
            ?? (obj["expires_in"] as? Int).map(Double.init)
            ?? 3600
        var entry: [String: Any] = [
            // The bearer the CLI actually sends (and what `GrokUsageFetcher` reads).
            "key": accessToken,
            "access_token": accessToken,
            "refresh_token": refreshToken,
            "expires_at": rfc3339(now.addingTimeInterval(lifetime)),
            "create_time": rfc3339(now),
            "issuer": issuer,
            "token_type": (obj["token_type"] as? String) ?? "Bearer",
            "client_id": clientID,
            "user_id": userID,
            "scopes": grantedScopes,
            "auth_mode": "oidc",
            "principal_type": "user",
            "principal_id": userID,
            // What the refresher needs to rediscover the token endpoint.
            "oidc_issuer": issuer,
            "oidc_client_id": clientID,
        ]
        if let email, !email.isEmpty {
            entry["email"] = email
            entry["principal_display_name"] = email
        }

        guard let out = try? JSONSerialization.data(withJSONObject: [scopeID: entry]),
              let string = String(data: out, encoding: .utf8)
        else { return nil }
        return string
    }

    /// The (unverified) claim payload of a JWT, or nil. x.ai's id_token carries `sub` and `email`;
    /// decoding without signature verification matches what the CLI does for local account metadata,
    /// and nothing security-relevant hangs off it — the server remains authoritative per request.
    static func jwtClaims(_ token: String) -> [String: Any]? {
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2,
              let payload = base64URLDecode(String(segments[1]))
        else { return nil }
        return try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
    }

    // MARK: - Helpers

    /// RFC 3339 UTC without fractional seconds — the form the CLI's `chrono` deserializer accepts
    /// for both `expires_at` and `create_time`.
    static func rfc3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func formURLEncode(_ form: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form
            .sorted { $0.key < $1.key }
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }
            .joined(separator: "&")
    }

    /// URL-safe base64 without padding (RFC 7636 §A).
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Decode a base64url string (JWT segments have no padding and use the URL-safe alphabet).
    static func base64URLDecode(_ string: String) -> Data? {
        var s = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }

    /// The default `Transport`: a `URLSession` round-trip wrapped in a continuation so it compiles
    /// identically on macOS and on the Linux runner.
    public static let liveTransport: Transport = { request in
        try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: OAuthError.malformedResponse)
                    return
                }
                continuation.resume(returning: (data ?? Data(), http))
            }
            task.resume()
        }
    }
}
