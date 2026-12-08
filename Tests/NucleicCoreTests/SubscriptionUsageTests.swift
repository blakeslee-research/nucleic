import Foundation
import HydrangeaProtocol
import Testing
import HydrangeaTestSupport

@testable import NucleicCore

/// Locks the parse of Anthropic's `/api/oauth/usage` response (subscription quota).
/// The body below mirrors captures from before and after the July 2026 `limits[]` migration;
/// re-capture and diff if the indicator ever reads wrong after a CLI/API change.
struct SubscriptionUsageTests {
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

}
