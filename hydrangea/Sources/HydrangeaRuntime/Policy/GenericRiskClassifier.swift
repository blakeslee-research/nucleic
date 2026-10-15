import Foundation
import HydrangeaProtocol

/// Heuristic risk classification computed from `toolName` + `input` (BACKEND_PROTOCOL §4) for the
/// tools every agent runtime shares: the file tools, the web tools, `Bash` (through
/// ``ShellLexer``), subagents, tool discovery and plan review. Drives UI emphasis; never decides
/// on its own in interactive mode.
///
/// The host's own tools are not known here. A host supplies their risks as a ``ToolRiskTable``
/// and composes the two in its `HydrangeaApprovalPolicy`; plugins ask that policy
/// (`host.approvalPolicy.risk(toolName:input:)`) and never call a classifier directly.
public enum GenericRiskClassifier {
    /// The MCP tool-discovery tool's canonical name (Claude's spelling of the capability).
    public static let toolSearchToolName = "ToolSearch"

    /// The risk of a tool this classifier recognizes, or nil for any other tool.
    public static func risk(toolName: String, input: JSONValue) -> Risk? {
        switch toolName {
        case "Read", "Glob", "Grep", "LS", "NotebookRead":
            return .readOnly
        case toolSearchToolName:
            // MCP tool *discovery*: reads the connected servers' tool metadata and returns it.
            // Nothing is invoked, so it never needs to prompt — the tool that actually calls a
            // discovered tool (grok's `use_tool`) is a different tool and stays unrecognized.
            return .readOnly
        case "Edit", "Write", "MultiEdit", "NotebookEdit", "TodoWrite":
            return .write
        case "WebFetch", "WebSearch":
            return .network
        case "Bash", "BashOutput":
            return classifyCommand(input["command"]?.stringValue ?? "")
        case "Task", "Agent", "KillShell":
            return .execute
        case ExitPlanMode.toolName, PlanReview.toolName, PlanReview.qualifiedToolName:
            // Presenting a plan changes nothing on disk — it's the agent asking to leave plan
            // mode and start coding. Read-only keeps the approval from reading as a risky action.
            return .readOnly
        default:
            return nil
        }
    }

    /// The risk of any tool: this classifier's verdict, then the host's `table`, then `.unknown`.
    /// The built-in rows are consulted first so a host table cannot relabel `Bash`.
    public static func classify(
        toolName: String, input: JSONValue, table: ToolRiskTable = ToolRiskTable()
    ) -> Risk {
        risk(toolName: toolName, input: input)
            ?? table.risk(toolName: toolName, input: input)
            ?? .unknown
    }

    /// The file path(s) an edit-class tool call targets, for conflict detection. Empty for
    /// non-editing tools. Edit/Write/MultiEdit use `file_path`; NotebookEdit uses `notebook_path`.
    public static func editedPaths(toolName: String, input: JSONValue) -> [String] {
        switch toolName {
        case "Edit", "Write", "MultiEdit":
            return [input["file_path"]?.stringValue].compactMap { $0 }
        case "NotebookEdit":
            return [input["notebook_path"]?.stringValue].compactMap { $0 }
        default:
            return []
        }
    }

    /// Every file path a tool call names, reading *or* writing — `editedPaths` plus the read-class
    /// tools (Read/Glob/Grep/LS/NotebookRead). Used by a host's wrong-project prompt guard, which has
    /// to see the first *read* into another project: by the time an edit-class call arrives it is
    /// already too late to halt "before any edits".
    ///
    /// Bash is absent by design — a command's paths come from a guard that actually parses the
    /// shell rather than guessing at an argument name.
    public static func referencedPaths(toolName: String, input: JSONValue) -> [String] {
        switch toolName {
        case "Read", "NotebookRead":
            return [input["file_path"]?.stringValue ?? input["notebook_path"]?.stringValue]
                .compactMap { $0 }
        case "Glob", "Grep", "LS":
            return [input["path"]?.stringValue].compactMap { $0 }
        default:
            return editedPaths(toolName: toolName, input: input)
        }
    }

    /// Program names that make a command destructive on their own, matched as *command words*
    /// rather than as substrings. Substring matching is what made `git add -A` read as a delete
    /// (`add ` contains `dd `) and `git commit -m "Perform cleanup"` too (`perform ` contains
    /// `rm `) — enough to mark most ordinary pipelines destructive, which is the fastest way to
    /// teach someone to ignore the badge.
    /// `sudo`/`doas` count on their own: running anything as root is worth the strongest badge,
    /// whatever it runs.
    private static let destructiveCommands: Set<String> = [
        "rm", "rmdir", "dd", "shutdown", "reboot", "truncate", "sudo", "doas",
    ]

