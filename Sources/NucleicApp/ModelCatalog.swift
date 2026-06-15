import Foundation

/// Selectable Claude model SKUs and effort levels, plus the persistence keys for
/// the per-app defaults applied to new chats.
enum ModelCatalog {
    /// Full model SKUs the picker offers (not friendly aliases).
    static let models: [String] = [
        "claude-opus-4-8",
        "claude-opus-4-8[1m]",
        "claude-sonnet-4-6",
        "claude-haiku-4-5",
    ]
    static let efforts: [String] = ["low", "medium", "high", "xhigh", "max"]

    /// A pretty, human label for a model SKU (e.g. "claude-opus-4-8[1m]" → "Opus
    /// 4.8 (1M)"). Falls back to a best-effort prettifier for unknown SKUs.
    static func displayName(_ sku: String) -> String {
        switch sku {
        case "claude-opus-4-8": return "Opus 4.8"
        case "claude-opus-4-8[1m]": return "Opus 4.8 (1M)"
        case "claude-sonnet-4-6": return "Sonnet 4.6"
        case "claude-haiku-4-5": return "Haiku 4.5"
        default: return prettify(sku)
        }
    }

    private static func prettify(_ sku: String) -> String {
        var stem = sku
        if stem.hasPrefix("claude-") { stem.removeFirst("claude-".count) }
        var suffix = ""
        if let open = stem.firstIndex(of: "["), let close = stem.firstIndex(of: "]") {
            suffix = " (\(stem[stem.index(after: open)..<close].uppercased()))"  // [1m] → (1M)
            stem = String(stem[..<open])
        }
        let parts = stem.split(separator: "-")
        guard let family = parts.first else { return sku }
        let familyName = family.prefix(1).uppercased() + family.dropFirst()
        let version = parts.dropFirst().joined(separator: ".")
        return version.isEmpty ? "\(familyName)\(suffix)" : "\(familyName) \(version)\(suffix)"
    }

    static let fallbackModel = "claude-opus-4-8"
    static let fallbackEffort = "high"

    /// Approximate input context-window size (tokens) for a model SKU, used by the
    /// composer's session context-usage indicator. `[1m]` variants get the 1M window;
    /// every other Claude model uses the standard 200K.
    static func contextWindow(for sku: String) -> Int {
        sku.contains("[1m]") ? 1_000_000 : 200_000
    }

    static let defaultModelKey = "nucleic.defaultModel"
    static let defaultEffortKey = "nucleic.defaultEffort"
    static let defaultAutoKey = "nucleic.defaultAuto"
    static let defaultAutoShipKey = "nucleic.defaultAutoShip"

    static var storedDefaultModel: String {
        UserDefaults.standard.string(forKey: defaultModelKey) ?? fallbackModel
    }
    static var storedDefaultEffort: String {
        UserDefaults.standard.string(forKey: defaultEffortKey) ?? fallbackEffort
    }
    static var storedDefaultAuto: Bool {
        UserDefaults.standard.bool(forKey: defaultAutoKey)
    }
    static var storedDefaultAutoShip: Bool {
        UserDefaults.standard.bool(forKey: defaultAutoShipKey)
    }
}
