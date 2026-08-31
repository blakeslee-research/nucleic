import Foundation

public struct ObsidianKnowledgeObservation: Sendable, Equatable {
    public let id: Int64?
    public let text: String

    public init(id: Int64?, text: String) {
        self.id = id
        self.text = text
    }
}

public struct ObsidianKnowledgeRelation: Sendable, Equatable, Hashable {
    public let type: String
    /// The vault filename without `.md`, exactly as it appeared inside the wikilink.
    public let targetFile: String

    public init(type: String, targetFile: String) {
        self.type = type
        self.targetFile = targetFile
    }
}

public struct ObsidianKnowledgeAnchor: Sendable, Equatable, Hashable {
    public let path: String
    public let detail: String?

    public init(path: String, detail: String?) {
        self.path = path
        self.detail = detail
    }
}

public struct ObsidianKnowledgeNote: Sendable, Equatable {
    public let uid: UUID
    public let name: String
    public let type: String
    public let createdAt: Date
    public let updatedAt: Date
    public let observations: [ObsidianKnowledgeObservation]
    public let relations: [ObsidianKnowledgeRelation]
    public let anchors: [ObsidianKnowledgeAnchor]
    /// Frontmatter lines Nucleic does not own, preserved verbatim. Obsidian itself, Templater,
    /// Linter, Dataview and the Properties editor all add `tags`/`aliases`/`cssclasses`; dropping
    /// them on the next export would silently delete user data and fight those plugins forever.
    public let extraFrontmatter: [String]

    public init(
        uid: UUID, name: String, type: String = "", createdAt: Date, updatedAt: Date,
        observations: [ObsidianKnowledgeObservation] = [],
        relations: [ObsidianKnowledgeRelation] = [],
        anchors: [ObsidianKnowledgeAnchor] = [],
        extraFrontmatter: [String] = []
    ) {
        self.uid = uid
        self.name = name
        self.type = type
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.observations = observations
        self.relations = relations
        self.anchors = anchors
        self.extraFrontmatter = extraFrontmatter
    }
}

public enum ObsidianKnowledgeMarkdownError: LocalizedError, Sendable, Equatable {
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .malformed(let reason): "Invalid Nucleic knowledge note: \(reason)"
        }
    }
}

/// The deliberately narrow Markdown dialect used by the knowledge sync. It does not interpret
/// general Markdown or general wikilinks: only bullets in the named sections are data.
public enum ObsidianKnowledgeMarkdown {
    private enum Section { case none, observations, relations, incoming, anchors }

    private nonisolated(unsafe) static let internetDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private nonisolated(unsafe) static let fractionalDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Frontmatter keys Nucleic owns. Every other key in a note's frontmatter belongs to the user
    /// or to another plugin and is round-tripped untouched.
    static let ownedFrontmatterKeys: Set<String> = [
        "nucleic_uid", "nucleic_name", "type", "created", "updated",
    ]

    /// Graph observations may contain newlines, while the note grammar intentionally does not.
    /// `⏎` is display-lossy only: the stable observation id prevents an unchanged rendered line
    /// from being written back over its original graph text. Control characters are neutralized
    /// for the same reason: a raw `\u{1}` in a heading or a relation bullet renders a line the
    /// parser can never match again, which would strand the note — and with it, the vault's whole
    /// base snapshot.
    public static func flatten(_ text: String) -> String {
        let unwrapped = text
            .replacingOccurrences(of: "\r\n", with: " ⏎ ")
            .replacingOccurrences(of: "\r", with: " ⏎ ")
            .replacingOccurrences(of: "\n", with: " ⏎ ")
        guard unwrapped.unicodeScalars.contains(where: isDisallowedScalar) else { return unwrapped }
        var scalars = String.UnicodeScalarView()
        for scalar in unwrapped.unicodeScalars {
            scalars.append(isDisallowedScalar(scalar) ? " " : scalar)
        }
        return String(scalars)
    }

