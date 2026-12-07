import Foundation

/// The Antigravity plan's quota for Gemini models, as `agy usage --json` reports it.
///
/// Antigravity meters Gemini models with a **Weekly** and a **Five Hour** window (and Claude models
/// with a separate pair Nucleic does not use, since it runs Claude through Claude Code). The
/// numbers come only from the unmodified `agy`, run as `agy usage --json` (its documented quota
/// subcommand, added for scripted use) in the Antigravity login container: Nucleic never calls
/// Google's quota service itself, which would mean using `agy`'s token outside its runtime.
///
/// `agy`'s JSON schema is not published, so `parse` is deliberately tolerant. It reads the field
/// names compiled into agy 1.5.25 (`groups`/`buckets`, `group_name`, `window_id`,
/// `remaining_fraction`, `reset_time`) in snake or camel case, keeps only the Gemini group, and
/// returns nil rather than guess when it finds no window it can read. A nil snapshot reads to the
/// router as "no quota telemetry", which is neutral, exactly as for a provider that reports none.
public struct AntigravityUsage: Sendable, Equatable {
    public enum WindowKind: String, Sendable, Equatable {
        case fiveHour, weekly, other
    }

    public struct Window: Sendable, Equatable {
        public var kind: WindowKind
        /// Fraction of the window still available, 0 (exhausted) ... 1 (unused).
        public var remainingFraction: Double
        public var resetsAt: Date?

        public init(kind: WindowKind, remainingFraction: Double, resetsAt: Date?) {
            self.kind = kind
            self.remainingFraction = min(1, max(0, remainingFraction))
            self.resetsAt = resetsAt
        }

        /// Percent consumed, 0...100, the router's utilization scale.
        public var utilization: Double { (1 - remainingFraction) * 100 }

        public var windowLength: TimeInterval {
            switch kind {
            case .fiveHour: return 5 * 3600
            case .weekly, .other: return 7 * 86_400
            }
        }
    }

    /// The Gemini group's windows.
    public var windows: [Window]
    /// Routed Gemini SKUs the plan reports as unavailable (Neon and Carbon need a paid plan).
    public var unavailableModels: Set<String>

    public init(windows: [Window], unavailableModels: Set<String> = []) {
        self.windows = windows
        self.unavailableModels = unavailableModels
    }

    // MARK: - Parsing `agy usage --json`

    /// The Gemini SKUs Nucleic routes, matched against model ids `agy` reports (which may carry an
    /// effort suffix, e.g. `gemini-4-neon-high`).
    static let knownSKUs = ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "gemini-4-argon"]

    public static func parse(_ data: Data) -> AntigravityUsage? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var groups: [(label: String, buckets: [[String: Any]])] = []
        collectGroups(root, into: &groups)
        // Prefer groups that name Gemini; else drop the ones that name Claude; else take all.
        let gemini = groups.filter { $0.label.contains("gemini") || $0.label.contains("google") }
        let chosen = !gemini.isEmpty
            ? gemini
            : groups.filter { !$0.label.contains("claude") && !$0.label.contains("anthropic") }
        let windows = chosen.flatMap(\.buckets).compactMap(window(from:))
        var unavailable = Set<String>()
        collectUnavailableModels(root, into: &unavailable)
        guard !windows.isEmpty || !unavailable.isEmpty else { return nil }
        return AntigravityUsage(windows: windows, unavailableModels: unavailable)
    }

    private static let bucketArrayKeys = ["buckets", "quota_buckets", "quotaBuckets", "windows", "limits"]
    private static let labelKeys = [
        "group_name", "groupName", "display_name", "displayName", "name", "group_id", "groupId",
        "model_provider", "modelProvider", "id",
    ]

    /// Every object that holds an array of quota buckets, with a lowercased label naming it.
    private static func collectGroups(_ node: Any, into groups: inout [(label: String, buckets: [[String: Any]])]) {
        if let dict = node as? [String: Any] {
            for key in bucketArrayKeys {
                if let buckets = dict[key] as? [[String: Any]], buckets.contains(where: { window(from: $0) != nil }) {
                    let label = labelKeys.compactMap { dict[$0] as? String }.joined(separator: " ").lowercased()
                    groups.append((label, buckets))
                }
            }
            for (key, value) in dict where !bucketArrayKeys.contains(key) { collectGroups(value, into: &groups) }
        } else if let array = node as? [Any] {
            for value in array { collectGroups(value, into: &groups) }
        }
    }

    private static func window(from bucket: [String: Any]) -> Window? {
        let remaining: Double?
        if let value = number(bucket, ["remaining_fraction", "remainingFraction"]) {
            remaining = value
        } else if let used = number(bucket, ["used_fraction", "usedFraction"]) {
            remaining = 1 - used
        } else if let percent = number(bucket, ["remaining_percent", "remainingPercent"]) {
            remaining = percent / 100
        } else {
            remaining = nil
        }
        guard let remaining, remaining.isFinite else { return nil }
        let resetsAt = date(bucket, ["reset_time", "resetTime", "resets_at", "resetsAt", "quota_reset_time"])
        let label = ["window_id", "windowId", "window", "name", "display_name", "displayName", "id", "period"]
            .compactMap { bucket[$0] as? String }.joined(separator: " ").lowercased()
        let kind: WindowKind
        if label.contains("week") {
            kind = .weekly
        } else if label.contains("five") || label.contains("5h") || label.contains("5-hour")
            || label.contains("5_hour") || label.contains("hour")
        {
            kind = .fiveHour
        } else {
            kind = .other
        }
        return Window(kind: kind, remainingFraction: remaining, resetsAt: resetsAt)
    }

    /// Routed Gemini SKUs that an availability record marks unavailable.
    private static func collectUnavailableModels(_ node: Any, into unavailable: inout Set<String>) {
        if let dict = node as? [String: Any] {
            let ids = ["model_id", "modelId", "model", "model_name", "modelName", "id", "name"]
                .compactMap { dict[$0] as? String }.map { $0.lowercased() }
            let flag = ["available", "is_available", "isAvailable", "enabled"].compactMap { dict[$0] as? Bool }.first
            if flag == false {
                for id in ids {
                    if let sku = knownSKUs.first(where: { id.hasPrefix($0) }) { unavailable.insert(sku) }
                }
            }
            for value in dict.values { collectUnavailableModels(value, into: &unavailable) }
        } else if let array = node as? [Any] {
            for value in array { collectUnavailableModels(value, into: &unavailable) }
        }
    }

    private static func number(_ dict: [String: Any], _ keys: [String]) -> Double? {
        for key in keys {
            if let value = dict[key] as? Double { return value }
            if let value = dict[key] as? Int { return Double(value) }
            if let text = dict[key] as? String, let value = Double(text) { return value }
        }
        return nil
    }

    private static func date(_ dict: [String: Any], _ keys: [String]) -> Date? {
        for key in keys {
            switch dict[key] {
            case let text as String:
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) {
                    return date
                }
                if let seconds = Double(text) { return Date(timeIntervalSince1970: seconds) }
            case let seconds as Double:
                return Date(timeIntervalSince1970: seconds > 1e12 ? seconds / 1000 : seconds)
            case let seconds as Int:
                return Date(timeIntervalSince1970: Double(seconds > 1_000_000_000_000 ? seconds / 1000 : seconds))
            case let proto as [String: Any]:
                // Protobuf JSON's Timestamp as an object: {"seconds": N, "nanos": M}.
                if let seconds = number(proto, ["seconds"]) { return Date(timeIntervalSince1970: seconds) }
            default:
                continue
            }
        }
        return nil
    }
}
