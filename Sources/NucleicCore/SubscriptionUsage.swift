import Foundation
import HydrangeaProtocol
import HydrangeaCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// os.Logger on Darwin; the stderr shim in PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

/// Subscription-quota tracing (category "quota"). The usage endpoint is undocumented and
/// unversioned, so every fetch failure is logged — a quota Nucleic can't read silently
/// de-weights the Claude lane in Intelligence routing, which is exactly the failure that used
/// to be invisible. Diagnose with
/// `log show --last 6h --predicate 'subsystem == "com.nucleic" AND category == "quota"'`.
let quotaLog = Logger(subsystem: "com.nucleic", category: "quota")

/// One subscription rate-limit window from the usage endpoint.
public struct UsageWindow: Sendable, Equatable {
    /// Percent of the window consumed, 0–100.
    public let utilization: Double
    /// When this window rolls over and frees capacity (nil if the server omits it).
    public let resetsAt: Date?

    public init(utilization: Double, resetsAt: Date?) {
        self.utilization = utilization
        self.resetsAt = resetsAt
    }

    /// The utilization to show at `now`, correcting for stale snapshots across a reset.
    /// Usage is polled hourly at minute 01 (see `AppStore.startQuotaPolling`), so once
    /// `resetsAt` has passed the cached snapshot still reports the pre-reset percentage
    /// until the next fetch lands. The window has already rolled over and freed its
    /// capacity by then, so a lapsed window reads as empty (0%) rather than showing the
    /// stale, now-wrong value. Windows with no `resetsAt` are reported as-is.
    public func utilization(at now: Date) -> Double {
        if let resetsAt, now >= resetsAt { return 0 }
        return utilization
    }
}

/// Quantitative Claude **subscription** usage (Pro/Max) — the same numbers the
/// `claude` CLI's `/usage` screen shows: how much of your rolling 5-hour and weekly
/// windows you've consumed. This is plan usage, *not* API billing.
///
/// Sourced from the undocumented `GET /api/oauth/usage` endpoint, authenticated with the
/// subscription OAuth token from Nucleic's mediated credential store (`ClaudeLoginKeychain`) —
/// refreshed on demand by `ClaudeCredentialBroker.freshAccessToken()`. The endpoint is internal to
/// Claude Code and may change without notice, so every caller must tolerate
/// `SubscriptionUsageFetcher.fetch()` throwing and fall back to the coarser `rate_limit_event`
/// status (see `AppStore.latestRateLimit`).
public struct SubscriptionUsage: Sendable, Equatable {
    /// The rolling 5-hour ("session") limit.
    public let fiveHour: UsageWindow?
    /// The rolling 7-day ("weekly") limit, across all models.
    public let sevenDay: UsageWindow?
    /// The weekly Fable sub-limit (nil when the plan has no included Fable cap).
    public let sevenDayFable: UsageWindow?
    /// The weekly Opus sub-limit (nil when the plan has no separate Opus cap).
    public let sevenDayOpus: UsageWindow?
    /// The weekly Sonnet sub-limit.
    public let sevenDaySonnet: UsageWindow?

    public init(
        fiveHour: UsageWindow?, sevenDay: UsageWindow?,
        sevenDayFable: UsageWindow? = nil,
        sevenDayOpus: UsageWindow?, sevenDaySonnet: UsageWindow?
    ) {
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.sevenDayFable = sevenDayFable
        self.sevenDayOpus = sevenDayOpus
        self.sevenDaySonnet = sevenDaySonnet
    }

    /// The most-constrained window's utilization — what a single headline indicator
    /// should track, since hitting *any* window throttles you.
    public var peakUtilization: Double? {
        [fiveHour, sevenDay, sevenDayFable, sevenDayOpus, sevenDaySonnet]
            .compactMap { $0?.utilization }.max()
    }
}

/// The account metadata `GET /api/oauth/usage` doesn't carry: which plan the subscription is
/// on. Kept alongside quota telemetry for account presentation and diagnostics; routing uses
/// the percentage's pace through its own period rather than comparing plan sizes.
///
/// Sourced from the sibling `GET /api/oauth/profile` endpoint, reachable with the same
/// subscription token (Nucleic's OAuth already requests the `user:profile` scope). Like the
/// usage endpoint it is internal to Claude Code and unversioned, so both fields are optional
/// and the parse is lenient.
public struct ClaudeProfile: Sendable, Equatable {
    /// `subscription_type` when present (`max_20x`, `pro`, …) — the more direct spelling.
    public let subscriptionType: String?
    /// `rate_limit_tier` (`default_claude_max_20x`, `default_claude_max_5x`, …) — present on
    /// more accounts than `subscription_type`, so it's the reliable fallback.
    public let rateLimitTier: String?

    public init(subscriptionType: String?, rateLimitTier: String?) {
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
    }

