import Foundation

/// A concrete model/effort selection embedded in composer text.
///
/// The syntax deliberately uses the catalog's wire names so it is unambiguous and pasteable:
/// `/override:gpt-6.1-sol-high`. Model names contain hyphens, so parsing works backwards from
/// the small, known effort vocabulary rather than splitting on the first or last `-`.
struct ComposerModelOverride: Equatable {
    struct Selection: Equatable, Hashable {
        let model: String
        let effort: String
    }

    let selection: Selection
    /// UTF-16 range, matching AppKit/Foundation attributed-string indexing.
    let range: NSRange

    private static let directivePattern = try! NSRegularExpression(
        pattern: #"(?<!\S)/override:([^\s]+)"#,
        options: [.caseInsensitive])

    /// The effort spellings accepted in the directive. Friendly UI names are accepted alongside
    /// wire values, but the returned selection is always canonical.
    private static func canonicalEffort(_ raw: String) -> String? {
        switch raw.lowercased() {
        case "auto": "auto"
        case "low": "low"
        case "medium": "medium"
        case "high": "high"
        case "xhigh", "extra": "xhigh"
        case "max": "max"
        case "ultra", "pro": ModelCatalog.proEffort
        default: nil
        }
    }

    static func parse(
        in text: String,
        codexPro: Bool = false,
        allowedModels: [String]? = nil
    ) -> ComposerModelOverride? {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = directivePattern.matches(in: text, range: fullRange)
        let nsText = text as NSString

        for match in matches {
            guard match.numberOfRanges == 2 else { continue }
            let body = nsText.substring(with: match.range(at: 1))
            let lowerBody = body.lowercased()

            // Longest first makes this robust if a future catalog adds one model whose name is
            // a prefix of another. The effort suffix is then validated against that exact SKU.
            //
            // `overrideModels` — not `models` — is the default set: this directive is the only
            // way to reach an unlisted SKU (`ModelCatalog.overrideOnlyModels`), which by design
            // appears in no picker and no routing cell.
            let models = allowedModels ?? ModelCatalog.overrideModels
            for model in models.sorted(by: { $0.count > $1.count }) {
                let prefix = model.lowercased() + "-"
                guard lowerBody.hasPrefix(prefix) else { continue }
                let rawEffort = String(body.dropFirst(prefix.count))
                guard let effort = canonicalEffort(rawEffort),
                      ModelCatalog.efforts(for: model, codexPro: codexPro).contains(effort)
                else { continue }
                return ComposerModelOverride(
                    selection: Selection(model: model, effort: effort),
                    range: match.range)
            }
        }
        return nil
    }

    /// Remove the recognized control token before classification or send. One adjacent whitespace
    /// character goes with it so an inline directive does not leave a doubled space or blank line.
    func promptText(in text: String) -> String {
        let nsText = text as NSString
        guard range.location != NSNotFound,
              range.location >= 0,
              NSMaxRange(range) <= nsText.length
        else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }

        var removal = range
        if NSMaxRange(removal) < nsText.length,
           CharacterSet.whitespacesAndNewlines.contains(
               UnicodeScalar(nsText.character(at: NSMaxRange(removal)))!)
        {
            removal.length += 1
        } else if removal.location > 0,
                  CharacterSet.whitespacesAndNewlines.contains(
                      UnicodeScalar(nsText.character(at: removal.location - 1))!)
        {
            removal.location -= 1
            removal.length += 1
        }

        return nsText.replacingCharacters(in: removal, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Unobserved, reference-backed memoization for composer directive parsing.
///
/// A composer references its parsed override from many derived properties (routing, button state,
/// styling, accessibility, and send preparation). SwiftUI may evaluate each property more than
/// once per body pass, so parsing directly from every accessor ran the regular expression over the
/// complete draft dozens of times per keystroke. Both composers keep one of these boxes in
/// `@State`; mutating the box is only a cache fill and intentionally publishes no observation.
@MainActor
final class ComposerModelOverrideCache {
    private var text: String?
    private var codexPro = false
    private var allowedModels: [String]?
    private var result: ComposerModelOverride?

    func value(
        in text: String,
        codexPro: Bool = false,
        allowedModels: [String]? = nil
    ) -> ComposerModelOverride? {
        guard self.text != text
                || self.codexPro != codexPro
                || self.allowedModels != allowedModels
        else { return result }

        self.text = text
        self.codexPro = codexPro
        self.allowedModels = allowedModels
        result = ComposerModelOverride.parse(
            in: text, codexPro: codexPro, allowedModels: allowedModels)
        return result
    }
}
