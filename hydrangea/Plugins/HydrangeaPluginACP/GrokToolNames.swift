import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol

/// Grok's native tool names, mapped onto the host's (Claude-flavored) tool vocabulary.
///
/// Grok names the same operation two ways depending on where you meet it: the hook payload and
/// the streaming-json `toolName` field carry the native snake_case name (`read_file`,
/// `search_tool`), while grok's own Claude-compatibility layer carries the capitalized alias
/// (`Read`, `ToolSearch`). Both spellings map to one canonical name here so the shared
/// `RiskClassifier`, the approval UI, and the transcript's tool vocabulary see the same tool
/// whichever door it came through (ADAPTERS §5).
///
/// `canonical` returns nil for a name that isn't in the table, so callers can fall back to
/// whatever they already had — the raw name for the hook path, the ACP `kind` mapping for the
/// stream decoder — rather than inventing a name for a tool we don't know.
public enum GrokToolNames {

    /// The host's tool name for one of grok's, or nil when the name is unknown to us.
    public static func canonical(_ rawName: String) -> String? {
        switch rawName {
        case "run_terminal_command", "run_terminal_cmd", "Bash": "Bash"
        case "read_file", "Read": "Read"
        case "search_replace", "edit_file", "Edit", "MultiEdit": "Edit"
        case "write_file", "Write": "Write"
        case "grep", "Grep": "Grep"
        case "list_dir", "Glob", "LS": "LS"
        case "web_fetch", "WebFetch": "WebFetch"
        case "web_search", "WebSearch": "WebSearch"
        case "spawn_subagent", "Agent", "Task": "Agent"
        // MCP tool *discovery* — reads the connected servers' tool metadata and returns it.
        // `use_tool`, which actually invokes a discovered tool, is deliberately absent: it stays
        // unrecognized so it surfaces for approval.
        case "search_tool", "ToolSearch": ToolSearchOutput.toolName
        default: nil
        }
    }
}
