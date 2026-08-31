import Foundation

/// Heuristic risk classification computed from `toolName` + `input`
/// (BACKEND_PROTOCOL §4). Drives UI emphasis; never decides on its own in
/// interactive mode.
public enum RiskClassifier {
    public static func classify(toolName: String, input: JSONValue) -> Risk {
        switch toolName {
        case "Read", "Glob", "Grep", "LS", "NotebookRead":
            return .readOnly
        case ToolSearchOutput.toolName:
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
        case MCPApprovalServer.obsidianStatusToolName,
             MCPApprovalServer.qualifiedObsidianStatusToolName,
             MCPApprovalServer.obsidianListToolName,
             MCPApprovalServer.qualifiedObsidianListToolName,
             MCPApprovalServer.obsidianReadToolName,
             MCPApprovalServer.qualifiedObsidianReadToolName,
             MCPApprovalServer.obsidianSearchToolName,
             MCPApprovalServer.qualifiedObsidianSearchToolName,
             MCPApprovalServer.obsidianGraphToolName,
             MCPApprovalServer.qualifiedObsidianGraphToolName,
             MCPApprovalServer.obsidianWatchToolName,
             MCPApprovalServer.qualifiedObsidianWatchToolName:
            return .readOnly
        case MCPApprovalServer.obsidianWriteToolName,
             MCPApprovalServer.qualifiedObsidianWriteToolName,
             MCPApprovalServer.obsidianPatchToolName,
             MCPApprovalServer.qualifiedObsidianPatchToolName,
             MCPApprovalServer.obsidianMoveToolName,
             MCPApprovalServer.qualifiedObsidianMoveToolName:
            return .write
        case MCPApprovalServer.obsidianDeleteToolName,
             MCPApprovalServer.qualifiedObsidianDeleteToolName:
            return input["permanent"]?.boolValue == true ? .destructive : .write
        case MCPApprovalServer.obsidianOpenToolName,
             MCPApprovalServer.qualifiedObsidianOpenToolName,
             MCPApprovalServer.obsidianCommandToolName,
             MCPApprovalServer.qualifiedObsidianCommandToolName,
             MCPApprovalServer.obsidianPluginsToolName,
             MCPApprovalServer.qualifiedObsidianPluginsToolName:
            return .execute
        default:
            return .unknown
        }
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
    /// tools (Read/Glob/Grep/LS/NotebookRead). Used by the misrouted-prompt guard
    /// (`ProjectMisrouteScope`), which has to see the first *read* into another project: by the
    /// time an edit-class call arrives it is already too late to halt "before any edits".
    ///
    /// Bash is absent by design — a command's paths come from `WorktreeMutationGuard`, which
    /// actually parses the shell rather than guessing at an argument name.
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

    /// Human summary for the approval UI ("Run: rm -rf build/").
    public static func title(toolName: String, input: JSONValue) -> String {
        func truncated(_ s: String, _ max: Int = 80) -> String {
            s.count <= max ? s : String(s.prefix(max - 1)) + "…"
        }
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
        case ToolSearchOutput.toolName:
            if let query = input["query"]?.stringValue {
                return "Find tools: \(truncated(query))"
            }
            return "Find tools"
        case ExitPlanMode.toolName, PlanReview.toolName, PlanReview.qualifiedToolName:
            return "Review plan"
        case MCPApprovalServer.obsidianStatusToolName,
             MCPApprovalServer.qualifiedObsidianStatusToolName:
            return "Check Obsidian status"
        case MCPApprovalServer.obsidianListToolName,
             MCPApprovalServer.qualifiedObsidianListToolName:
            return "List Obsidian \(input["kind"]?.stringValue ?? "notes")"
        case MCPApprovalServer.obsidianReadToolName,
             MCPApprovalServer.qualifiedObsidianReadToolName:
            return "Read Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianSearchToolName,
             MCPApprovalServer.qualifiedObsidianSearchToolName:
            return "Search Obsidian: \(truncated(input["query"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianGraphToolName,
             MCPApprovalServer.qualifiedObsidianGraphToolName:
            return "Inspect Obsidian \(input["kind"]?.stringValue ?? "graph")"
        case MCPApprovalServer.obsidianWatchToolName,
             MCPApprovalServer.qualifiedObsidianWatchToolName:
            return "\(input["action"]?.stringValue == "unsubscribe" ? "Stop" : "Start") Obsidian watch"
        case MCPApprovalServer.obsidianWriteToolName,
             MCPApprovalServer.qualifiedObsidianWriteToolName:
            return "Write Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianPatchToolName,
             MCPApprovalServer.qualifiedObsidianPatchToolName:
            return "Patch Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianMoveToolName,
             MCPApprovalServer.qualifiedObsidianMoveToolName:
            // The destination is the half that decides what this grant is worth — a move into
            // another folder is not the same approval as a move out of the vault's notes.
            let source = obsidianMoveSource(input)
            let destination = obsidianMoveDestination(input)
            return destination.isEmpty
                ? "Move Obsidian note \(truncated(source))"
                : "Move Obsidian note \(truncated(source, 34)) → \(truncated(destination, 34))"
        case MCPApprovalServer.obsidianDeleteToolName,
             MCPApprovalServer.qualifiedObsidianDeleteToolName:
            let verb = input["permanent"]?.boolValue == true ? "Permanently delete" : "Trash"
            return "\(verb) Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianOpenToolName,
             MCPApprovalServer.qualifiedObsidianOpenToolName:
            return "Open Obsidian note \(truncated(input["path"]?.stringValue ?? ""))"
        case MCPApprovalServer.obsidianCommandToolName,
             MCPApprovalServer.qualifiedObsidianCommandToolName:
            return input["action"]?.stringValue == "execute"
                ? "Run Obsidian command \(truncated(input["id"]?.stringValue ?? ""))"
                : "List Obsidian commands"
        case MCPApprovalServer.obsidianPluginsToolName,
             MCPApprovalServer.qualifiedObsidianPluginsToolName:
            // This is the highest-privilege Obsidian grant there is: a plugin Obsidian executes
            // outside the sandbox, or the restricted-mode switch that decides whether it may. The
            // verb alone told the user nothing, so the subject rides in the title too.
            let action = obsidianPluginsAction(input)
            let subject = [obsidianPluginsID(input), obsidianPluginsSetting(input)]
                .compactMap { $0 }.joined(separator: ".")
            return subject.isEmpty
                ? "Obsidian plugins: \(truncated(action))"
                : "Obsidian plugins: \(truncated(action, 24)) \(truncated(subject, 50))"
        default:
            break
        }
        return toolName
    }

