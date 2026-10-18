import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol

/// Codex's credential file, `~/.codex/auth.json`: `{ OPENAI_API_KEY, tokens: { id_token,
/// access_token, refresh_token, account_id? }, last_refresh }` (A2 P10). The newest-wins rule is
/// `HydrangeaProtocol`'s `CodexCredentialFormat`, which the phone vault shares; this adds the reads a
/// sign-in host needs. Where the file lives, its locking and the host mirror are the host's.
public struct CodexCredentialFile: AgentCredentialFileCodec {
    public init() {}

    public var homeRelativePath: String { ".codex/auth.json" }

    /// A usable ChatGPT login: a `tokens` object with a non-empty `refresh_token`.
    public func isValidLogin(_ json: String) -> Bool { CodexCredentialFormat.isValidLogin(json) }

    /// `last_refresh`, in seconds since the epoch.
    public func freshness(_ json: String) -> Double? { CodexCredentialFormat.lastRefresh(json) }

    public func shouldReplace(candidate: String, current: String?) -> Bool {
        CodexCredentialFormat.shouldReplace(candidate: candidate, current: current)
    }

    public func refreshToken(_ json: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8))
                as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let token = tokens["refresh_token"] as? String, !token.isEmpty
        else { return nil }
        return token
    }

    /// The ChatGPT subscription plan carried by a Codex `auth.json`, normalized to lowercase
    /// (`"plus"`, `"pro"`, …), or `nil` when the login does not advertise one.
    ///
    /// Codex obtains this from the JWT's `chatgpt_plan_type` claim. Depending on the auth-server
    /// generation, that claim has appeared either at the payload root or inside OpenAI's
    /// `https://api.openai.com/auth` namespace, and in either the access or ID token. Check all
    /// supported shapes so a harmless token-layout change does not hide an entitled feature.
    ///
    /// The JWT is deliberately decoded without signature verification, just as Codex does when
    /// deriving local account metadata. This value controls presentation only; the Codex service
    /// remains authoritative when a turn is submitted.
    public func subscriptionPlanType(_ json: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8))
                as? [String: Any],
              let tokens = root["tokens"] as? [String: Any]
        else { return nil }

        // Codex's current login flow reads the plan from access-token claims. Keep the ID token as
        // a compatibility fallback because older ChatGPT logins placed the same claim there.
        for key in ["access_token", "id_token"] {
            guard let token = tokens[key] as? String,
                  let claims = Self.jwtClaims(token)
            else { continue }
            if let plan = Self.normalizedPlan(claims["chatgpt_plan_type"]) { return plan }
            if let auth = claims["https://api.openai.com/auth"] as? [String: Any],
               let plan = Self.normalizedPlan(auth["chatgpt_plan_type"]) {
                return plan
            }
        }
        return nil
    }

    private static func jwtClaims(_ token: String) -> [String: Any]? {
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2,
              let payload = CodexOAuth.base64URLDecode(String(segments[1]))
        else { return nil }
        return try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
    }

    private static func normalizedPlan(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let plan = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return plan.isEmpty ? nil : plan
    }
}