    /// Program names that reach the network. Same command-word rule: `gh` must be the program,
    /// not the tail of `walkthrough`.
    private static let networkCommands: Set<String> = ["curl", "wget", "ssh", "scp", "gh"]

    /// Multi-token patterns matched against a segment's tokens in order — for the risky ops
    /// that only a *combination* names. Written lowercased, since tokens are folded before
    /// comparison.
    private static let destructivePhrases: [[String]] = [["chmod", "-r", "777"]]
    private static let networkPhrases: [[String]] = [
        ["npm", "publish"], ["npm", "install"], ["pip", "install"], ["pip3", "install"],
        ["brew", "install"],
    ]

    /// The programs that run *another* program named in their arguments, so the command word
    /// that matters isn't the segment's first token: `xargs rm -rf`, `find . -exec rm {} \;`,
    /// `sudo rm`. `then`/`do`/`else`/`{` introduce a loop or conditional body the same way.
    private static let commandRunners: Set<String> = [
        "xargs", "env", "nohup", "timeout", "nice", "command", "exec", "time", "sudo", "doas",
        "-exec", "-execdir", "then", "do", "else", "{",
    ]

    private static func classifyCommand(_ command: String) -> Risk {
        // A heredoc body is data, not commands — a commit message that says "drop the rm call"
        // must not read as a delete. Strip bodies before classifying anything.
        let (flattened, _) = ShellLexer.stripHeredocs(command)
        // The fork bomb is punctuation, with no tokens to match; it stays a literal.
        if flattened.contains(":(){") { return .destructive }
        var sawNetwork = false
        for segment in ShellLexer.splitSegments(flattened) {
            let tokens = ShellLexer.tokenize(segment).map { $0.lowercased() }
            guard !tokens.isEmpty else { continue }
            let words = commandWords(in: tokens)
            if isDestructive(tokens: tokens, words: words) {
                // Destructive outranks network, and any segment can carry it — so report it
                // immediately, while a network hit only wins if nothing worse turns up later.
                return .destructive
            }
            if !sawNetwork { sawNetwork = isNetwork(tokens: tokens, words: words) }
        }
        return sawNetwork ? .network : .execute
    }

    private static func isDestructive(tokens: [String], words: [String]) -> Bool {
        // `mkfs` matches by prefix because the filesystem-specific variants (`mkfs.ext4`,
        // `mkfs.apfs`) are the usual spelling.
        if words.contains(where: { destructiveCommands.contains($0) || $0.hasPrefix("mkfs") }) {
            return true
        }
        if destructivePhrases.contains(where: { contains(tokens, run: $0) }) { return true }
        // `find … -delete` deletes without ever naming `rm`.
        if words.contains("find"), tokens.contains("-delete") { return true }
        return isDestructiveGit(tokens: tokens, words: words)
    }

    private static func isNetwork(tokens: [String], words: [String]) -> Bool {
        if words.contains(where: networkCommands.contains) { return true }
        if networkPhrases.contains(where: { contains(tokens, run: $0) }) { return true }
        return words.contains("git") && tokens.contains(where: gitNetworkVerbs.contains)
    }

    private static let gitNetworkVerbs: Set<String> = ["push", "fetch", "pull", "clone"]

    /// Whether `tokens` contains `run` as a contiguous run — so `npm install` matches
    /// `npm install left-pad` but not `echo npm && install`.
    private static func contains(_ tokens: [String], run: [String]) -> Bool {
        guard !run.isEmpty, tokens.count >= run.count else { return false }
        for start in 0...(tokens.count - run.count) where Array(tokens[start..<start + run.count]) == run {
            return true
        }
        return false
    }

    /// The git invocations that discard or rewrite committed work, wherever their flags sit in
    /// the argv — `git push --force`, `git push origin main -f`, `git reset --hard`,
    /// `git clean -fd`. Flag position matters to git but not to how risky the command is.
    private static func isDestructiveGit(tokens: [String], words: [String]) -> Bool {
        guard words.contains("git") else { return false }
        let flags = tokens.filter { $0.hasPrefix("-") }
        func hasShort(_ c: Character) -> Bool {
            flags.contains { !$0.hasPrefix("--") && $0.dropFirst().contains(c) }
        }
        if tokens.contains("push") {
            return flags.contains("--force") || flags.contains("--force-with-lease") || hasShort("f")
        }
        if tokens.contains("reset") { return flags.contains("--hard") }
        if tokens.contains("clean") { return hasShort("f") && (hasShort("d") || hasShort("x")) }
        return false
    }