    /// Obsidian move's source key. Read defensively: the argument has been spelled both `from` and
    /// `path`, and an approval card that silently rendered an empty path would be worse than
    /// useless — it would show the user a move with no visible subject.
    static func obsidianMoveSource(_ input: JSONValue) -> String {
        input["from"]?.stringValue ?? input["path"]?.stringValue ?? ""
    }

    static func obsidianMoveDestination(_ input: JSONValue) -> String {
        input["to"]?.stringValue ?? input["destination"]?.stringValue ?? ""
    }

    static func obsidianPluginsAction(_ input: JSONValue) -> String {
        input["action"]?.stringValue ?? input["op"]?.stringValue ?? "list"
    }

    static func obsidianPluginsID(_ input: JSONValue) -> String? {
        input["id"]?.stringValue ?? input["plugin"]?.stringValue
            ?? input["plugin_id"]?.stringValue
    }

    static func obsidianPluginsSetting(_ input: JSONValue) -> String? {
        input["setting"]?.stringValue ?? input["key"]?.stringValue
    }

    /// The value a `settingsSet` would write. `value` and `data` have both been used for it, and
    /// this is the one field that says what the plugin will actually be configured to do.
    static func obsidianPluginsValue(_ input: JSONValue) -> JSONValue? {
        if let value = input["value"], !value.isNull { return value }
        if let data = input["data"], !data.isNull { return data }
        return nil
    }

