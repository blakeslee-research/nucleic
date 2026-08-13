import Foundation

/// Grok (xAI subscription) credit usage — the numbers the `grok` CLI's `/usage` screen shows:
/// how much of the billing period's included credit allowance you've consumed, plus the
/// optional on-demand overage bucket that kicks in past it.
///
/// The Grok counterpart to Claude's `SubscriptionUsage` and Codex's `CodexUsage`. Grok's
/// headless stream carries no quota record at all (see `GrokStreamDecoder`), so unlike Codex
/// this is *polled* over HTTP like Claude's — `GrokUsageFetcher` reads
/// `GET /billing?format=credits` from grok's chat proxy with the CLI's own bearer token.
/// The endpoint is internal to the Grok CLI and unversioned, so every field here is optional
/// and every parse is lenient.
///
/// Codable so it rides `DashboardSnapshot` to paired phones unchanged.
public struct GrokUsage: Sendable, Codable, Equatable {
    /// The billing cycle the allowance resets on, lowercased as reported ("weekly",
    /// "monthly"); nil when the response omits it.
    public let cycle: String?
    /// Percent of the included credit allowance consumed, 0–100.
    public let utilization: Double
    /// When the current billing period ends and the allowance refills (nil if not reported).
    public let resetsAt: Date?
    /// Included credits consumed this period, in the response's own units (nil if not reported).
    public let includedUsed: Double?
    /// The period's included credit allowance (nil if not reported).
    public let includedLimit: Double?
    /// On-demand (overage) credits consumed this period, when on-demand billing is in play.
    public let onDemandUsed: Double?
    /// The on-demand spend cap, when one is configured.
    public let onDemandCap: Double?
    /// Whether the account has on-demand billing enabled — decides whether the overage row
    /// is meaningful at all.
    public let onDemandEnabled: Bool
    /// Prepaid credit balance remaining, when the account carries one.
    public let prepaidBalance: Double?

    public init(
        cycle: String?, utilization: Double, resetsAt: Date?,
        includedUsed: Double? = nil, includedLimit: Double? = nil,
        onDemandUsed: Double? = nil, onDemandCap: Double? = nil,
        onDemandEnabled: Bool = false, prepaidBalance: Double? = nil
    ) {
        self.cycle = cycle
        self.utilization = utilization
        self.resetsAt = resetsAt
        self.includedUsed = includedUsed
        self.includedLimit = includedLimit
        self.onDemandUsed = onDemandUsed
        self.onDemandCap = onDemandCap
        self.onDemandEnabled = onDemandEnabled
        self.prepaidBalance = prepaidBalance
    }

    /// The utilization to show at `now`, correcting for a stale snapshot across a period
    /// rollover — the same coarse-poll correction `UsageWindow` and `CodexUsageWindow` make.
    /// Usage is polled hourly, so a period that ended since the last fetch would otherwise
    /// keep reporting its pre-reset percentage; past `resetsAt` it reads as empty (0%).
    public func utilization(at now: Date) -> Double {
        if let resetsAt, now >= resetsAt { return 0 }
        return utilization
    }

    /// Percent of the on-demand cap consumed, when both a cap and a usage figure are
    /// reported and on-demand is actually enabled. Nil otherwise — most accounts never
    /// touch this bucket, and a row of zeroes is noise.
    public var onDemandUtilization: Double? {
        guard onDemandEnabled, let onDemandCap, onDemandCap > 0, let onDemandUsed
        else { return nil }
        return min(100, max(0, onDemandUsed / onDemandCap * 100))
    }

    /// The on-demand percentage at `now`, zeroed past the period rollover to match
    /// ``utilization(at:)``.
    public func onDemandUtilization(at now: Date) -> Double? {
        guard let value = onDemandUtilization else { return nil }
        if let resetsAt, now >= resetsAt { return 0 }
        return value
    }

    /// A short human label for the included-credits row, derived from the billing cycle:
    /// "Weekly credits" / "Monthly credits", falling back to plain "Credits" when the cycle
    /// isn't reported.
    public var cycleLabel: String {
        switch cycle {
        case "weekly": return "Weekly credits"
        case "monthly": return "Monthly credits"
        default: return "Credits"
        }
    }

    /// The headline utilization number — the more constrained of the included allowance and
    /// the on-demand cap, since exhausting either one stops the account.
    public var peakUtilization: Double? {
        [utilization, onDemandUtilization].compactMap { $0 }.max()
    }

    /// True when this snapshot carries a real reading — lets the UI choose between the live
    /// card and the "no data yet" placeholder. A successful parse always does, so this is
    /// really `usage != nil` spelled the way the Codex card reads.
    public var hasData: Bool { true }
}