    /// The single-line form of a relation type. A bullet cannot carry leading or trailing
    /// whitespace — `parseRelation` refuses one — so the flattened type is trimmed as well;
    /// otherwise a type containing a newline would render a bullet that parses back to nothing
    /// and the edge would look deleted.
    public static func relationType(_ type: String) -> String {
        flatten(type).trimmingCharacters(in: .whitespaces)
    }

    /// C0/C1 controls plus the Unicode line and paragraph separators. `CharacterSet
    /// .controlCharacters` is deliberately not used: it also matches format characters such as the
    /// zero-width joiner, and stripping those would mangle ordinary emoji in observation text.
    private static func isDisallowedScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F, 0x80...0x9F, 0x2028, 0x2029: true
        default: false
        }
    }

    public static func render(
        _ note: ObsidianKnowledgeNote,
        incoming: [ObsidianKnowledgeRelation] = []
    ) -> String {
        var lines = [
            "---",
            "nucleic_uid: \(note.uid.uuidString.lowercased())",
            "nucleic_name: \(quoted(note.name))",
        ]
        if !note.type.isEmpty { lines.append("type: \(yamlScalar(note.type))") }
        lines += [
            "created: \(timestamp(note.createdAt))",
            "updated: \(timestamp(note.updatedAt))",
        ]
        // A preserved line that is itself a document delimiter would truncate the frontmatter it
        // is being written back into, so those are the one thing not round-tripped.
        lines += note.extraFrontmatter.filter { $0 != "---" && $0 != "..." }
        lines += [
            "---",
            "# \(heading(note.name))",
            "",
            "## Observations",
        ]
        for observation in note.observations {
            var line = "- \(escapeMarker(flatten(observation.text)))"
            if let id = observation.id { line += " <!--o:\(id)-->" }
            lines.append(line)
        }
        lines += ["", "## Relations"]
        for relation in note.relations {
            lines.append("- \(relationType(relation.type)) -> [[\(relation.targetFile)]]")
        }
        lines += ["", "### Incoming (read-only)"]
        for relation in incoming {
            lines.append("- \(relationType(relation.type)) <- [[\(relation.targetFile)]]")
        }
        lines += ["", "## Anchors"]
        for anchor in note.anchors {
            lines.append(
                "- `\(escapeCode(flatten(anchor.path)))` — \(escapeCode(flatten(anchor.detail ?? "")))")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    public static func parse(_ markdown: String) throws -> ObsidianKnowledgeNote {
        let lines = markdown.components(separatedBy: "\n").map {
            $0.hasSuffix("\r") ? String($0.dropLast()) : $0
        }
        guard lines.first == "---",
              let closing = lines.dropFirst().firstIndex(of: "---")
        else { throw ObsidianKnowledgeMarkdownError.malformed("missing frontmatter delimiters") }

        var frontmatter: [String: String] = [:]
        var extraFrontmatter: [String] = []
        for line in lines[1..<closing] {
            // A top-level `key: value` line for a key Nucleic owns; a repeat of one is dropped
            // because the graph, not the note, is the source of truth for those fields.
            if !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":"),
               case let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces),
               ownedFrontmatterKeys.contains(key)
            {
                if frontmatter[key] == nil {
                    frontmatter[key] = String(line[line.index(after: colon)...])
                        .trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            // Everything else — another plugin's keys, their indented continuation lines,
            // comments, blank lines — is kept verbatim. Refusing it would be far worse than
            // ignoring it: an unparseable note freezes the sync's base snapshot for the *whole*
            // vault and can be mistaken for a user deletion.
            extraFrontmatter.append(line)
        }

        guard let uidText = frontmatter["nucleic_uid"], let uid = UUID(uuidString: uidText),
              let rawName = frontmatter["nucleic_name"], let name = unquote(rawName),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let createdText = frontmatter["created"], let createdAt = date(createdText),
              let updatedText = frontmatter["updated"], let updatedAt = date(updatedText)
        else { throw ObsidianKnowledgeMarkdownError.malformed("missing or invalid identity fields") }
        let type: String
        if let rawType = frontmatter["type"] {
            guard let decoded = unquote(rawType) else {
                throw ObsidianKnowledgeMarkdownError.malformed("invalid type")
            }
            type = decoded
        } else {
            type = ""
        }
        let body = Array(lines.dropFirst(closing + 1))
        guard body.first == "# \(heading(name))",
              let observationsHeading = body.firstIndex(of: "## Observations"),
              let relationsHeading = body.firstIndex(of: "## Relations"),
              let incomingHeading = body.firstIndex(of: "### Incoming (read-only)"),
              let anchorsHeading = body.firstIndex(of: "## Anchors"),
              observationsHeading < relationsHeading,
              relationsHeading < incomingHeading,
              incomingHeading < anchorsHeading
        else { throw ObsidianKnowledgeMarkdownError.malformed("missing or reordered data sections") }

        var section = Section.none
        var observations: [ObsidianKnowledgeObservation] = []
        var relations: [ObsidianKnowledgeRelation] = []
        var anchors: [ObsidianKnowledgeAnchor] = []
        for line in lines.dropFirst(closing + 1) {
            switch line {
            case "## Observations": section = .observations; continue
            case "## Relations": section = .relations; continue
            case "### Incoming (read-only)": section = .incoming; continue
            case "## Anchors": section = .anchors; continue
            default:
                if line.hasPrefix("## ") { section = .none; continue }
            }
            switch section {
            case .observations:
                guard line.hasPrefix("- ") else { continue }
                let body = String(line.dropFirst(2))
                if let match = body.range(
                    of: #" <!--o:([0-9]+)-->$"#, options: .regularExpression)
                {
                    let marker = String(body[match])
                    let digits = marker.dropFirst(" <!--o:".count).dropLast("-->".count)
                    guard let id = Int64(digits) else {
                        throw ObsidianKnowledgeMarkdownError.malformed("invalid observation id")
                    }
                    observations.append(ObsidianKnowledgeObservation(
                        id: id, text: unescapeMarker(String(body[..<match.lowerBound]))))
                } else {
                    observations.append(ObsidianKnowledgeObservation(
                        id: nil, text: unescapeMarker(body)))
                }
            case .relations:
                guard let parsed = parseRelation(line) else { continue }
                relations.append(parsed)
            case .anchors:
                guard let parsed = parseAnchor(line) else { continue }
                anchors.append(parsed)
            case .none, .incoming:
                continue
            }
        }
        return ObsidianKnowledgeNote(
            uid: uid, name: name, type: type, createdAt: createdAt, updatedAt: updatedAt,
            observations: observations, relations: relations, anchors: anchors,
            extraFrontmatter: extraFrontmatter)
    }

    /// Whether a note survives its own grammar. The sync verifies this before writing so an
    /// entity whose name or relation type cannot be represented is reported once, rather than
    /// written as a note that never parses again.
    public static func roundTrips(_ note: ObsidianKnowledgeNote, rendered: String) -> Bool {
        guard let parsed = try? parse(rendered) else { return false }
        let expectedRelations = note.relations.map {
            ObsidianKnowledgeRelation(type: relationType($0.type), targetFile: $0.targetFile)
        }
        let expectedAnchors = note.anchors.map { anchor -> ObsidianKnowledgeAnchor in
            let detail = flatten(anchor.detail ?? "")
            return ObsidianKnowledgeAnchor(
                path: flatten(anchor.path), detail: detail.isEmpty ? nil : detail)
        }
        return parsed.uid == note.uid && parsed.name == note.name && parsed.type == note.type
            && parsed.observations.map(\.id) == note.observations.map(\.id)
            && parsed.observations.map(\.text) == note.observations.map { flatten($0.text) }
            && parsed.relations == expectedRelations
            && parsed.anchors == expectedAnchors
    }

    /// Stable filename allocation. Existing snapshot assignments are retained; a new collision
    /// receives a suffix derived from the exact entity name, not from enumeration order.
    public static func filenames(
        for names: [String], preserving preferred: [String: String] = [:]
    ) -> [String: String] {
        let ordered = Array(Set(names)).sorted { nameKey($0) < nameKey($1) }
        var result: [String: String] = [:]
        var occupied: Set<String> = []
        for name in ordered {
            guard let candidate = preferred[name], !candidate.isEmpty,
                  !occupied.contains(nameKey(candidate))
            else { continue }
            result[name] = candidate
            occupied.insert(nameKey(candidate))
        }
        let pending = ordered.filter { result[$0] == nil }
        let groups = Dictionary(grouping: pending, by: { nameKey(sanitize($0)) })
        for name in pending {
            let base = sanitize(name)
            var candidate = base
            if (groups[nameKey(base)]?.count ?? 0) > 1 || occupied.contains(nameKey(candidate)) {
                candidate = "\(base)-\(shortHash(name))"
            }
            var discriminator = 2
            while occupied.contains(nameKey(candidate)) {
                candidate = "\(base)-\(shortHash(name))-\(discriminator)"
                discriminator += 1
            }
            result[name] = candidate
            occupied.insert(nameKey(candidate))
        }
        return result
    }

    /// Ceiling for a sanitized filename stem, in UTF-8 *bytes* — the unit `NAME_MAX` counts (255 on
    /// APFS and ext4). The headroom below that limit is deliberate: `filenames(for:)` may append a
    /// collision suffix of `-<8 hex>-<n>` and the caller adds `.md`, and a stem that only just fit
    /// would push the finished name back over. Without a cap, one over-long entity name made every
    /// vault write fail with `ENAMETOOLONG`, permanently.
    static let maximumFilenameBytes = 200

    public static func sanitize(_ name: String) -> String {
        let hostile = CharacterSet(charactersIn: "/\\:*?\"<>|#^[]")
            .union(.controlCharacters)
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            scalars.append(hostile.contains(scalar) ? "-" : scalar)
        }
        var value = String(scalars)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if value.utf8.count > maximumFilenameBytes {
            // Measured per character so a multi-byte scalar is never cut in half — a truncated
            // name still has to be valid UTF-8, and half a scalar is not.
            var truncated = ""
            var bytes = 0
            for character in value {
                let width = String(character).utf8.count
                if bytes + width > maximumFilenameBytes { break }
                truncated.append(character)
                bytes += width
            }
            // Cutting can expose a trailing space or dot, which is malformed on macOS and Windows
            // alike. Two long names that now share a stem are still separated downstream: the
            // collision suffix hashes the full, untruncated name.
            value = truncated.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        }
        if value.isEmpty || value == "." || value == ".." { value = "Entity" }
        return value
    }

    public static func renderIndex(_ entries: [(name: String, filename: String, type: String)]) -> String {
        var lines = [
            "---", "nucleic_generated: true", "---", "# Nucleic Knowledge Graph", "",
            "> Auto-generated by Nucleic. Manual edits are overwritten.", "",
        ]
        let groups = Dictionary(grouping: entries, by: { $0.type })
        for type in groups.keys.sorted(by: { ($0.isEmpty ? "~" : $0) < ($1.isEmpty ? "~" : $1) }) {
            lines.append("## \(type.isEmpty ? "Untyped" : type)")
            for entry in (groups[type] ?? []).sorted(by: { nameKey($0.name) < nameKey($1.name) }) {
                lines.append("- [[\(entry.filename)|\(entry.name)]]")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func parseRelation(_ line: String) -> ObsidianKnowledgeRelation? {
        // Search backwards: a relation type is allowed to contain the separator itself (`a -> [[b`
        // is a legal graph relation type), and the *last* separator is always the real one because
        // `sanitize` strips `[` and `]` from every filename.
        guard line.hasPrefix("- "), line.hasSuffix("]]"),
              let arrow = line.range(of: " -> [[", options: .backwards)
        else { return nil }
        let type = String(line[line.index(line.startIndex, offsetBy: 2)..<arrow.lowerBound])
        let targetStart = arrow.upperBound
        let targetEnd = line.index(line.endIndex, offsetBy: -2)
        let target = String(line[targetStart..<targetEnd])
        guard !type.isEmpty, !target.isEmpty, type == type.trimmingCharacters(in: .whitespaces)
        else { return nil }
        return ObsidianKnowledgeRelation(type: type, targetFile: target)
    }

    private static func parseAnchor(_ line: String) -> ObsidianKnowledgeAnchor? {
        // The path ends at the first *unescaped* backtick, not at the first occurrence of the
        // whole delimiter: a path or a detail may legitimately contain "` — ", and searching for
        // that substring from either end mis-splits one of those two cases.
        guard line.hasPrefix("- `") else { return nil }
        let start = line.index(line.startIndex, offsetBy: 3)
        var index = start
        var escaped = false
        while index < line.endIndex {
            let character = line[index]
            if escaped { escaped = false } else if character == "\\" {
                escaped = true
            } else if character == "`" { break }
            index = line.index(after: index)
        }
        guard index < line.endIndex else { return nil }
        let afterTick = line.index(after: index)
        guard line[afterTick...].hasPrefix(" — ") else { return nil }
        let path = unescapeCode(String(line[start..<index]))
        guard !path.isEmpty else { return nil }
        let detail = unescapeCode(String(line[line.index(afterTick, offsetBy: 3)...]))
        return ObsidianKnowledgeAnchor(path: path, detail: detail.isEmpty ? nil : detail)
    }

    /// The H1 mirrors the name for readability only; `nucleic_name` carries the exact value. It is
    /// flattened and trimmed so a name containing a newline cannot render a multi-line heading the
    /// parser would never match again.
    private static func heading(_ name: String) -> String {
        flatten(name).trimmingCharacters(in: .whitespaces)
    }

    /// Escapes an observation-id marker appearing inside observation *text*, so text that ends in
    /// `<!--o:123-->` is not mistaken for a real id (which would drop that suffix on import).
    /// Two steps, applied in this order and undone in the reverse order, keep it reversible.
    private static func escapeMarker(_ text: String) -> String {
        text
            .replacingOccurrences(of: "<!--o\\", with: "<!--o\\\\")
            .replacingOccurrences(of: "<!--o:", with: "<!--o\\:")
    }

    private static func unescapeMarker(_ text: String) -> String {
        text
            .replacingOccurrences(of: "<!--o\\:", with: "<!--o:")
            .replacingOccurrences(of: "<!--o\\\\", with: "<!--o\\")
    }

    private static func escapeCode(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "`", with: "\\`")
    }

    private static func unescapeCode(_ value: String) -> String {
        var out = ""
        var escaped = false
        for character in value {
            if escaped {
                // Unknown escapes pass through untouched so a Windows path keeps its backslashes.
                if character != "\\", character != "`" { out.append("\\") }
                out.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                out.append(character)
            }
        }
        if escaped { out.append("\\") }
        return out
    }

    private static func quoted(_ value: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let rendered = String(data: data, encoding: .utf8)
        else { return "\"\"" }
        return rendered
    }

    private static func yamlScalar(_ value: String) -> String {
        let unsafe = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: #":#[]{}&*!|>'\"%@`"#))
        return value.unicodeScalars.contains(where: unsafe.contains) ? quoted(value) : value
    }

    private static func unquote(_ value: String) -> String? {
        if value.hasPrefix("\"") {
            guard value.hasSuffix("\""), let data = value.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(String.self, from: data)
        }
        return value
    }

    private static func timestamp(_ date: Date) -> String {
        internetDateFormatter.string(from: date)
    }

    private static func date(_ value: String) -> Date? {
        fractionalDateFormatter.date(from: value) ?? internetDateFormatter.date(from: value)
    }

    private static func nameKey(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.folding(
            options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func shortHash(_ value: String) -> String {
        String(ObsidianContentHash.etag(Data(value.utf8)).prefix(8))
    }
}