    /// The full, **untruncated** content of what an approval grants, for the detail
    /// body of the approval UI. Unlike `title` (a one-line summary capped at 80 chars
    /// for compact contexts), this never truncates — the user must be able to see
    /// exactly what they are allowing before they allow it. Falls back to the
    /// pretty-printed input so nothing about an unrecognized tool is hidden.
    public static func detail(toolName: String, input: JSONValue) -> String {
        func preview(_ text: String, max: Int = 500) -> String {
            text.count <= max ? text : String(text.prefix(max - 1)) + "…"
        }
        func pathAndPreview(pathKey: String = "path", value: String) -> String {
            let path = input[pathKey]?.stringValue ?? ""
            return value.isEmpty ? path : "\(path)\n\n\(preview(value))"
        }
        switch toolName {
        case "Bash":
            if let command = input["command"]?.stringValue { return command }
        case "Edit", "MultiEdit", "Write":
            if let path = input["file_path"]?.stringValue { return path }
        case "NotebookEdit":
            if let path = input["notebook_path"]?.stringValue { return path }
        case "WebFetch":
            if let url = input["url"]?.stringValue { return url }
        case "WebSearch", ToolSearchOutput.toolName:
            if let query = input["query"]?.stringValue { return query }
        case ExitPlanMode.toolName, PlanReview.toolName, PlanReview.qualifiedToolName:
            // The plan body itself (Markdown source) rather than the escaped-JSON input, so the
            // approval reads the plan the same way the transcript's `ExitPlanModeCard` renders it.
            if let plan = PlanReview.plan(from: input) { return plan.markdown }
        case MCPApprovalServer.obsidianStatusToolName,
             MCPApprovalServer.qualifiedObsidianStatusToolName:
            return input["vault_id"]?.stringValue ?? "All configured vaults"
        case MCPApprovalServer.obsidianListToolName,
             MCPApprovalServer.qualifiedObsidianListToolName:
            let kind = input["kind"]?.stringValue ?? "notes"
            return input["path"]?.stringValue.map { "\(kind) under \($0)" } ?? kind
        case MCPApprovalServer.obsidianReadToolName,
             MCPApprovalServer.qualifiedObsidianReadToolName:
            return input["path"]?.stringValue ?? ""
        case MCPApprovalServer.obsidianSearchToolName,
             MCPApprovalServer.qualifiedObsidianSearchToolName:
            return input["query"]?.stringValue ?? ""
        case MCPApprovalServer.obsidianGraphToolName,
             MCPApprovalServer.qualifiedObsidianGraphToolName:
            return [input["kind"]?.stringValue, input["path"]?.stringValue]
                .compactMap { $0 }.joined(separator: " — ")
        case MCPApprovalServer.obsidianWatchToolName,
             MCPApprovalServer.qualifiedObsidianWatchToolName:
            return [
                input["action"]?.stringValue ?? "subscribe",
                input["path_prefix"]?.stringValue,
                input["subscription_id"]?.stringValue,
            ].compactMap { $0 }.joined(separator: " — ")
        case MCPApprovalServer.obsidianWriteToolName,
             MCPApprovalServer.qualifiedObsidianWriteToolName:
            return pathAndPreview(value: input["content"]?.stringValue ?? "")
        case MCPApprovalServer.obsidianPatchToolName,
             MCPApprovalServer.qualifiedObsidianPatchToolName:
            return pathAndPreview(value: input["patch"]?.prettyString() ?? "")
        case MCPApprovalServer.obsidianMoveToolName,
             MCPApprovalServer.qualifiedObsidianMoveToolName:
            return "\(obsidianMoveSource(input)) → \(obsidianMoveDestination(input))"
        case MCPApprovalServer.obsidianDeleteToolName,
             MCPApprovalServer.qualifiedObsidianDeleteToolName:
            let path = input["path"]?.stringValue ?? ""
            return input["permanent"]?.boolValue == true ? "\(path) (permanent)" : "\(path) (trash)"
        case MCPApprovalServer.obsidianOpenToolName,
             MCPApprovalServer.qualifiedObsidianOpenToolName:
            return input["path"]?.stringValue ?? "Open vault"
        case MCPApprovalServer.obsidianCommandToolName,
             MCPApprovalServer.qualifiedObsidianCommandToolName:
            return [input["action"]?.stringValue ?? "list", input["id"]?.stringValue]
                .compactMap { $0 }.joined(separator: " — ")
        case MCPApprovalServer.obsidianPluginsToolName,
             MCPApprovalServer.qualifiedObsidianPluginsToolName:
            // Enabling a plugin, leaving restricted mode, or writing a plugin setting all hand
            // Obsidian code to run outside the sandbox. The user cannot weigh that against a bare
            // verb, so the card names the plugin, the setting, and the value being written.
            var lines = [obsidianPluginsAction(input)]
            if let id = obsidianPluginsID(input) { lines.append("Plugin: \(id)") }
            if let version = input["version"]?.stringValue { lines.append("Version: \(version)") }
            if let restricted = input["restricted"]?.boolValue {
                lines.append("Restricted mode: \(restricted ? "on" : "off")")
            }
            if let setting = obsidianPluginsSetting(input) { lines.append("Setting: \(setting)") }
            if let value = obsidianPluginsValue(input) {
                lines.append("Value: \(preview(value.stringValue ?? value.prettyString()))")
            }
            return lines.joined(separator: "\n")
        default:
            break
        }
        if case .object(let o) = input, o.isEmpty { return "" }
        if case .null = input { return "" }
        return input.prettyString()
    }
}
