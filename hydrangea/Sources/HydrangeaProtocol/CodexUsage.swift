import Foundation

/// One Codex (ChatGPT-subscription) rate-limit window — the shape the `codex` app-server
/// pushes in its `account/rateLimits/updated` notification: a percentage consumed plus the
/// window's length and when it refreshes. Codex used to report a short rolling window
/// (`primary`, ~5 hours) alongside a long one (`secondary`, weekly), but the short window has
/// been retired — Codex now enforces only the weekly limit — so this is the Codex counterpart
/// to Claude's `UsageWindow`.
public struct CodexUsageWindow: Sendable, Codable, Equatable {
    /// Percent of the window consumed, 0–100.
    public let utilization: Double
    /// The window's length in minutes, when reported. Used only to label the row ("5-hour"
    /// vs "Weekly"); the percentage and reset are what actually render.
    public let windowMinutes: Int?
    /// When this window rolls over and frees capacity (nil if not reported). Computed from
    /// codex's *relative* `resetsInSeconds` at the moment the snapshot was decoded, so it
    /// survives the wire and the periodic re-render as an absolute instant.
    public let resetsAt: Date?

    public init(utilization: Double, windowMinutes: Int?, resetsAt: Date?) {
        self.utilization = utilization
        self.windowMinutes = windowMinutes
        self.resetsAt = resetsAt
    }

    /// The utilization to show at `now`, correcting for a stale snapshot across a reset — the
    /// same coarse-poll correction `UsageWindow` makes. Codex only pushes a fresh snapshot
    /// during a turn, so between turns a lapsed window would otherwise report its stale
    /// pre-reset percentage; once `resetsAt` has passed it reads as empty (0%) instead.
    public func utilization(at now: Date) -> Double {
        if let resetsAt, now >= resetsAt { return 0 }
        return utilization
    }

    /// A short human label derived from the window's length: sub-day windows read as "N-hour",
    /// a ~week reads "Weekly", other multiples of a day read "N-day". `nil` when codex omits the
    /// length, so the caller can fall back to a positional default ("5-hour" / "Weekly").
    public var label: String? {
        guard let windowMinutes, windowMinutes > 0 else { return nil }
        if windowMinutes % (60 * 24) == 0 {
            let days = windowMinutes / (60 * 24)
            return days == 7 ? "Weekly" : "\(days)-day"
        }
        let hours = windowMinutes / 60
        return hours >= 1 ? "\(hours)-hour" : "\(windowMinutes)-min"
    }
}

/// Codex subscription usage — the rolling weekly rate-limit window the `codex` app-server
/// reports for a ChatGPT-authenticated account, the Codex counterpart to Claude's
/// `SubscriptionUsage`. Unlike Claude's (polled from an OAuth usage endpoint), these arrive
/// as a push notification (`account/rateLimits/updated`) during a turn, so the newest one
/// seen is the freshest available (`AppStore.codexUsage`). Codable so it rides both the
/// normalized `AgentEvent` stream and `DashboardSnapshot` to paired phones unchanged.
public struct CodexUsage: Sendable, Codable, Equatable {
    /// The weekly rolling window — the only limit Codex enforces now that the short
    /// (~5-hour) window has been retired.
    public let weekly: CodexUsageWindow?
    /// The ChatGPT plan this snapshot was taken under, verbatim from the app-server's
    /// `planType` (`plus`, `prolite`, `pro`, `team`, …); nil when the snapshot omits it.
    ///
    /// Worth having because it is the *only* place the two Pro tiers are distinguishable:
    /// codex's `PlanType` enum spells the $100 tier `prolite` and the $200 tier `pro`. It
    /// rides the rate-limits notification we already parse, so reading it costs no extra
    /// network call. See `SubscriptionPlan.codex(_:)` for what each value is worth.
    public let planType: String?

    public init(weekly: CodexUsageWindow?, planType: String? = nil) {
        self.weekly = weekly
        self.planType = planType
    }

    /// The headline utilization number.
    public var peakUtilization: Double? { weekly?.utilization }

    /// True when the weekly window carries a real reading — lets the UI choose between the
    /// live card and the "no data yet" placeholder.
    public var hasData: Bool { weekly != nil }
}

extension CodexUsage {
    /// Parse the `params` of a codex `account/rateLimits/updated` notification into a snapshot.
    ///
    /// Deliberately lenient about field naming (camelCase from the app-server, snake_case from
    /// the exec/core wire) and missing fields, since the shape is codex-internal and unversioned:
    /// returns `nil` only when no window can be read at all, so a malformed or empty snapshot
    /// never displaces a good one already on screen. `now` anchors the window's relative
    /// reset metadata to an absolute `resetsAt` (injectable for tests).
    public static func fromRateLimitsNotification(_ params: JSONValue, now: Date) -> CodexUsage? {
        // `primary` and `secondary` are positional slots, not durable window identities. When
        // Codex retired the short window it moved the surviving weekly window into `primary`.
        // Prefer a day-scale window from either slot, then retain the old `secondary` fallback
        // for captures that omitted duration metadata.
        let byLimitID = params["rateLimitsByLimitId"] ?? params["rate_limits_by_limit_id"]
        let root = params["rateLimits"] ?? params["rate_limits"]
            ?? byLimitID?["codex"] ?? params
        let primary = window(root["primary"], now: now)
        let secondary = window(root["secondary"], now: now)
        let weekly = [primary, secondary]
            .compactMap { $0 }
            .filter { ($0.windowMinutes ?? 0) >= 24 * 60 }
            .max { ($0.windowMinutes ?? 0) < ($1.windowMinutes ?? 0) }
            ?? secondary
        guard let weekly else { return nil }
        // `planType` sits alongside `primary`/`secondary` in the snapshot, but captures have
        // been seen with the snapshot both wrapped and bare, so check every level we looked
        // for windows in.
        let containers: [JSONValue?] = [root, params, byLimitID?["codex"]]
        let planType = containers
            .compactMap { $0 }
            .lazy
            .compactMap { ($0["planType"] ?? $0["plan_type"])?.stringValue }
            .first { !$0.isEmpty }
        return CodexUsage(weekly: weekly, planType: planType)
    }

    /// One window object → `CodexUsageWindow`; `nil` unless it carries a usable percentage.
    private static func window(_ value: JSONValue?, now: Date) -> CodexUsageWindow? {
        guard let value, value.objectValue != nil,
              let used = (value["usedPercent"] ?? value["used_percent"])?.numberValue
        else { return nil }
        let minutes = (
            value["windowDurationMins"] ?? value["window_duration_mins"]
                ?? value["windowMinutes"] ?? value["window_minutes"]
        )?.intValue
        let absoluteReset = (value["resetsAt"] ?? value["resets_at"])?.numberValue
            .map { Date(timeIntervalSince1970: $0) }
        let relativeReset = (value["resetsInSeconds"] ?? value["resets_in_seconds"])?.numberValue
            .map { now.addingTimeInterval($0) }
        return CodexUsageWindow(
            utilization: min(100, max(0, used)), windowMinutes: minutes,
            resetsAt: absoluteReset ?? relativeReset)
    }
}
