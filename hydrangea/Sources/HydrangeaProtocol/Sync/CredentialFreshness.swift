import Foundation

// The pure newest-wins comparators for the two rotating agent logins, shared by every mesh
// member that reconciles them: the Mac's Keychain hub (`ClaudeLoginKeychain`), the host-file
// hub (`CodexAuthFile`), and the phone vault (iOS links only NucleicProtocol, so the logic
// must live here — the phone lands `credentialUpdate`s with the SAME rules, never a parallel
// reimplementation). I/O-free on purpose: callers own where the JSON comes from.

/// The Claude subscription login (`.credentials.json` / the Keychain OAuth blob). Freshness is
/// `claudeAiOauth.expiresAt` — a fresher login/refresh always carries a later expiry.
public enum ClaudeCredentialFormat {
    /// The `claudeAiOauth.expiresAt` (milliseconds since epoch) from a credentials JSON string,
    /// or nil if absent/unparseable. Tolerates a JSON number or a numeric string.
    public static func expiresAt(_ json: String) -> Double? {
        guard let oauth = oauthObject(json) else { return nil }
        if let n = oauth["expiresAt"] as? Double { return n }
        if let n = oauth["expiresAt"] as? Int { return Double(n) }
        if let s = oauth["expiresAt"] as? String, let n = Double(s) { return n }
        return nil
    }

    /// Whether `json` is a usable OAuth login: a `claudeAiOauth` object carrying a non-empty
    /// `accessToken` and `refreshToken`. Guards reconciliation from ever adopting a truncated
    /// or half-written credential.
    public static func isValidLogin(_ json: String) -> Bool {
        guard let oauth = oauthObject(json),
            let access = oauth["accessToken"] as? String, !access.isEmpty,
            let refresh = oauth["refreshToken"] as? String, !refresh.isEmpty
        else { return false }
        return true
    }

    /// Whether `candidate` should replace `current`: a valid candidate is adopted when there is
    /// no current value; otherwise it must be strictly newer by `expiresAt`, and an unparseable
    /// existing value is never overwritten. Identical bytes are a no-op.
    public static func shouldReplace(candidate: String, current: String?) -> Bool {
        guard isValidLogin(candidate), let candExp = expiresAt(candidate) else { return false }
        guard let current else { return true }
        guard current != candidate, let curExp = expiresAt(current) else { return false }
        return candExp > curExp
    }

    static func oauthObject(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let oauth = obj["claudeAiOauth"] as? [String: Any]
        else { return nil }
        return oauth
    }
}

/// The Codex ChatGPT login (`~/.codex/auth.json`). Freshness is `last_refresh` — the client
/// rotates the refresh token and stamps the rotation time, so strictly-later wins.
public enum CodexCredentialFormat {
    /// The `last_refresh` timestamp (seconds since epoch) from an `auth.json` string, or nil if
    /// absent/unparseable. Codex writes it as an ISO-8601 UTC string, with or without
    /// fractional seconds; both forms parse.
    public static func lastRefresh(_ json: String) -> Double? {
        guard let obj = object(json), let stamp = obj["last_refresh"] as? String else { return nil }
        return date(from: stamp)?.timeIntervalSince1970
    }

    /// Whether `json` is a usable Codex ChatGPT login: a `tokens` object carrying a non-empty
    /// `refresh_token`. Guards the sync from propagating a truncated file or an API-key-only
    /// `auth.json` (no refresh lineage to reconcile).
    public static func isValidLogin(_ json: String) -> Bool {
        guard let obj = object(json),
            let tokens = obj["tokens"] as? [String: Any],
            let refresh = tokens["refresh_token"] as? String, !refresh.isEmpty
        else { return false }
        return true
    }

    /// Whether `candidate` should replace `current`: a valid, timestamped candidate seeds a
    /// missing destination; an unparseable `current` is treated as stale (a valid candidate
    /// wins); otherwise the strictly-later `last_refresh` wins. Identical bytes are a no-op.
    public static func shouldReplace(candidate: String, current: String?) -> Bool {
        guard isValidLogin(candidate), let cand = lastRefresh(candidate) else { return false }
        guard let current else { return true }
        guard current != candidate else { return false }
        guard let cur = lastRefresh(current) else { return true }
        return cand > cur
    }