    /// The plan tier, preferring the direct subscription label over the rate-limit tier.
    /// Nil when the response carried neither, so account metadata stays unknown rather than
    /// guessing a tier.
    public var plan: SubscriptionPlan? {
        guard let identifier = [subscriptionType, rateLimitTier]
            .compactMap({ $0 }).first(where: { !$0.isEmpty })
        else { return nil }
        return .claude(identifier)
    }
}

public enum SubscriptionUsageError: Error, Sendable {
    /// No Claude Code OAuth token in the keychain (logged out, or using an API key).
    case noToken
    case badResponse
    /// The response parsed as JSON but carried no window this build recognizes — the shape
    /// drifted. Deliberately an *error* rather than a `SubscriptionUsage` with five nil
    /// windows: an empty success is stored, looks like data to `subscriptionUsage != nil`,
    /// and then renders as the coarse "Quota OK" fallback with nothing to retry and nothing
    /// to diagnose. As a failure it retries and it logs.
    case noWindows
    /// Rate-limited (429), carrying the server's own `Retry-After` when it sent one. Split out
    /// from `.http` because guessing a hold interval is what makes a 429 stick: the endpoint
    /// tells us how long it wants to be left alone, and honoring that beats any constant.
    case rateLimited(retryAfter: TimeInterval?)
    case http(Int)

    /// The credential was rejected (401/403). Not a transient fault — the same token retried
    /// sooner just fails again, and repeated unauthenticated requests are precisely what earns
    /// a 429 on top. Callers must hold off rather than re-fire a ladder.
    public var isUnauthorized: Bool {
        if case .http(let status) = self { return status == 401 || status == 403 }
        return false
    }

    /// A short, stable label for logs and the usage card's error line. The auth cases name the
    /// remedy instead of the status code: "HTTP 401" tells a user nothing they can act on.
    public var summary: String {
        switch self {
        case .noToken: return "not signed in to Claude"
        case .badResponse: return "unreadable response"
        case .noWindows: return "no recognized usage windows in response"
        case .rateLimited: return "rate-limited by Anthropic"
        case .http(401), .http(403): return "Claude sign-in expired — sign in again"
        case .http(let status): return "HTTP \(status)"
        }
    }
}

/// Fetches `SubscriptionUsage` from Anthropic's OAuth usage endpoint. `nonisolated`
/// and stateless: safe to call from the main actor — the network await runs off-main.
public enum SubscriptionUsageFetcher {
    private static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let profileEndpoint = URL(string: "https://api.anthropic.com/api/oauth/profile")!
    /// The OAuth beta the CLI sends on this endpoint (mirrors claude 2.1.x).
    private static let oauthBeta = "oauth-2025-04-20"

    /// Fetch using whatever token is currently in the mediated store. Prefer ``fetch(token:)`` with
    /// a broker-refreshed token so an expired access token self-heals instead of silently failing.
    public static func fetch() async throws -> SubscriptionUsage {
        guard let token = oauthToken() else { throw SubscriptionUsageError.noToken }
        return try await fetch(token: token)
    }

    /// Fetch with an explicit access token — the one ``ClaudeCredentialBroker/freshAccessToken()``
    /// returns after refreshing through Nucleic's own OAuth. Keeps usage polling self-sufficient:
    /// it no longer needs a session turn (or the external CLI) to rotate the keychain token first.
    public static func fetch(token: String) async throws -> SubscriptionUsage {
        try parse(try await get(endpoint, token: token))
    }

    /// Fetch the account's plan tier from the sibling profile endpoint, with the same token and
    /// headers as ``fetch(token:)``. Polled beside usage (see `AppStore.startQuotaPolling`)
    /// because the plan only changes when the subscription does — it's the *denominator* for
    /// the usage percentages, not a second live gauge.
    public static func fetchProfile(token: String) async throws -> ClaudeProfile {
        try parseProfile(try await get(profileEndpoint, token: token))
    }

    /// Fetch the plan tier using whatever token is currently in the mediated store.
    public static func fetchProfile() async throws -> ClaudeProfile {
        guard let token = oauthToken() else { throw SubscriptionUsageError.noToken }
        return try await fetchProfile(token: token)
    }