    /// The command words of a tokenized segment: the program it runs, plus the program any
    /// runner in it invokes (see ``commandRunners``). Leading `VAR=value` assignments and flags
    /// are skipped, so `FOO=1 xargs -0 rm -rf` yields `xargs` and `rm`.
    private static func commandWords(in tokens: [String]) -> [String] {
        var words: [String] = []
        var expectCommand = true
        for token in tokens {
            if expectCommand {
                // A runner's own options and their values (`xargs -0`, `timeout -k 5 30`) sit
                // between it and the program it runs, so keep looking rather than reading a
                // flag — or a duration — as the command. No program name starts with a digit.
                if ShellLexer.isEnvAssignment(token) || token.hasPrefix("-")
                    || token.first?.isNumber == true {
                    continue
                }
                let word = token.split(separator: "/").last.map(String.init) ?? token
                words.append(word)
                expectCommand = commandRunners.contains(word)
                continue
            }
            if commandRunners.contains(token) { expectCommand = true }
        }
        return words
    }

    /// `text` capped at `max` characters, ending in an ellipsis when cut.
    public static func truncated(_ s: String, _ max: Int = 80) -> String {
        s.count <= max ? s : String(s.prefix(max - 1)) + "…"
    }

    /// Human summary for the approval UI ("Run: rm -rf build/") of a tool this classifier
    /// recognizes, or nil — the host then titles its own tools and falls back to the tool name.
    public static func title(toolName: String, input: JSONValue) -> String? {
        switch toolName {
        case "Bash":
            if let command = input["command"]?.stringValue {
                // A recognized op reads as a friendly phrase ("Commit: …", "Push to
                // origin/main", "Delete build/ (recursive, forced)") rather than the raw
                // pipeline — the most salient `rm`/`git` op across the chain. Anything else
                // shows verbatim.
                if let summary = ShellCommandSummary.summary(for: command) {
                    return truncated(summary)
                }
                return "Run: \(truncated(command))"
            }
        case "Edit", "MultiEdit":
            if let path = input["file_path"]?.stringValue {
                return "Edit: \(truncated(path))"
            }
        case "Write":
            if let path = input["file_path"]?.stringValue {
                return "Write: \(truncated(path))"
            }
        case "NotebookEdit":
            if let path = input["notebook_path"]?.stringValue {
                return "Edit notebook: \(truncated(path))"
            }
        case "WebFetch":
            if let url = input["url"]?.stringValue {
                return "Fetch: \(truncated(url))"
            }
        case "WebSearch":
            if let query = input["query"]?.stringValue {
                return "Search: \(truncated(query))"
            }
        case toolSearchToolName:
            if let query = input["query"]?.stringValue {
                return "Find tools: \(truncated(query))"
            }
            return "Find tools"
        case ExitPlanMode.toolName, PlanReview.toolName, PlanReview.qualifiedToolName:
            return "Review plan"
        default:
            break
        }
        return nil
    }

    /// The full, **untruncated** content of what an approval grants, for the detail body of the
    /// approval UI, for a tool this classifier recognizes; nil otherwise, and nil when the
    /// recognized tool lacks its key argument (the host then falls back to ``fallbackDetail(_:)``).
    /// Unlike `title` (a one-line summary capped at 80 chars), this never truncates — the user
    /// must be able to see exactly what they are allowing before they allow it.
    public static func detail(toolName: String, input: JSONValue) -> String? {
        switch toolName {
        case "Bash":
            if let command = input["command"]?.stringValue { return command }
        case "Edit", "MultiEdit", "Write":
            if let path = input["file_path"]?.stringValue { return path }
        case "NotebookEdit":
            if let path = input["notebook_path"]?.stringValue { return path }
        case "WebFetch":
            if let url = input["url"]?.stringValue { return url }
        case "WebSearch", toolSearchToolName:
            if let query = input["query"]?.stringValue { return query }
        case ExitPlanMode.toolName, PlanReview.toolName, PlanReview.qualifiedToolName:
            // The plan body itself (Markdown source) rather than the escaped-JSON input, so the
            // approval reads the plan the same way the transcript renders it.
            if let plan = PlanReview.plan(from: input) { return plan.markdown }
        default:
            break
        }
        return nil
    }

    /// The detail of a tool nobody recognized: the pretty-printed input, so nothing about it is
    /// hidden, or empty for an empty object or null.
    public static func fallbackDetail(_ input: JSONValue) -> String {
        if case .object(let o) = input, o.isEmpty { return "" }
        if case .null = input { return "" }
        return input.prettyString()
    }
}
