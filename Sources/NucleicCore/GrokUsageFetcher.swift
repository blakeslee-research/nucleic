import Foundation
import HydrangeaPluginGrok
import HydrangeaProtocol

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum GrokUsageError: Error, Sendable {
    /// No grok subscription token on disk (never logged in, or authenticated with an
    /// `XAI_API_KEY`, which bills through console.x.ai rather than the credit allowance).
    case noToken
    case badResponse
    case http(Int)
}

/// Fetches `GrokUsage` from the Grok CLI's chat proxy — the same `GET /billing?format=credits`
/// call that backs `grok`'s own `/usage` screen and its `x.ai/billing` ACP extension.
///
/// Grok's headless stream reports no quota (unlike Codex, which pushes one during a turn), so
/// this follows Claude's polled shape instead: `AppStore.startQuotaPolling()` calls it hourly
/// and holds the last good value when a fetch fails. `nonisolated` and stateless — safe to call
/// from the main actor, since the network await runs off-main.
public enum GrokUsageFetcher {
    /// grok's default chat proxy. `GROK_CLI_CHAT_PROXY_BASE_URL` overrides it (the CLI honors
    /// the same variable), so a staging or self-hosted proxy is reachable without a rebuild.
    static let defaultBaseURL = "https://cli-chat-proxy.grok.com/v1"

    static var baseURL: String {
        let override = ProcessInfo.processInfo.environment["GROK_CLI_CHAT_PROXY_BASE_URL"]
        guard let override, !override.isEmpty else { return defaultBaseURL }
        return override
    }

    /// Fetch with whatever subscription token `grok login` left on disk.
    public static func fetch() async throws -> GrokUsage {
        guard let token = bearerToken() else { throw GrokUsageError.noToken }
        return try await fetch(token: token)
    }

    /// Fetch with an explicit bearer token. The token is sent only as an `Authorization`
    /// header and never logged — grok stores it 0600 for a reason.
    public static func fetch(token: String) async throws -> GrokUsage {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: trimmed + "/billing?format=credits") else {
            throw GrokUsageError.badResponse
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GrokUsageError.badResponse }
        guard http.statusCode == 200 else { throw GrokUsageError.http(http.statusCode) }
        return try parse(data, now: Date())
    }

    static func parse(_ data: Data, now: Date) throws -> GrokUsage {
        guard let root = try? JSONValue(parsing: data),
              let usage = GrokUsage.fromBillingResponse(root, now: now)
        else { throw GrokUsageError.badResponse }
        return usage
    }

    /// The directory grok keeps its credentials in — `~/.grok`, relocatable via `GROK_HOME`
    /// (the same variable the CLI reads).
    static var grokHome: URL {
        if let override = ProcessInfo.processInfo.environment["GROK_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok")
    }

    /// Reads the subscription bearer out of grok's `auth.json`, whose top level is keyed by
    /// *scope id* — `"{issuer}::{client_id}"` for the current OAuth login, or the bare
    /// `https://accounts.x.ai/sign-in` of the legacy web session grok's older docs read with
    /// `jq -r '."https://accounts.x.ai/sign-in".key'` (the CLI now strips that one on load).
    /// Prefers the scope Nucleic and the CLI both write today, then the legacy key, then any
    /// entry carrying a key, so an additional or renamed scope still resolves. Returns nil
    /// (rather than throwing) whenever the file is absent or unreadable: an API-key user simply
    /// has no credit allowance to report.
    static func bearerToken() -> String? {
        let path = grokHome.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: path),
              let root = try? JSONValue(parsing: data),
              let entries = root.objectValue
        else { return nil }

        func key(of entry: JSONValue?) -> String? {
            guard let value = (entry?["key"] ?? entry?["access_token"] ?? entry?["accessToken"])?
                .stringValue, !value.isEmpty
            else { return nil }
            return value
        }
        for scope in [GrokOAuth.scopeID, "https://accounts.x.ai/sign-in"] {
            if let preferred = key(of: entries[scope]) { return preferred }
        }
        // Deterministic across launches: the dictionary's own order is not stable.
        for issuer in entries.keys.sorted() {
            if let value = key(of: entries[issuer]) { return value }
        }
        return nil
    }
}
