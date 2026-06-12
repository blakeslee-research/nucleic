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

    static let fallbackModel = "claude-opus-4-8"
    static let fallbackEffort = "high"

    static let defaultModelKey = "nucleic.defaultModel"
    static let defaultEffortKey = "nucleic.defaultEffort"
    static let defaultAutoKey = "nucleic.defaultAuto"

    static var storedDefaultModel: String {
        UserDefaults.standard.string(forKey: defaultModelKey) ?? fallbackModel
    }
    static var storedDefaultEffort: String {
        UserDefaults.standard.string(forKey: defaultEffortKey) ?? fallbackEffort
    }
    static var storedDefaultAuto: Bool {
        UserDefaults.standard.bool(forKey: defaultAutoKey)
    }
}
