import Foundation
import Testing

@testable import HydrangeaProtocol

/// `GrokUsage` — parsing grok's `GET /billing?format=credits` body (an internal, unversioned
/// shape, so the parser is deliberately lenient), the period-rollover correction, the
/// on-demand gating, and Codable round-tripping (it rides `DashboardSnapshot` to phones).
@Suite struct GrokUsageTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func parsesCamelCaseBody() throws {
        let body: JSONValue = [
            "creditUsagePercent": 42,
            "billingCycle": "Monthly",
            "billingPeriodEnd": 1_700_003_600,
            "includedUsed": 210,
            "monthlyLimit": 500,
            "onDemandEnabled": true,
            "onDemandUsed": 5,
            "onDemandCap": 20,
            "prepaidBalance": 12,
        ]
        let usage = try #require(GrokUsage.fromBillingResponse(body, now: now))
        #expect(usage.utilization == 42)
        #expect(usage.cycle == "monthly")
        #expect(usage.cycleLabel == "Monthly credits")
        #expect(usage.resetsAt == Date(timeIntervalSince1970: 1_700_003_600))
        #expect(usage.includedUsed == 210)
        #expect(usage.includedLimit == 500)
        #expect(usage.onDemandUtilization == 25)
        #expect(usage.prepaidBalance == 12)
        #expect(usage.peakUtilization == 42)
        #expect(usage.hasData)
    }

    @Test func parsesSnakeCaseBodyWrappedInCredits() throws {
        // Wrapped payload, snake_case keys, numbers and flags arriving as strings, and the
        // period end nested under `current_period` as ISO-8601.
        let body: JSONValue = [
            "credits": [
                "credit_usage_percent": 8,
                "billing_cycle": "WEEKLY",
                "on_demand_enabled": "true",
                "on_demand_used": "3",
                "on_demand_cap": "12",
            ],
            "current_period": ["end": "2023-11-14T22:13:20Z"],
        ]
        let usage = try #require(GrokUsage.fromBillingResponse(body, now: now))
        #expect(usage.utilization == 8)
        #expect(usage.cycle == "weekly")
        #expect(usage.cycleLabel == "Weekly credits")
        #expect(usage.resetsAt == now)
        #expect(usage.onDemandUtilization == 25)
    }

    @Test func derivesPercentFromAmountsWhenServerOmitsIt() throws {
        let fromIncluded: JSONValue = ["includedUsed": 25, "monthlyLimit": 200]
        #expect(GrokUsage.fromBillingResponse(fromIncluded, now: now)?.utilization == 12.5)
        // `totalUsed` stands in when the included-only figure is missing.
        let fromTotal: JSONValue = ["total_used": 50, "included_limit": 200]
        #expect(GrokUsage.fromBillingResponse(fromTotal, now: now)?.utilization == 25)
        // A reported percentage wins over the derivable one.
        let both: JSONValue = ["creditUsagePercent": 3, "includedUsed": 100, "monthlyLimit": 200]
        #expect(GrokUsage.fromBillingResponse(both, now: now)?.utilization == 3)
    }

    @Test func clampsUtilizationAndDropsUnreadableBodies() {
        #expect(GrokUsage.fromBillingResponse(["creditUsagePercent": 140], now: now)?.utilization == 100)
        #expect(GrokUsage.fromBillingResponse(["creditUsagePercent": -5], now: now)?.utilization == 0)
        // Nothing derivable ⇒ nil, so a malformed poll never displaces a good snapshot.
        #expect(GrokUsage.fromBillingResponse([:], now: now) == nil)
        #expect(GrokUsage.fromBillingResponse(["monthlyLimit": 500], now: now) == nil)
        #expect(GrokUsage.fromBillingResponse(["includedUsed": 10, "monthlyLimit": 0], now: now) == nil)
        #expect(GrokUsage.fromBillingResponse("not an object", now: now) == nil)
    }

    @Test func onDemandRowNeedsEnabledFlagAndCap() throws {
        let disabled: JSONValue = [
            "creditUsagePercent": 10, "onDemandUsed": 5, "onDemandCap": 20]
        let parsed = try #require(GrokUsage.fromBillingResponse(disabled, now: now))
        #expect(parsed.onDemandEnabled == false)
        #expect(parsed.onDemandUtilization == nil)   // off ⇒ the overage row is noise
        #expect(parsed.peakUtilization == 10)
        // Enabled but uncapped, or capped with no usage figure, is equally unrenderable.
        let uncapped = GrokUsage(
            cycle: nil, utilization: 10, resetsAt: nil,
            onDemandUsed: 5, onDemandCap: 0, onDemandEnabled: true)
        #expect(uncapped.onDemandUtilization == nil)
        let unused = GrokUsage(
            cycle: nil, utilization: 10, resetsAt: nil, onDemandCap: 20, onDemandEnabled: true)
        #expect(unused.onDemandUtilization == nil)
        // The headline number is the more constrained of the two buckets.
        let overage = GrokUsage(
            cycle: nil, utilization: 10, resetsAt: nil,
            onDemandUsed: 18, onDemandCap: 20, onDemandEnabled: true)
        #expect(overage.peakUtilization == 90)
    }

    @Test func lapsedPeriodReadsAsEmpty() {
        let usage = GrokUsage(
            cycle: "weekly", utilization: 80, resetsAt: now.addingTimeInterval(60),
            onDemandUsed: 10, onDemandCap: 20, onDemandEnabled: true)
        #expect(usage.utilization(at: now) == 80)                        // before reset: as-is
        #expect(usage.utilization(at: now.addingTimeInterval(120)) == 0)   // past reset: refilled
        #expect(usage.onDemandUtilization(at: now) == 50)
        #expect(usage.onDemandUtilization(at: now.addingTimeInterval(120)) == 0)
        // No reported reset ⇒ always as-is, and the overage row stays absent when it's off.
        let noReset = GrokUsage(cycle: nil, utilization: 30, resetsAt: nil)
        #expect(noReset.utilization(at: now.addingTimeInterval(1_000_000)) == 30)
        #expect(noReset.onDemandUtilization(at: now) == nil)
        #expect(noReset.cycleLabel == "Credits")
    }

    @Test func readsPeriodEndFromEachReportedShape() {
        func resetsAt(_ body: JSONValue) -> Date? {
            GrokUsage.fromBillingResponse(body, now: now)?.resetsAt
        }
        let expected = Date(timeIntervalSince1970: 1_700_003_600)
        #expect(resetsAt(["creditUsagePercent": 1, "billing_period_end": 1_700_003_600]) == expected)
        #expect(resetsAt(["creditUsagePercent": 1, "currentPeriod": ["periodEnd": 1_700_003_600]]) == expected)
        #expect(resetsAt(["creditUsagePercent": 1, "end": 1_700_003_600]) == expected)
        // Older payloads carry the window only on the newest history entry.
        let history: JSONValue = ["creditUsagePercent": 1, "history": [
            ["end": 1_600_000_000], ["end": 1_700_003_600]]]
        #expect(resetsAt(history) == expected)
        // Relative fallback, anchored on `now`.
        #expect(resetsAt(["creditUsagePercent": 1, "resetsInSeconds": 3600]) == now.addingTimeInterval(3600))
        #expect(resetsAt(["creditUsagePercent": 1]) == nil)
    }

    @Test func parsesDatesInEveryReportedEncoding() {
        let expected = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(GrokUsage.parseDate(1_700_000_000) == expected)                 // epoch seconds
        #expect(GrokUsage.parseDate(1_700_000_000_000) == expected)             // epoch millis
        #expect(GrokUsage.parseDate("1700000000") == expected)                  // numeric string
        #expect(GrokUsage.parseDate("2023-11-14T22:13:20Z") == expected)        // ISO-8601
        #expect(GrokUsage.parseDate("2023-11-14T22:13:20.000Z") == expected)    // …with fraction
        #expect(GrokUsage.parseDate("") == nil)
        #expect(GrokUsage.parseDate("whenever") == nil)
        #expect(GrokUsage.parseDate(0) == nil)
    }

    @Test func codableRoundTrips() throws {
        let usage = GrokUsage(
            cycle: "monthly", utilization: 42, resetsAt: now,
            includedUsed: 210, includedLimit: 500,
            onDemandUsed: 5, onDemandCap: 20, onDemandEnabled: true, prepaidBalance: 12)
        let data = try JSONEncoder().encode(usage)
        #expect(try JSONDecoder().decode(GrokUsage.self, from: data) == usage)
    }
}
