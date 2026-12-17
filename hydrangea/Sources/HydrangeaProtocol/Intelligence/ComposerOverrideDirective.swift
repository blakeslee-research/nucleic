import Foundation

/// The composer's `/override:<model>-<effort>` directive for a remote composer, validated against
/// the host's projected `WireModelCatalog`.
///
/// This is the phone's counterpart of the Mac's `ComposerModelOverride` and accepts the same
/// syntax: a whitespace-delimited token, case-insensitive, naming a catalog SKU followed by `-`
/// and an effort, e.g. `/override:claude-opus-5-5-high`. SKUs contain hyphens, so the body is
/// matched against the known SKUs (longest first) and the remainder is read as the effort, rather
/// than splitting on a dash.
///
/// One difference from the Mac: the Mac also accepts override-only SKUs that appear in no picker.
/// Those aren't in the projected catalog, so a remote composer recognizes picker models only. An
/// unrecognized directive stays ordinary prompt text, exactly as on the Mac.
public struct ComposerOverrideDirective: Equatable, Sendable {
    public let model: String
    public let effort: String
    /// The directive token's range in the text it was parsed from.
    public let range: Range<String.Index>

    public static let prefix = "/override:"

    /// The effort spellings accepted in the directive. Friendly names are accepted alongside the
    /// wire values; the parsed effort is always the wire value.
    static func canonicalEffort(_ raw: String) -> String? {
        switch raw.lowercased() {
        case "auto": "auto"
        case "low": "low"
        case "medium": "medium"
        case "high": "high"
        case "xhigh", "extra": "xhigh"
        case "max": "max"
        case "ultra", "pro": "ultra"
        default: nil
        }
    }

    /// The first valid directive in `text`, or nil. `models` are the SKUs the directive may name
    /// with the efforts each supports. An existing chat passes only its own backend's models,
    /// because a chat can't change provider.
    public static func parse(
        in text: String, models: [(sku: String, efforts: [String])]
    ) -> ComposerOverrideDirective? {
        guard text.range(of: prefix, options: .caseInsensitive) != nil else { return nil }
        let candidates = models.sorted { $0.sku.count > $1.sku.count }

        var index = text.startIndex
        while index < text.endIndex {
            // Token boundaries: the directive must start the text or follow whitespace, and runs
            // to the next whitespace.
            if text[index].isWhitespace {
                index = text.index(after: index)
                continue
            }
            let tokenEnd = text[index...].firstIndex(where: \.isWhitespace) ?? text.endIndex
            let token = text[index..<tokenEnd]
            if token.count > prefix.count,
               token.prefix(prefix.count).lowercased() == prefix
            {
                let body = token.dropFirst(prefix.count).lowercased()
                for model in candidates {
                    let skuPrefix = model.sku.lowercased() + "-"
                    guard body.hasPrefix(skuPrefix) else { continue }
                    let rawEffort = String(body.dropFirst(skuPrefix.count))
                    guard let effort = canonicalEffort(rawEffort),
                          model.efforts.contains(effort)
                    else { continue }
                    return ComposerOverrideDirective(
                        model: model.sku, effort: effort, range: index..<tokenEnd)
                }
            }
            index = tokenEnd
        }
        return nil
    }

    /// Parse against every model in `catalog`, or only `backend`'s when one is given.
    public static func parse(
        in text: String, catalog: WireModelCatalog, backend: BackendID? = nil
    ) -> ComposerOverrideDirective? {
        let models = backend.map { catalog.models(for: $0) } ?? catalog.allModels
        return parse(in: text, models: models.map { ($0.sku, $0.efforts) })
    }

    /// `text` with the directive removed, so it is neither classified nor sent. One adjacent
    /// whitespace character goes with it, so an inline directive leaves no doubled space.
    public func promptText(in text: String) -> String {
        guard range.lowerBound >= text.startIndex, range.upperBound <= text.endIndex else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var removal = range
        if removal.upperBound < text.endIndex, text[removal.upperBound].isWhitespace {
            removal = removal.lowerBound..<text.index(after: removal.upperBound)
        } else if removal.lowerBound > text.startIndex,
                  text[text.index(before: removal.lowerBound)].isWhitespace
        {
            removal = text.index(before: removal.lowerBound)..<removal.upperBound
        }
        var stripped = text
        stripped.removeSubrange(removal)
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
