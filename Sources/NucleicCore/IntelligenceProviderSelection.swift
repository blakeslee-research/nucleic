import Foundation
import HydrangeaProtocol

/// Settings › Agents › Intelligence › Providers: which providers the Intelligence router may route
/// to. Any combination of the routed providers can be chosen; an empty selection means "Any
/// connected". The router treats the selection as `pinned` (see `IntelligenceRouter.route`).
///
/// Stored under the original single-provider key (`nucleic.intelligencePinnedProvider`, a shared
/// preference synced over the mesh) as a comma-separated list of `BackendID` raw values, so a value
/// written before the multi-select existed (`"claudeCode"`) reads as a one-provider selection, and
/// the synced preference keeps its string type.
public enum IntelligenceProviderSelection {
    /// The providers the router has a lane for, in Settings order.
    public static let selectable: [BackendID] = [.claudeCode, .codex, .antigravity, .grok]

    public static func displayName(_ backend: BackendID) -> String {
        switch backend {
        case .claudeCode: return "Claude"
        case .codex, .codexExec: return "OpenAI"
        case .antigravity: return "Google"
        case .grok: return "xAI"
        default: return backend.rawValue
        }
    }

    /// The stored selection. Unknown or non-routed values are ignored; `codexExec` counts as OpenAI.
    public static func parse(_ raw: String?) -> Set<BackendID> {
        let values = (raw ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        return Set(values.compactMap { value -> BackendID? in
            guard let backend = BackendID(rawValue: value) else { return nil }
            let lane = backend == .codexExec ? BackendID.codex : backend
            return selectable.contains(lane) ? lane : nil
        })
    }

    /// The stored form, in Settings order. Every provider selected is the same as none ("Any
    /// connected"), so it is stored as empty.
    public static func format(_ selection: Set<BackendID>) -> String {
        let chosen = selectable.filter(selection.contains)
        guard chosen.count < selectable.count else { return "" }
        return chosen.map(\.rawValue).joined(separator: ",")
    }

    /// One line for the Settings control: "Any connected", or the chosen names in Settings order.
    public static func summary(_ selection: Set<BackendID>) -> String {
        let chosen = selectable.filter(selection.contains)
        guard !chosen.isEmpty, chosen.count < selectable.count else { return "Any connected" }
        return chosen.map(displayName).joined(separator: ", ")
    }
}
