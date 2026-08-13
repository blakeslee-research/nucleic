import Foundation
import Testing

@testable import HydrangeaProtocol

/// `CodexUsage` — parsing the `codex` `account/rateLimits/updated` snapshot, the stale-window
/// correction, window labels, and Codable round-tripping (it rides both `AgentEvent` and
/// `DashboardSnapshot`).
@Suite struct CodexUsageTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func parsesCamelCaseAppServerShape() throws {
        let params: JSONValue = ["rateLimits": [
            "primary": [
                "usedPercent": 12, "windowDurationMins": 10080,
                "resetsAt": 1_700_003_600],
            "secondary": nil]]
        let usage = try #require(CodexUsage.fromRateLimitsNotification(params, now: now))
        #expect(usage.weekly?.utilization == 12)
        #expect(usage.weekly?.windowMinutes == 10080)
        #expect(usage.weekly?.resetsAt == Date(timeIntervalSince1970: 1_700_003_600))
        #expect(usage.peakUtilization == 12)
        #expect(usage.hasData)
    }

    @Test func parsesSnakeCaseCoreShape() throws {
        // The exec/core wire uses snake_case and may nest under `rate_limits`.
        let params: JSONValue = ["rate_limits": [
            "secondary": ["used_percent": 5, "window_minutes": 10080, "resets_in_seconds": 60]]]
        let usage = try #require(CodexUsage.fromRateLimitsNotification(params, now: now))
        #expect(usage.weekly?.utilization == 5)
        #expect(usage.weekly?.resetsAt == now.addingTimeInterval(60))
    }

    @Test func ignoresLegacyShortPrimaryWindow() {
        // On the old two-window schema, `primary` alone is the retired short window.
        let params: JSONValue = ["rateLimits": [
            "primary": ["usedPercent": 42.5, "windowDurationMins": 300]]]
        #expect(CodexUsage.fromRateLimitsNotification(params, now: now) == nil)
    }

    @Test func choosesWeeklyWindowAcrossLegacyTwoWindowShape() throws {
        let params: JSONValue = ["rateLimits": [
            "primary": ["usedPercent": 80, "windowDurationMins": 300],
            "secondary": ["usedPercent": 20, "windowDurationMins": 10080]]]
        let usage = try #require(CodexUsage.fromRateLimitsNotification(params, now: now))
        #expect(usage.weekly?.utilization == 20)
        #expect(usage.weekly?.windowMinutes == 10080)
    }

    @Test func parsesMultiBucketResponseWhenCompatibilityViewIsAbsent() throws {
        let params: JSONValue = ["rateLimitsByLimitId": ["codex": [
            "primary": ["usedPercent": 8, "windowDurationMins": 10080],
            "secondary": nil]]]
        let usage = try #require(CodexUsage.fromRateLimitsNotification(params, now: now))
        #expect(usage.weekly?.utilization == 8)
    }

    @Test func clampsUtilizationAndDropsEmptySnapshots() {
        let over: JSONValue = ["rateLimits": ["secondary": ["usedPercent": 140]]]
        #expect(CodexUsage.fromRateLimitsNotification(over, now: now)?.weekly?.utilization == 100)
        // No usable window ⇒ nil, so a malformed push never displaces a good snapshot.
        #expect(CodexUsage.fromRateLimitsNotification(["rateLimits": [:]], now: now) == nil)
        #expect(CodexUsage.fromRateLimitsNotification(["rateLimits": ["secondary": ["windowMinutes": 10080]]], now: now) == nil)
    }

    @Test func lapsedWindowReadsAsEmpty() {
        let window = CodexUsageWindow(utilization: 80, windowMinutes: 300, resetsAt: now.addingTimeInterval(60))
        #expect(window.utilization(at: now) == 80)                       // before reset: as-is
        #expect(window.utilization(at: now.addingTimeInterval(120)) == 0)  // past reset: freed
        // A window with no reset is always reported as-is.
        let noReset = CodexUsageWindow(utilization: 30, windowMinutes: nil, resetsAt: nil)
        #expect(noReset.utilization(at: now.addingTimeInterval(1_000_000)) == 30)
    }

    @Test func windowLabelsFromLength() {
        #expect(CodexUsageWindow(utilization: 0, windowMinutes: 300, resetsAt: nil).label == "5-hour")
        #expect(CodexUsageWindow(utilization: 0, windowMinutes: 10080, resetsAt: nil).label == "Weekly")
        #expect(CodexUsageWindow(utilization: 0, windowMinutes: nil, resetsAt: nil).label == nil)
    }

    /// `planType` is the only place the two ChatGPT Pro tiers are tellable apart — codex spells
    /// the $100 one `prolite` and the $200 one `pro` — so it has to survive every snapshot
    /// shape we've seen windows arrive in, not just the one the current app-server emits.
    @Test func readsPlanTypeFromEveryNestingTheWindowsUse() throws {
        func planType(_ params: JSONValue) throws -> String? {
            try #require(CodexUsage.fromRateLimitsNotification(params, now: now)).planType
        }
        let window: JSONValue = ["usedPercent": 12, "windowDurationMins": 10080]
        // Alongside the windows, inside the `rateLimits` wrapper.
        #expect(try planType(["rateLimits": ["primary": window, "planType": "prolite"]]) == "prolite")
        // Bare at the params root, next to the wrapper.
        #expect(try planType(["rateLimits": ["primary": window], "planType": "pro"]) == "pro")
        // And in the multi-bucket shape.
        #expect(try planType([
            "rateLimitsByLimitId": ["codex": ["primary": window, "plan_type": "plus"]]]) == "plus")
        // Absent (or empty) stays nil rather than becoming a plan we'd weigh.
        #expect(try planType(["rateLimits": ["primary": window]]) == nil)
        #expect(try planType(["rateLimits": ["primary": window, "planType": ""]]) == nil)
    }

    /// The two Pro tiers differ by 4x on the Codex ladder, so mapping them to the same weight
    /// would be worse than not knowing the plan at all.
    @Test func proLiteAndProAreWeighedApart() {
        let proLite = SubscriptionPlan.codex("prolite")
        let pro = SubscriptionPlan.codex("pro")
        #expect(proLite.weight == 10)
        #expect(pro.weight == 40)
        #expect(SubscriptionPlan.codex("self_serve_business_prolite").weight == proLite.weight)
        #expect(SubscriptionPlan.codex("plus").weight == 2)
        // Pooled, usage-based and unrecognized tiers aren't a per-seat percentage of anything,
        // so they stay unweighted rather than being guessed at.
        #expect(SubscriptionPlan.codex("enterprise").weight == nil)
        #expect(SubscriptionPlan.codex("self_serve_business_usage_based").weight == nil)
        #expect(SubscriptionPlan.codex("some_future_tier").weight == nil)
        // The raw identifier round-trips either way, so an unknown tier is still reportable.
        #expect(SubscriptionPlan.codex("some_future_tier").rawValue == "some_future_tier")
    }

    /// Claude's tiers arrive as `subscription_type`/`rate_limit_tier` strings whose suffixes
    /// have changed before, so they're matched by substring.
    @Test func claudeTiersMapBySubstring() {
        #expect(SubscriptionPlan.claude("default_claude_max_20x").weight == 6)
        #expect(SubscriptionPlan.claude("default_claude_max_5x").weight == 3.5)
        // An unqualified "max" is the entry Max tier, not the top one.
        #expect(SubscriptionPlan.claude("max").weight == 3.5)
        #expect(SubscriptionPlan.claude("pro").weight == 1)
        #expect(SubscriptionPlan.claude("free").weight == 0.15)
        #expect(SubscriptionPlan.claude("team_premium").weight == nil)
        #expect(SubscriptionPlan.claude("enterprise").weight == nil)
        #expect(SubscriptionPlan.claude("something_new").weight == nil)
        #expect(SubscriptionPlan.claude("max").vendor == .claude)
        #expect(SubscriptionPlan.codex("pro").vendor == .codex)
    }

    @Test func codableRoundTrips() throws {
        let usage = CodexUsage(
            weekly: CodexUsageWindow(utilization: 12, windowMinutes: 10080, resetsAt: nil),
            planType: "prolite")
        let data = try JSONEncoder().encode(usage)
        #expect(try JSONDecoder().decode(CodexUsage.self, from: data) == usage)
        // A payload from before `planType` existed still decodes — the field is additive.
        let legacy = Data("""
        {"weekly":{"utilization":12,"windowMinutes":10080}}
        """.utf8)
        #expect(try JSONDecoder().decode(CodexUsage.self, from: legacy).planType == nil)
    }
}