    /// One authenticated GET against an OAuth endpoint, shared by usage and profile so the two
    /// can never drift apart on headers, timeout, or status handling.
    private static func get(_ url: URL, token: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(oauthBeta, forHTTPHeaderField: "anthropic-beta")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SubscriptionUsageError.badResponse }
        if http.statusCode == 429 {
            throw SubscriptionUsageError.rateLimited(retryAfter: Self.retryAfter(http))
        }
        guard http.statusCode == 200 else { throw SubscriptionUsageError.http(http.statusCode) }
        return data
    }

    /// `Retry-After` in delta-seconds, the form this endpoint sends. The HTTP-date form is
    /// deliberately not parsed — it reads as nil and the caller falls back to its own escalating
    /// hold, which is safer than mis-parsing a date into a bogus (or zero) interval.
    private static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)),
              seconds > 0
        else { return nil }
        return seconds
    }

    /// Reads the access token from Nucleic's prompt-free credential store. On Linux the same
    /// abstraction is backed by Claude's runner-side credentials file.
    static func oauthToken() -> String? {
        guard let json = ClaudeLoginKeychain.read(),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String
        else { return nil }
        return token
    }

    static func parse(_ data: Data) throws -> SubscriptionUsage {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SubscriptionUsageError.badResponse
        }
        func window(_ obj: [String: Any]?, utilizationKeys: [String] = ["utilization"]) -> UsageWindow? {
            guard let obj,
                  let util = utilizationKeys.lazy
                    .compactMap({ (obj[$0] as? NSNumber)?.doubleValue }).first else { return nil }
            let resets = (obj["resets_at"] as? String).flatMap(parseDate)
            return UsageWindow(utilization: util, resetsAt: resets)
        }

        // Anthropic's richer response shape (introduced in July 2026) carries the
        // authoritative buckets in a generic `limits` array. In particular, Fable has no
        // `seven_day_fable` field: it arrives as a `weekly_scoped` entry whose model id may
        // be null and whose display name is "Fable". Prefer these entries over the legacy
        // flat fields, which are null or can lag on migrated accounts.
        struct LimitCandidate {
            let window: UsageWindow
            let isActive: Bool
        }
        var session: LimitCandidate?
        var weekly: LimitCandidate?
        var scoped: [String: LimitCandidate] = [:]
        func prefer(_ candidate: LimitCandidate, over current: LimitCandidate?) -> Bool {
            guard let current else { return true }
            if candidate.isActive != current.isActive { return candidate.isActive }
            return candidate.window.utilization > current.window.utilization
        }
        if let limits = json["limits"] as? [[String: Any]] {
            for limit in limits {
                guard let parsed = window(limit, utilizationKeys: ["percent", "utilization"]),
                      let kind = limit["kind"] as? String else { continue }
                let candidate = LimitCandidate(
                    window: parsed, isActive: limit["is_active"] as? Bool ?? false)
                switch kind {
                case "session":
                    if prefer(candidate, over: session) { session = candidate }
                case "weekly_all":
                    if prefer(candidate, over: weekly) { weekly = candidate }
                case "weekly_scoped":
                    guard let scope = limit["scope"] as? [String: Any],
                          let model = scope["model"] as? [String: Any] else { continue }
                    // `id` is currently null for Fable, so display_name is the primary key.
                    let label = (model["display_name"] as? String)
                        ?? (model["id"] as? String)
                    guard let label = label?.lowercased() else { continue }
                    // Collapse versioned labels ("Fable 5.1", "Claude Fable 5.1") into one
                    // family so duplicate migration-era entries can be ranked together.
                    let family = ["fable", "opus", "sonnet"].first(where: label.contains)
                        ?? label
                    if prefer(candidate, over: scoped[family]) { scoped[family] = candidate }
                default:
                    continue
                }
            }
        }
        func scopedWindow(containing family: String) -> UsageWindow? {
            scoped.first { $0.key.contains(family) }?.value.window
        }
        func flatWindow(_ key: String) -> UsageWindow? {
            window(json[key] as? [String: Any])
        }
        let usage = SubscriptionUsage(
            fiveHour: session?.window ?? flatWindow("five_hour"),
            sevenDay: weekly?.window ?? flatWindow("seven_day"),
            sevenDayFable: scopedWindow(containing: "fable") ?? flatWindow("seven_day_fable"),
            sevenDayOpus: scopedWindow(containing: "opus") ?? flatWindow("seven_day_opus"),
            sevenDaySonnet: scopedWindow(containing: "sonnet") ?? flatWindow("seven_day_sonnet"))
        // Every subscription reports at least the rolling session window, so recovering none
        // means the response shape moved out from under this parser — surface it instead of
        // storing an all-nil snapshot that is indistinguishable from never having fetched.
        guard usage.peakUtilization != nil else { throw SubscriptionUsageError.noWindows }
        return usage
    }

    /// Pull the plan tier out of the profile response. The tier has been seen both at the root
    /// and nested under `account` / `organization`, so look through each in turn rather than
    /// pinning one shape.
    static func parseProfile(_ data: Data) throws -> ClaudeProfile {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SubscriptionUsageError.badResponse
        }
        let containers = [json, json["account"] as? [String: Any], json["organization"] as? [String: Any]]
            .compactMap { $0 }
        func field(_ keys: String...) -> String? {
            for container in containers {
                for key in keys {
                    if let value = container[key] as? String, !value.isEmpty { return value }
                }
            }
            return nil
        }
        return ClaudeProfile(
            subscriptionType: field("subscription_type", "subscriptionType"),
            rateLimitTier: field("rate_limit_tier", "rateLimitTier"))
    }

    /// The endpoint stamps microsecond fractional seconds (`…851919+00:00`); try the
    /// fractional-seconds parser first, then fall back to whole seconds.
    private static func parseDate(_ string: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}
