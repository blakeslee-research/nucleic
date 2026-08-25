import Foundation
import HydrangeaProtocol

// The pure half of how a tool call presents itself in the transcript: what it's called, the
// one-line gist of what it was asked to do, and how to read its result. No SwiftUI, so it builds
// into the host-testable `NucleicRemoteProjection` target alongside the projection itself — these
// are the parts with edge cases worth pinning down (wire names, unfamiliar input shapes, the
// sandbox tools' `{exit_code, stdout, stderr}` envelope arriving inside an MCP content array).

/// The `{exit_code, stdout, stderr}` envelope the sandbox execution tools return — `host_exec`,
/// `mac_vm_exec`, `linux_vm_exec`, and `linux_container` exec.
///
/// Without this the transcript renders the envelope through the generic one-line gist, which for
/// an object it doesn't recognise lists its *key names* — so a build that failed with a page of
/// compiler errors reads, in full, "exit_code, stderr, stdout". Unwrapping it lets the card show
/// what actually happened: whether the command succeeded, and its output as output.
struct SandboxExecResult: Equatable {
    let exitCode: Int
    let stdout: String
    let stderr: String

    var succeeded: Bool { exitCode == 0 }
    var isEmpty: Bool { stdout.isEmpty && stderr.isEmpty }

    /// Nil unless `result` really is the exec envelope — an object carrying `exit_code`, either
    /// directly or as JSON text inside the MCP content array the tool bridge wraps it in.
    init?(_ result: JSONValue) {
        guard let object = Self.envelope(result), let code = Self.exitCode(object["exit_code"])
        else { return nil }
        exitCode = code
        stdout = Self.text(object["stdout"])
        stderr = Self.text(object["stderr"])
    }

    private static func envelope(_ result: JSONValue) -> [String: JSONValue]? {
        if let object = result.objectValue, object["exit_code"] != nil { return object }
        // An MCP tool delivers the same envelope as a JSON *string* in a content array, so the
        // structured value above is a `[{type: "text", text: "{\"exit_code\": …}"}]` array.
        let text = result.resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("{"), let parsed = try? JSONValue(parsing: text),
              let object = parsed.objectValue, object["exit_code"] != nil else { return nil }
        return object
    }

    /// An exit code arrives as a number, but tolerate the string form some bridges emit rather
    /// than falling all the way back to the "exit_code, stderr, stdout" rendering over a quote.
    private static func exitCode(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        if let int = value.intValue { return int }
        if let string = value.stringValue { return Int(string) }
        return nil
    }

    private static func text(_ value: JSONValue?) -> String {
        (value?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// How an unfamiliar tool names itself in the transcript.
enum ToolDisplayName {
    private static let mcpPrefix = "mcp__"

    /// A readable label for a tool the display table doesn't know:
    /// `mcp__github__create_issue` → "Create issue". Native tool names (`Read`, `WebFetch`) and
    /// anything that isn't an MCP wire name pass through untouched — they already read fine, and
    /// re-casing them would only fight their own conventions.
    ///
    /// Transcript rows only. The approval gate keeps using the exact wire name
    /// (`SandboxToolDisplay.gateLabel`): there, the user is granting a specific tool permission and
    /// must see precisely which one.
    static func prettify(_ name: String) -> String {
        guard let bare = bareName(name) else { return name }
        let words = bare.split(separator: "_").map(String.init).filter { !$0.isEmpty }
        guard let first = words.first else { return name }
        // Sentence case, not title case: "Create issue", not "Create Issue" — the rows around it
        // are sentence case, and title-casing turns acronyms into "Vm".
        return ([first.prefix(1).uppercased() + first.dropFirst()] + words.dropFirst())
            .joined(separator: " ")
    }

    /// The tool half of an MCP wire name (`mcp__<server>__<tool>`), or nil for a native tool.
    static func bareName(_ name: String) -> String? {
        guard name.hasPrefix(mcpPrefix) else { return nil }
        let rest = name.dropFirst(mcpPrefix.count)
        guard let separator = rest.range(of: "__") else { return nil }
        let bare = String(rest[separator.upperBound...])
        return bare.isEmpty ? nil : bare
    }
}

/// The one-line gist of a tool's input for a collapsed transcript row.
enum ToolDetail {
    /// The fields that actually identify a call, most specific first. A tool nobody wrote a
    /// display rule for still tends to take one of these.
    private static let priorityKeys = [
        "command", "file_path", "path", "notebook_path", "source", "destination",
        "pattern", "query", "url", "task", "description", "prompt", "message", "text", "name",
    ]

    /// A gist of at most one line. Unlike `compactSummary` — which the projection bakes into
    /// `.raw` bodies and so must keep its exact shape — this falls back to `key: value` pairs
    /// rather than a bare list of key names, so an unrecognised input still says something about
    /// what the call was asked to do.
    static func gist(_ input: JSONValue) -> String {
        switch input {
        case .string(let string):
            return singleLine(string)
        case .object(let object):
            for key in priorityKeys {
                if let text = scalar(object[key]), !text.isEmpty { return singleLine(text) }
            }
            let pairs = object.keys.sorted().compactMap { key -> String? in
                guard let text = scalar(object[key]), !text.isEmpty else { return nil }
                return "\(key): \(singleLine(text, limit: 60))"
            }
            // Every field is a nested object or array: there's no honest one-liner to give, so
            // fall back to naming the fields — the row is one tap from the full input either way.
            return pairs.isEmpty ? object.keys.sorted().joined(separator: ", ")
                                 : pairs.prefix(3).joined(separator: " · ")
        default:
            return input.compactSummary
        }
    }

    /// A field's text if it's a scalar; nil for the nested objects and arrays that have no
    /// one-line form.
    private static func scalar(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let string): return string
        case .number(let number): return number == number.rounded() ? String(Int(number)) : String(number)
        case .bool(let bool): return String(bool)
        default: return nil
        }
    }

    /// Flattened to one line and clipped, so a pasted multi-line prompt can't stretch the row or
    /// smuggle a newline into a summary that's laid out as a single line.
    private static func singleLine(_ text: String, limit: Int = 160) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }
}
