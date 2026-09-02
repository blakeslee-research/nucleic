import Foundation
import NucleicCore

/// Entity types as a person picks them. The store deliberately accepts free-form classifiers, but
/// the viewer should still make the shared vocabulary discoverable — especially `feature`, whose
/// living-plan semantics are useful only when authors choose it consistently.
enum KnowledgeEntityTypeMenu {
    /// Types already used by this graph, followed by starter types it has not used yet. The stored
    /// spelling is never normalized here; as with relation types, the graph's own vocabulary wins.
    static func options(existing: [String]) -> (used: [String], suggested: [String]) {
        var seen = Set<String>()
        let used = existing
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(KnowledgeGraphFilter.fold($0)).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let suggested = KnowledgeEntityTypeVocabulary.suggested.filter {
            !seen.contains(KnowledgeGraphFilter.fold($0))
        }
        return (used, suggested)
    }
}

/// Relation types as a person picks them, rather than as the store spells them.
///
/// A relation type is a wire value — `depends_on`, `part_of`, `supersedes` — chosen by whichever
/// agent first wrote that edge, and typing one by hand is the step where a graph acquires
/// `depends_on`, `dependsOn` and `depends on` as three unrelated kinds of edge. So the viewer offers
/// the vocabulary the graph already uses, plus the handful the docs recommend, and only falls back
/// to free text when the person genuinely means something new.
///
/// Nothing here changes what is stored: ``label(_:)`` is display only, and the raw string a menu
/// item carries is exactly what goes into ``KnowledgeRelationUpsert``.
enum KnowledgeRelationVocabulary {
    /// Sentinel selections for the type menu. Both are impossible relation types — a leading
    /// control character cannot survive the store's trimming — so neither can collide with a real
    /// one from the graph.
    static let unchosen = ""
    static let custom = "\u{1}custom"

    /// The starter vocabulary, in the order the menu lists it. Read `from --type--> to`: these are
    /// the verbs that describe how two pieces of a codebase stand to each other, which is what the
    /// graph is for. Deliberately short — a long menu is a worse prompt than a good example.
    static let suggested = [
        "depends_on", "part_of", "implements", "supersedes", "replaces", "documents",
        "tests", "configures", "produces", "consumes", "owned_by", "related_to",
    ]

    /// What the menu shows: every type this graph already uses, then the suggestions it doesn't.
    ///
    /// The graph's own vocabulary comes first because reusing an existing type is the point — a new
    /// edge should join the ones already there rather than start a synonym beside them.
    static func options(existing: [String]) -> (used: [String], suggested: [String]) {
        var seen = Set<String>()
        let used = existing
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(KnowledgeGraphFilter.fold($0)).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let rest = suggested.filter { !seen.contains(KnowledgeGraphFilter.fold($0)) }
        return (used, rest)
    }

    /// `depends_on` → "depends on", `serializesWrites` → "serializes writes", `HTTP_route` →
    /// "HTTP route".
    ///
    /// Separators and camel-case humps become spaces, and a word is lowercased only when its casing
    /// looks incidental — `Depends` is a capitalized ordinary word, `HTTP` and `gRPC` are not, and
    /// flattening those to "http" would make the label wrong rather than tidy.
    static func label(_ type: String) -> String {
        let trimmed = type.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "untyped" }
        var words: [String] = []
        var current = ""
        var previous: Character?
        for character in trimmed {
            if character == "_" || character == "-" || character.isWhitespace {
                if !current.isEmpty { words.append(current); current = "" }
                previous = nil
                continue
            }
            // Break before a capital that follows a lowercase letter or a digit — the hump a reader
            // already sees. A run of capitals (`HTTPRoute`) stays whole until the run ends, and a
            // lone lowercase lead-in is part of its word rather than a word of its own: `gRPC` and
            // `iOS` are one thing each, not "g RPC" and "i OS".
            if let previous, character.isUppercase, previous.isLowercase || previous.isNumber,
                !(current.count == 1 && current.first?.isLowercase == true) {
                words.append(current)
                current = ""
            }
            current.append(character)
            previous = character
        }
        if !current.isEmpty { words.append(current) }
        return words.map(softLowercased).joined(separator: " ")
    }

    /// Lowercase a word only when the capital is decorative: the rest of it is already lowercase and
    /// it is all letters. `Depends` → "depends"; `HTTP`, `gRPC`, `v2` are left alone.
    private static func softLowercased(_ word: String) -> String {
        guard let first = word.first, first.isUppercase,
            word.allSatisfy({ $0.isLetter }),
            word.dropFirst().allSatisfy({ $0.isLowercase })
        else { return word }
        return word.lowercased()
    }
}

/// Name lookup for the viewer's entity fields — the "other entity" of a relation, and the target of
/// a merge.
///
/// Typing a name by hand is how a relation ends up pointing at `MergeQueue ` or `mergequeue` when
/// the graph holds `MergeQueue`: the store would fold the second onto the same row, but the first
/// silently conjures a near-duplicate. Ranking the graph's own names in front of the field turns
/// that into a pick.
///
/// Pure functions over the snapshot's nodes, so the ranking is testable without a window — same
/// reason ``KnowledgeGraphFilter`` is written this way, and it reuses that type's folding so a
/// search here and a filter there agree on what "the same name" means.
enum KnowledgeEntitySearch {
    /// How many suggestions the field shows at once.
    static let limit = 8

    /// Entities matching `query`, best first: the exact name, then names that start with it, then
    /// names that merely contain it, then entities matched on their type alone. Within a tier,
    /// most-connected first — a hub is the likelier thing to mean than a leaf that happens to sort
    /// earlier.
    ///
    /// An empty query lists the graph's most-connected entities rather than nothing, so the field
    /// is useful before the first keystroke.
    static func rank(
        _ query: String, in nodes: [KnowledgeGraphSnapshot.Node], excluding excluded: String? = nil,
        limit: Int = limit
    ) -> [KnowledgeGraphSnapshot.Node] {
        let needle = KnowledgeGraphFilter.fold(query)
        let skip = excluded.map(KnowledgeGraphFilter.fold)
        let candidates = nodes.filter { KnowledgeGraphFilter.fold($0.name) != skip }
        let ranked = candidates.compactMap { node -> (tier: Int, node: KnowledgeGraphSnapshot.Node)? in
            guard !needle.isEmpty else { return (0, node) }
            let name = KnowledgeGraphFilter.fold(node.name)
            if name == needle { return (0, node) }
            if name.hasPrefix(needle) { return (1, node) }
            if name.contains(needle) { return (2, node) }
            if KnowledgeGraphFilter.fold(node.type).contains(needle) { return (3, node) }
            return nil
        }
        return ranked.sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.node.relationCount != rhs.node.relationCount {
                return lhs.node.relationCount > rhs.node.relationCount
            }
            return KnowledgeGraphFilter.fold(lhs.node.name) < KnowledgeGraphFilter.fold(rhs.node.name)
        }
        .prefix(limit)
        .map(\.node)
    }

    /// The entity this text already names, folded the way the store folds names — so a field
    /// holding `mergequeue` knows it is pointing at `MergeQueue` and does not offer to create it.
    static func exactMatch(
        _ text: String, in nodes: [KnowledgeGraphSnapshot.Node]
    ) -> KnowledgeGraphSnapshot.Node? {
        let needle = KnowledgeGraphFilter.fold(text)
        guard !needle.isEmpty else { return nil }
        return nodes.first { KnowledgeGraphFilter.fold($0.name) == needle }
    }
}