extension GrokUsage {
    /// Parse the body of grok's `GET /billing?format=credits` response into a snapshot.
    ///
    /// Deliberately lenient about naming and types: the shape is grok-internal and
    /// unversioned, mixes camelCase with snake_case (`onDemandEnabled` *and*
    /// `on_demand_enabled` both appear in the CLI's own decoder), nests some fields under
    /// `currentPeriod`, and may send amounts as JSON numbers or as numeric strings. Returns
    /// `nil` only when no utilization can be derived at all, so a malformed or empty response
    /// never displaces a good snapshot already on screen. `now` is unused for the percentage
    /// itself but anchors any relative reset metadata (injectable for tests).
    public static func fromBillingResponse(_ root: JSONValue, now: Date) -> GrokUsage? {
        // The payload has been seen both bare and wrapped (`{"credits": {...}}` /
        // `{"data": {...}}`); look through the wrapper before falling back to the root.
        let period = root["currentPeriod"] ?? root["current_period"]
        let containers = [root["credits"], root["data"], root["billing"], period, root]
            .compactMap { $0 }
            .filter { $0.objectValue != nil }
        guard !containers.isEmpty else { return nil }

        func number(_ keys: String...) -> Double? {
            for container in containers {
                for key in keys {
                    guard let value = container[key] else { continue }
                    if let n = value.numberValue { return n }
                    if let s = value.stringValue, let n = Double(s) { return n }
                }
            }
            return nil
        }
        func flag(_ keys: String...) -> Bool? {
            for container in containers {
                for key in keys {
                    guard let value = container[key] else { continue }
                    if let b = value.boolValue { return b }
                    if let s = value.stringValue { return s == "true" }
                }
            }
            return nil
        }
        func text(_ keys: String...) -> String? {
            for container in containers {
                for key in keys {
                    if let s = container[key]?.stringValue, !s.isEmpty { return s }
                }
            }
            return nil
        }

        let includedUsed = number("includedUsed", "included_used")
        let includedLimit = number("monthlyLimit", "monthly_limit", "includedLimit", "included_limit")
        // Prefer the server's own percentage; derive one from the raw amounts when it's absent
        // (an account with a limit but no computed percent still has a renderable gauge).
        let reported = number("creditUsagePercent", "credit_usage_percent")
        let derived: Double? = {
            guard let includedLimit, includedLimit > 0 else { return nil }
            guard let used = includedUsed ?? number("totalUsed", "total_used") else { return nil }
            return used / includedLimit * 100
        }()
        guard let percent = reported ?? derived else { return nil }

        return GrokUsage(
            cycle: text("billingCycle", "billing_cycle")?.lowercased(),
            utilization: min(100, max(0, percent)),
            resetsAt: periodEnd(root, period: period, now: now),
            includedUsed: includedUsed,
            includedLimit: includedLimit,
            onDemandUsed: number("onDemandUsed", "on_demand_used"),
            onDemandCap: number("onDemandCap", "on_demand_cap"),
            onDemandEnabled: flag("onDemandEnabled", "on_demand_enabled") ?? false,
            prepaidBalance: number("prepaidBalance", "prepaid_balance"))
    }

    /// When the current billing period ends. The response labels this inconsistently — a flat
    /// `billingPeriodEnd`, an `end` inside `currentPeriod`, or (on older payloads) only the
    /// newest `history` entry's `end` — so try each in turn.
    private static func periodEnd(_ root: JSONValue, period: JSONValue?, now: Date) -> Date? {
        let latestHistory = (root["history"] ?? root["credits"]?["history"])?.arrayValue?.last
        let candidates = [
            root["billingPeriodEnd"], root["billing_period_end"],
            period?["end"], period?["periodEnd"], period?["period_end"],
            root["end"], latestHistory?["end"],
        ]
        for candidate in candidates.compactMap({ $0 }) {
            if let date = parseDate(candidate) { return date }
        }
        // A relative "resets in N seconds" fallback, in case the credits format grows one.
        if let seconds = (root["resetsInSeconds"] ?? root["resets_in_seconds"])?.numberValue {
            return now.addingTimeInterval(seconds)
        }
        return nil
    }

    /// A date field that may arrive as an ISO-8601 string (with or without fractional
    /// seconds) or as a Unix timestamp in seconds or milliseconds.
    static func parseDate(_ value: JSONValue) -> Date? {
        if let number = value.numberValue {
            guard number > 0 else { return nil }
            // Anything past ~year 5138 in seconds is really milliseconds.
            return Date(timeIntervalSince1970: number > 100_000_000_000 ? number / 1000 : number)
        }
        guard let string = value.stringValue, !string.isEmpty else { return nil }
        if let number = Double(string) {
            return Date(timeIntervalSince1970: number > 100_000_000_000 ? number / 1000 : number)
        }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}
