import Foundation

/// Retired model SKUs mapped to the SKU that replaced them — the one place an incremental model
/// update is declared. Adding an entry here is all a new generation needs: settings reads
/// (`ModelCatalog.currentModel`) and persisted chats (`upgradeStoredModel` at session load,
/// which covers Orchestra supervisors and workers since they are ordinary sessions) both
/// follow it.
///
/// Only a *strict* successor belongs here — one better on every axis the old SKU was picked
/// for — because the remap is silent. Every retired SKU maps straight to the live one (no
/// chains), which the catalog tests enforce.
public enum ModelSuccession {
    public static let successors: [String: String] = [
        "claude-fable-5": "claude-fable-5-2",
        "claude-fable-5-1": "claude-fable-5-2",
        "claude-opus-5": "claude-opus-5-6",
        "claude-opus-5-5": "claude-opus-5-6",
        "claude-sonnet-5": "claude-sonnet-5-6",
        "claude-sonnet-5-5": "claude-sonnet-5-6",
        "gpt-5.6-sol": "gpt-6.1-sol",
        "gpt-6-sol": "gpt-6.1-sol",
        "gpt-5.6-luna": "gpt-6-luna",
        "gpt-5.6-terra": "gpt-6.1-sol",
        "grok-4.5": "grok-4.7",
    ]

    /// `sku` with a retired SKU replaced by its successor; anything else is returned as-is.
    public static func current(_ sku: String) -> String { successors[sku] ?? sku }

    /// Rewrites `session.model` to its successor. Returns true when it changed, so the caller
    /// can persist. Effort is left alone: the successor keeps the same effort ladder.
    @discardableResult
    public static func upgradeStoredModel(_ session: inout Session) -> Bool {
        guard let model = session.model, let successor = successors[model] else { return false }
        session.model = successor
        return true
    }
}
