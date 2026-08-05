import Foundation

/// Which subscription tier an account is on, and how much compute that tier is worth relative
/// to the others — the missing half of quota awareness.
///
/// A percentage consumed is only meaningful against the size of the thing being consumed.
/// 30% left on Claude Max 20x is far more work than 30% left on ChatGPT Plus, so the
/// Intelligence router needs a scalar it can actually compare across lanes
/// (`IntelligenceRouter.Limits.planWeights`).
///
/// **The weights are calibrated from observed weekly bands, not marketing multipliers**, for
/// two reasons the naive reading gets wrong:
///
/// 1. Anthropic's "5x"/"20x" are *per-5-hour-session* multipliers. The weekly cap — the window
///    the router actually binds on — compresses them hard: reported weekly Sonnet allowances run
///    roughly 40–80h (Pro), 140–280h (Max 5x) and 240–480h (Max 20x), i.e. ≈1 / 3.5 / 6.
/// 2. OpenAI's Codex multipliers stay linear across Plus → Pro 5x → Pro 20x, and at equal price
///    the Codex lane absorbs roughly twice the coding-agent work (a $20 Plus plan covers what
///    needs a $100 Max 5x plan on Claude). Hence the 2x parity factor on the Codex ladder.
///
/// Everything is expressed in Claude-Pro units (Claude Pro = 1.0). Only *ratios between two
/// lanes* ever affect a routing decision, so the choice of unit is presentational.
///
/// Pooled and usage-based tiers (team, business, enterprise, edu) deliberately carry **no**
/// weight: their headroom isn't a per-seat percentage, and inventing a number would bias
/// routing on a fiction. An unknown weight is neutral, never a penalty.
public struct SubscriptionPlan: Sendable, Codable, Equatable {
    public enum Vendor: String, Sendable, Codable {
        case claude
        case codex
    }

    public let vendor: Vendor
    /// The identifier exactly as the vendor reported it (`default_claude_max_20x`, `prolite`, …),
    /// kept verbatim so an unrecognized future tier still round-trips and can be shown.
    public let rawValue: String
    /// Relative compute for this tier in Claude-Pro units, or nil when the tier isn't
    /// comparable (pooled/usage-based plans and anything unrecognized).
    public let weight: Double?

    public init(vendor: Vendor, rawValue: String, weight: Double?) {
        self.vendor = vendor
        self.rawValue = rawValue
        self.weight = weight
    }

    /// A Claude plan from `/api/oauth/profile`. Accepts either the `subscription_type`
    /// (`max_20x`, `pro`) or the `rate_limit_tier` (`default_claude_max_20x`) spelling — the
    /// endpoint has used both — and matches by substring so a prefix/suffix change degrades to
    /// a coarser tier instead of dropping to unknown.
    public static func claude(_ identifier: String) -> SubscriptionPlan {
        let normalized = identifier.lowercased()
        let weight: Double?
        if normalized.contains("max") {
            // 20x first, since an unqualified "max" falls through to the 5x tier.
            weight = normalized.contains("20x") ? 6.0 : 3.5
        } else if normalized.contains("team") || normalized.contains("enterprise") {
            weight = nil
        } else if normalized.contains("pro") {
            weight = 1.0
        } else if normalized.contains("free") {
            weight = 0.15
        } else {
            weight = nil
        }
        return SubscriptionPlan(vendor: .claude, rawValue: identifier, weight: weight)
    }

    /// A Codex plan from the app-server's `planType` (or, as a fallback, the ChatGPT OAuth
    /// token's `chatgpt_plan_type` claim — the same taxonomy).
    ///
    /// The distinction that matters: **`prolite` is the $100 Pro tier (5x Plus)** and **`pro` is
    /// the $200 tier (20x Plus)**. They are separate values in codex's own `PlanType` enum, which
    /// is what makes the two Pro tiers tellable apart without guessing.
    public static func codex(_ identifier: String) -> SubscriptionPlan {
        let normalized = identifier.lowercased()
        let weight: Double?
        switch normalized {
        case "free": weight = 0.3
        case "go": weight = 0.8
        case "plus": weight = 2.0
        // ProLite ($100): 5x Plus on a linear ladder, times the 2x cross-vendor parity factor.
        case "prolite", "self_serve_business_prolite": weight = 10.0
        // Pro ($200): 20x Plus.
        case "pro": weight = 40.0
        // Pooled, usage-based and unrecognized tiers are not comparable per-seat.
        default: weight = nil
        }
        return SubscriptionPlan(vendor: .codex, rawValue: identifier, weight: weight)
    }
}
