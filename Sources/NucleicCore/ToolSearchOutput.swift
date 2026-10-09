import Foundation
import HydrangeaProtocol

/// The MCP tool-discovery tool (`ToolSearch`, grok's `search_tool`) and the parse of its result.
///
/// The tool takes `{query, limit}` and answers with the tools its connected MCP servers expose:
///
/// ```json
/// {"results":[{"server":"linear","tool_name":"create_issue","description":"…",
///              "score":0.83,"input_schema":{…}}],
///  "total_hidden_tools":126,"status":"ready"}
/// ```
///
/// Unparsed, that renders in a transcript card as a wall of JSON whose bulk is `input_schema` —
/// the one part of the payload a reader never wants. This turns it into the two things they do:
/// a one-line headline ("3 tools · linear, slack") and a readable list of qualified tool names.
/// Discovery reads server metadata and touches nothing, so it is also classified `.readOnly` and
/// never raises an approval (`RiskClassifier`); the tool that *calls* a discovered tool
/// (grok's `use_tool`) stays unrecognized and keeps prompting.
public enum ToolSearchOutput {

    /// Nucleic's canonical name for the tool, matching Claude's spelling of the same capability.
    public static let toolName = "ToolSearch"

    /// One discovered tool. `input_schema` is deliberately dropped: it is most of the payload's
    /// bytes and none of its signal at a glance.
    public struct Entry: Sendable, Equatable {
        public let server: String?
        public let tool: String
        public let description: String?
        public let score: Double?

        public init(server: String?, tool: String, description: String?, score: Double?) {
            self.server = server
            self.tool = tool
            self.description = description
            self.score = score
        }

        /// How the model must name this tool when calling it — `server__tool`, the qualified
        /// form grok's `use_tool` takes.
        public var qualifiedName: String {
            guard let server, !server.isEmpty else { return tool }
            return tool.hasPrefix("\(server)__") ? tool : "\(server)__\(tool)"
        }
    }

    public struct Parsed: Sendable, Equatable {
        public let entries: [Entry]
        /// Tools that exist but weren't returned — the servers' catalogs are not fully listed.
        public let hiddenTools: Int?
        /// `ready` once every server has connected, `partial` while some are still connecting.
        public let status: String?

        public var isPartial: Bool { status == "partial" }

        /// The distinct servers the hits came from, in first-seen order.
        public var servers: [String] {
            var seen: Set<String> = []
            return entries.compactMap { entry in
                guard let server = entry.server, !server.isEmpty, seen.insert(server).inserted
                else { return nil }
                return server
            }
        }

        /// The card headline: "3 tools · linear, slack", or what went missing when there were
        /// none. A partial catalog says so — an empty result means something different when the
        /// servers haven't finished connecting.
        public var summary: String {
            var line: String
            if entries.isEmpty {
                line = isPartial ? "No tools yet" : "No matching tools"
            } else {
                line = "\(entries.count) tool\(entries.count == 1 ? "" : "s")"
                let servers = self.servers
                if !servers.isEmpty {
                    let named = servers.prefix(3).joined(separator: ", ")
                    let more = servers.count > 3 ? " +\(servers.count - 3)" : ""
                    line += " · \(named)\(more)"
                }
            }
            if isPartial { line += " (servers still connecting)" }
            return line
        }

        /// The revealed body: one line per hit, plus the catalog notes. Replaces the raw JSON,
        /// so `input_schema` blobs don't push the actual results off the card.
        public var displayText: String {
            var lines: [String] = entries.map { entry in
                guard let description = entry.description?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty
                else { return entry.qualifiedName }
                return "\(entry.qualifiedName) — \(Self.firstLine(description))"
            }
            if lines.isEmpty {
                lines.append(
                    isPartial
                        ? "No tools matched yet — some MCP servers are still connecting."
                        : "No MCP tools matched.")
            }
            if let hiddenTools, hiddenTools > 0 {
                lines.append("")
                lines.append("\(hiddenTools) more tool\(hiddenTools == 1 ? "" : "s") not shown.")
            }
            return lines.joined(separator: "\n")
        }

        /// The first line of a description, bounded — MCP descriptions run to paragraphs.
        private static func firstLine(_ text: String, limit: Int = 160) -> String {
            let first = text.split(separator: "\n", maxSplits: 1,
                                   omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
            return first.count <= limit ? first : String(first.prefix(limit - 1)) + "…"
        }
    }

    /// Parse a `ToolSearch` result — the structured object (grok's `rawOutput`), or the JSON text
    /// a tool result usually carries. Nil for anything that isn't this tool's payload, so callers
    /// fall through to the ordinary raw-text rendering rather than showing an empty card.
    public static func parse(_ value: JSONValue) -> Parsed? {
        guard let object = objectPayload(value) else { return nil }
        // `results` is the identifying key: without it this isn't a discovery payload, even if
        // some other tool happens to answer with a `status`.
        guard let results = object["results"]?.arrayValue else { return nil }
        let entries = results.compactMap { result -> Entry? in
            guard let tool = result["tool_name"]?.stringValue ?? result["name"]?.stringValue,
                !tool.isEmpty
            else { return nil }
            return Entry(
                server: result["server"]?.stringValue,
                tool: tool,
                description: result["description"]?.stringValue,
                score: result["score"]?.numberValue)
        }
        return Parsed(
            entries: entries,
            hiddenTools: object["total_hidden_tools"]?.intValue,
            status: object["status"]?.stringValue)
    }

    /// The payload as an object, whether it arrived structured, as a JSON string, or wrapped in
    /// an MCP `[{type:"text", text:"…"}]` content array.
    private static func objectPayload(_ value: JSONValue) -> JSONValue? {
        if value.objectValue != nil { return value }
        if let text = value.stringValue {
            // Bounded: a discovery result is small, and a megabyte of unrelated tool output
            // shouldn't pay for a full JSON parse just to be rejected.
            guard text.utf8.count <= maxParseBytes,
                let parsed = try? JSONValue(parsing: text), parsed.objectValue != nil
            else { return nil }
            return parsed
        }
        if let array = value.arrayValue {
            for element in array {
                let text = element["text"] ?? element["content"]?["text"]
                if let text, let parsed = objectPayload(text) { return parsed }
            }
        }
        return nil
    }

    private static let maxParseBytes = 1 << 20
}