    private static func object(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    /// Parse an ISO-8601 UTC instant, tolerating the optional fractional seconds Codex emits.
    private static func date(from stamp: String) -> Date? {
        iso8601(stamp)
    }
}

/// The Grok subscription login (`~/.grok/auth.json`). The file is a map of *scope id*
/// (`"{issuer}::{client_id}"`) → credential entry, so a user can hold an x.ai login and an
/// enterprise OIDC login side by side; reconciliation looks at the x.ai entry and leaves any
/// other scope alone. Freshness is `expires_at` — the CLI rotates the access token in place and
/// pushes the expiry forward, so strictly-later wins, exactly as for Claude.
public enum GrokCredentialFormat {
    /// The scope id Nucleic's own sign-in files its entry under. Kept in lockstep with
    /// `GrokOAuth.scopeID` (NucleicCore, which iOS does not link).
    public static let xaiScopeID =
        "https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828"

    /// The `expires_at` of the reconciled entry (seconds since epoch), or nil if absent or
    /// unparseable. The CLI writes RFC 3339; `create_time` backstops an entry that somehow
    /// carries no expiry.
    public static func expiresAt(_ json: String) -> Double? {
        guard let entry = reconciledEntry(json) else { return nil }
        for field in ["expires_at", "create_time"] {
            if let stamp = entry[field] as? String, let date = iso8601(stamp) {
                return date.timeIntervalSince1970
            }
        }
        return nil
    }

    /// Whether `json` is a usable Grok login: an entry carrying a non-empty `key` (the bearer the
    /// CLI sends) plus the fields its deserializer requires — `create_time`, `user_id`, and an
    /// `auth_mode` the CLI will actually select. Anything short of that is a file the CLI would
    /// reject or ignore, and propagating it would sign the mesh *out*.
    public static func isValidLogin(_ json: String) -> Bool {
        guard let entry = reconciledEntry(json),
            let key = entry["key"] as? String, !key.isEmpty,
            entry["create_time"] is String,
            entry["user_id"] is String,
            let mode = entry["auth_mode"] as? String, selectableAuthModes.contains(mode)
        else { return false }
        return true
    }

    /// Whether `candidate` should replace `current`: a valid candidate seeds a missing
    /// destination; an unparseable `current` is treated as stale; otherwise the strictly-later
    /// `expires_at` wins. Identical bytes are a no-op.
    public static func shouldReplace(candidate: String, current: String?) -> Bool {
        guard isValidLogin(candidate), let cand = expiresAt(candidate) else { return false }
        guard let current else { return true }
        guard current != candidate else { return false }
        guard let cur = expiresAt(current) else { return true }
        return cand > cur
    }

    /// Overlay `candidate`'s scopes onto `current`, preserving every scope `candidate` does not
    /// carry — a Nucleic sign-in must never drop a user's separate enterprise-OIDC entry. Returns
    /// nil when `candidate` isn't parseable JSON. A nil/garbled `current` yields `candidate`
    /// unchanged: there is nothing to preserve.
    public static func merge(candidate: String, into current: String?) -> String? {
        guard let new = object(candidate) else { return nil }
        guard let current, var merged = object(current) else { return candidate }
        for (scope, entry) in new { merged[scope] = entry }
        guard let data = try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys]),
            let string = String(data: data, encoding: .utf8)
        else { return candidate }
        return string
    }

    /// The `auth_mode` values the CLI will actually select a credential for. `grok` and
    /// `web_login` deserialize but are then skipped as the legacy grok.com web session — a file
    /// carrying only those reads as signed out.
    static let selectableAuthModes: Set<String> = ["oidc", "external", "api_key"]

    /// The entry reconciliation applies to: the x.ai scope when present, else the sole entry, else
    /// the first that looks like a live credential (deterministically ordered — dictionary order
    /// is not stable across launches).
    public static func reconciledEntry(_ json: String) -> [String: Any]? {
        guard let root = object(json) else { return nil }
        if let entry = root[xaiScopeID] as? [String: Any] { return entry }
        for scope in root.keys.sorted() {
            guard let entry = root[scope] as? [String: Any] else { continue }
            if let key = entry["key"] as? String, !key.isEmpty { return entry }
        }
        return nil
    }

    private static func object(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }
}

/// Parse an ISO-8601/RFC-3339 UTC instant, tolerating optional fractional seconds.
private func iso8601(_ stamp: String) -> Date? {
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = withFraction.date(from: stamp) { return d }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: stamp)
}
