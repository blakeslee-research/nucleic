import Foundation
import HydrangeaProtocol
import Testing
import HydrangeaTestSupport

@testable import NucleicCore

/// Locks the parse of Anthropic's `/api/oauth/usage` response (subscription quota).
/// The body below mirrors captures from before and after the July 2026 `limits[]` migration;
/// re-capture and diff if the indicator ever reads wrong after a CLI/API change.
struct SubscriptionUsageTests {
    @Test func nextQuotaPollUsesMinuteOneOfTheCurrentHour() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 2, hour: 12, minute: 0, second: 30)))

        let next = AppStore.nextQuotaPollDate(after: now, calendar: calendar)

        #expect(calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: next
        ) == DateComponents(
            year: 2026, month: 8, day: 2, hour: 12, minute: 1, second: 0))
    }

    @Test func nextQuotaPollAdvancesWhenAlreadyAtMinuteOne() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 2, hour: 12, minute: 1, second: 0)))

        let next = AppStore.nextQuotaPollDate(after: now, calendar: calendar)

        #expect(calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: next
        ) == DateComponents(
            year: 2026, month: 8, day: 2, hour: 13, minute: 1, second: 0))
    }

    private static let sample = Data("""
    {
      "five_hour": { "utilization": 37.0, "resets_at": "2026-06-15T04:29:59.851919+00:00" },
      "seven_day": { "utilization": 14.0, "resets_at": "2026-06-21T01:59:59.851939+00:00" },
      "seven_day_oauth_apps": null,
      "seven_day_opus": null,
      "seven_day_sonnet": { "utilization": 0.0, "resets_at": null },
      "limits": [
        { "kind": "session", "percent": 38, "resets_at": "2026-06-15T04:29:59.851919+00:00", "is_active": false },
        { "kind": "weekly_all", "percent": 15, "resets_at": "2026-06-21T01:59:59.851939+00:00", "is_active": false },
        { "kind": "weekly_scoped", "percent": 68, "resets_at": "2026-06-21T01:59:59.851939+00:00",
          "scope": { "model": { "id": null, "display_name": "Fable" } }, "is_active": true },
        { "kind": "weekly_scoped", "percent": 12, "resets_at": null,
          "scope": { "model": { "display_name": "Sonnet" } }, "is_active": false }
      ],
      "extra_usage": { "is_enabled": false, "monthly_limit": null }
    }
    """.utf8)

    @Test func parsesWindowsAndPeak() throws {
        let usage = try SubscriptionUsageFetcher.parse(Self.sample)

        // Generic limits[] is authoritative over legacy flat buckets.
        #expect(usage.fiveHour?.utilization == 38.0)
        #expect(usage.fiveHour?.resetsAt != nil)
        #expect(usage.sevenDay?.utilization == 15.0)
        #expect(usage.sevenDayFable?.utilization == 68.0)
        // A null per-model window is absent, not zero.
        #expect(usage.sevenDayOpus == nil)
        // A present window with a null reset keeps the utilization but no date.
        #expect(usage.sevenDaySonnet?.utilization == 12.0)
        #expect(usage.sevenDaySonnet?.resetsAt == nil)
        // The headline tracks the most-constrained window.
        #expect(usage.peakUtilization == 68.0)
    }

    @Test func microsecondResetTimestampParses() throws {
        let usage = try SubscriptionUsageFetcher.parse(Self.sample)
        let resets = try #require(usage.fiveHour?.resetsAt)
        // 2026-06-15T04:29:59.851919Z — verify it landed in the right minute.
        let components = Calendar(identifier: .gregorian)
            .dateComponents(in: TimeZone(identifier: "UTC")!, from: resets)
        #expect(components.year == 2026)
        #expect(components.month == 6)
        #expect(components.day == 15)
        #expect(components.hour == 4)
        #expect(components.minute == 29)
    }

    @Test func legacyFlatWindowsRemainSupported() throws {
        let usage = try SubscriptionUsageFetcher.parse(Data("""
        {
          "five_hour": { "utilization": 37.0, "resets_at": null },
          "seven_day": { "utilization": 14.0, "resets_at": null },
          "seven_day_opus": { "utilization": 9.0, "resets_at": null }
        }
        """.utf8))

        #expect(usage.fiveHour?.utilization == 37)
        #expect(usage.sevenDay?.utilization == 14)
        #expect(usage.sevenDayFable == nil)
        #expect(usage.sevenDayOpus?.utilization == 9)
    }

    @Test func malformedGenericEntriesAreIgnored() throws {
        let usage = try SubscriptionUsageFetcher.parse(Data("""
        {
          "five_hour": { "utilization": 8.0, "resets_at": null },
          "limits": [
            { "kind": "weekly_scoped", "percent": null,
              "scope": { "model": { "display_name": "Fable" } } },
            { "kind": "weekly_scoped", "percent": 45, "scope": null }
          ]
        }
        """.utf8))

        #expect(usage.fiveHour?.utilization == 8)
        #expect(usage.sevenDayFable == nil)
    }

    @Test func lapsedWindowReadsAsEmptyUntilRefetched() {
        let reset = Date(timeIntervalSince1970: 1_000_000)
        let window = UsageWindow(utilization: 73.0, resetsAt: reset)
        // Before the reset the cached snapshot is current.
        #expect(window.utilization(at: reset.addingTimeInterval(-60)) == 73.0)
        // At/after the reset the window has rolled over; the stale 73% reads as 0 until
        // the next poll refreshes it, instead of sticking at the pre-reset value.
        #expect(window.utilization(at: reset) == 0)
        #expect(window.utilization(at: reset.addingTimeInterval(60)) == 0)
    }

    @Test func windowWithoutResetIsReportedAsIs() {
        let window = UsageWindow(utilization: 42.0, resetsAt: nil)
        #expect(window.utilization(at: Date(timeIntervalSince1970: 1_000_000)) == 42.0)
    }

    @Test func malformedBodyThrows() {
        #expect(throws: (any Error).self) {
            try SubscriptionUsageFetcher.parse(Data("not json".utf8))
        }
    }

    /// A body that is valid JSON but carries no window this build recognizes — what an
    /// unannounced reshape of the undocumented endpoint looks like — must fail rather than
    /// parse to an all-nil snapshot. An empty success gets *stored*, so `subscriptionUsage`
    /// goes non-nil while `peakUtilization` stays nil: every consumer's guard then reads it as
    /// "no data" and the card falls back to the coarse "Quota OK", with nothing scheduled to
    /// retry and nothing logged. As a thrown error it retries, it logs, and it shows.
    @Test func responseWithNoRecognizedWindowsThrows() {
        #expect(throws: SubscriptionUsageError.self) {
            try SubscriptionUsageFetcher.parse(Data("""
            { "usage_windows": [ { "name": "session", "used_pct": 38 } ] }
            """.utf8))
        }
        // An empty limits array is the same failure, not an empty success.
        #expect(throws: SubscriptionUsageError.self) {
            try SubscriptionUsageFetcher.parse(Data(#"{ "limits": [] }"#.utf8))
        }
    }

    /// Retry pacing after a failed fetch: 30s, doubling per consecutive failure, capped at ten
    /// minutes. The cap matters more than the ramp — quota is a routing input, so an endpoint
    /// that stays down must still be probed often enough that recovery is measured in minutes
    /// rather than in the hourly poll's worst case.
    @Test func quotaRetryDelayEscalatesAndCaps() {
        #expect(AppStore.nextQuotaRetryDelay(after: nil) == 30)
        #expect(AppStore.nextQuotaRetryDelay(after: 30) == 60)
        #expect(AppStore.nextQuotaRetryDelay(after: 60) == 120)
        #expect(AppStore.nextQuotaRetryDelay(after: 300) == 600)
        #expect(AppStore.nextQuotaRetryDelay(after: 600) == 600)
        // And a success resets the ramp, so the next incident starts at 30s again.
        #expect(AppStore.nextQuotaRetryDelay(after: nil) == 30)
    }

    /// A rejected credential must never join the transient-failure ladder. Retrying a dead token
    /// every 30s can't succeed, and the repeated unauthenticated requests are what earn a 429 on
    /// top — after which the rate limit is the visible error and the expired sign-in that caused
    /// it is hidden. Observed in the field: `invalid_grant: Refresh token expired` → two ladder
    /// retries → HTTP 429 pinned for as long as the app stayed open.
    @Test func rejectedCredentialsAreAuthFailuresNotRetryableFaults() {
        #expect(SubscriptionUsageError.http(401).isUnauthorized)
        #expect(SubscriptionUsageError.http(403).isUnauthorized)
        #expect(!SubscriptionUsageError.http(500).isUnauthorized)
        #expect(!SubscriptionUsageError.rateLimited(retryAfter: 30).isUnauthorized)
        #expect(!SubscriptionUsageError.noToken.isUnauthorized)
        // And the card names the remedy rather than the status code.
        #expect(SubscriptionUsageError.http(401).summary == "Claude sign-in expired — sign in again")
        #expect(SubscriptionUsageError.http(500).summary == "HTTP 500")
    }

    /// Rate-limit pacing: the server's `Retry-After` is authoritative when present, clamped so a
    /// malformed or punitive header can't pin the gauge for a day; otherwise the hold escalates
    /// rather than re-arming a constant, since a fixed hold is just a fixed rate of futile
    /// requests renewing the limit it's waiting out.
    @Test func rateLimitBackoffPrefersRetryAfterThenEscalates() {
        typealias Backoff = AppStore
        #expect(Backoff.nextRateLimitBackoff(after: nil, retryAfter: 120) == 120)
        // Clamped at both ends.
        #expect(Backoff.nextRateLimitBackoff(after: nil, retryAfter: 5) == 60)
        #expect(Backoff.nextRateLimitBackoff(after: nil, retryAfter: 86_400) == 3600)
        // A server value wins over wherever the local ladder had climbed to.
        #expect(Backoff.nextRateLimitBackoff(after: 1200, retryAfter: 90) == 90)
        // Without one, escalate 5m → 10m → 20m → capped at 30m.
        #expect(Backoff.nextRateLimitBackoff(after: nil, retryAfter: nil) == 300)
        #expect(Backoff.nextRateLimitBackoff(after: 300, retryAfter: nil) == 600)
        #expect(Backoff.nextRateLimitBackoff(after: 600, retryAfter: nil) == 1200)
        #expect(Backoff.nextRateLimitBackoff(after: 1200, retryAfter: nil) == 1800)
        #expect(Backoff.nextRateLimitBackoff(after: 1800, retryAfter: nil) == 1800)
    }

    /// The usage endpoint reports percentages but never says what they're percentages *of*;
    /// the sibling profile endpoint carries the tier. Parsed leniently — the field has appeared
    /// at the root and nested under `account`, in both spellings.
    @Test func profileParsesTheSubscriptionTier() throws {
        let root = try SubscriptionUsageFetcher.parseProfile(Data("""
        { "rate_limit_tier": "default_claude_max_20x" }
        """.utf8))
        #expect(root.rateLimitTier == "default_claude_max_20x")
        #expect(root.plan?.weight == 6)

        let nested = try SubscriptionUsageFetcher.parseProfile(Data("""
        { "account": { "subscriptionType": "max_5x", "rateLimitTier": "default_claude_max_5x" } }
        """.utf8))
        // `subscription_type` is preferred when both are present, matching how the OAuth
        // login already records the plan.
        #expect(nested.subscriptionType == "max_5x")
        #expect(nested.plan?.weight == 3.5)

        // A tier we can't size, and a body carrying neither field, both leave the plan unknown
        // rather than guessed — the router reads that as "don't weigh this lane".
        let pooled = try SubscriptionUsageFetcher.parseProfile(Data("""
        { "organization": { "rate_limit_tier": "enterprise_seat" } }
        """.utf8))
        #expect(pooled.plan?.weight == nil)
        #expect(pooled.plan?.rawValue == "enterprise_seat")
        let empty = try SubscriptionUsageFetcher.parseProfile(Data("{}".utf8))
        #expect(empty.plan == nil)
    }

    @Test func malformedProfileThrows() {
        #expect(throws: (any Error).self) {
            try SubscriptionUsageFetcher.parseProfile(Data("not json".utf8))
        }
    }
}
