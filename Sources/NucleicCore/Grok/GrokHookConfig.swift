import Foundation

/// Generates the Grok Build **PreToolUse hook** that bridges the agent's gated tool calls back
/// to Nucleic's approval server (GROK_ADAPTER §3–4, Tier A). Grok's hooks are blocking and
/// JSON-in / JSON-out: at each tool-call lifecycle point the agent feeds the hook script an
/// event on **stdin** and reads a decision on **stdout**, and the hook can deny the call (even
/// under auto-approve) — that is the interactive-approval seam.
///
/// **Discovery is project-local `.grok/`** (GROK_ADAPTER §1, ✅ documented-stable): Grok reads
/// `.grok/hooks.json` + `.grok/hooks/pre_tool.sh` from the working directory. So we write into
/// the session's worktree `.grok/` — NOT via a CLI flag (an earlier `--hooks-config` guess made
/// `grok` exit 2 with "unexpected argument") and NOT via a relocating config-dir env (that would
/// move `grok` away from the user's real `~/.grok` login and break auth). The files are excluded
/// from the worktree's git (so they never show in the diff or get committed) and removed at
/// teardown; a pre-existing user `hooks.json` is backed up and restored.
///
/// The generated script is the adapter between Grok's hook contract and our HTTP server: it
/// reads the PreToolUse event, POSTs `{tool_name,input,tool_call_id}` to `POST /grok-hook` with
/// the per-session bearer token (where the request suspends on `ApprovalCoordinator` until a
/// human answers — the same Mac/iPhone UX as Claude), then prints Grok's allow/deny JSON.
///
/// **Inferred surface (GROK_ADAPTER §2, item 2 — re-pin against a real capture).** The stdin
/// event field names + the stdout decision shape are xAI's contract, not ours, and are confined
/// to `renderScript`. The script accepts several plausible field spellings and emits a
/// Claude-Code-compatible decision object (Grok mirrors that hook surface).
public struct GrokHookConfig: Sendable {
    /// `<worktree>/.grok`.
    public let grokDir: URL
    /// `<worktree>/.grok/hooks.json`.
    public let configPath: URL
    /// `<worktree>/.grok/hooks/pre_tool.sh` (the conventional name Grok auto-discovers).
    public let scriptPath: URL

    /// Cleanup bookkeeping: only remove what we created, and restore a user's prior hooks.json.
    private let createdGrokDir: Bool
    private let createdHooksDir: Bool
    private let priorConfig: Data?
    private let pythonScriptPath: URL

    /// Write the `.grok/` hook config into `worktreePath`, wired to reach `serverURL`
    /// (e.g. `http://127.0.0.1:<port>/grok-hook`) with `token`. Idempotent-safe: backs up and
    /// later restores any existing `.grok/hooks.json`.
    public static func generate(inWorktree worktreePath: String, serverURL: String, token: String)
        throws -> GrokHookConfig
    {
        let fm = FileManager.default
        let worktree = URL(fileURLWithPath: worktreePath, isDirectory: true)
        let grokDir = worktree.appendingPathComponent(".grok", isDirectory: true)
        let hooksDir = grokDir.appendingPathComponent("hooks", isDirectory: true)

        let createdGrokDir = !fm.fileExists(atPath: grokDir.path)
        let createdHooksDir = !fm.fileExists(atPath: hooksDir.path)
        try fm.createDirectory(at: hooksDir, withIntermediateDirectories: true)

        // The real logic lives in a Python script (present on macOS dev hosts via the Xcode CLT);
        // the conventional `pre_tool.sh` is a thin wrapper so both the hooks.json `command` and
        // any convention-based auto-discovery of `pre_tool.sh` reach the same code.
        let pyPath = hooksDir.appendingPathComponent("pre_tool.py")
        try renderScript(serverURL: serverURL, token: token).write(
            to: pyPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: pyPath.path)

        let shPath = hooksDir.appendingPathComponent("pre_tool.sh")
        try "#!/bin/sh\nexec python3 \(shellQuote(pyPath.path))\n".write(
            to: shPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: shPath.path)

        let configPath = grokDir.appendingPathComponent("hooks.json")
        let priorConfig = fm.contents(atPath: configPath.path)
        try renderConfig(command: shPath.path).write(to: configPath, atomically: true, encoding: .utf8)

        // Keep `.grok/` out of git: never in the session diff, never `git add -A`'d by the agent.
        addGitExclude(worktreePath: worktreePath, pattern: ".grok/")

        return GrokHookConfig(
            grokDir: grokDir, configPath: configPath, scriptPath: shPath,
            createdGrokDir: createdGrokDir, createdHooksDir: createdHooksDir,
            priorConfig: priorConfig, pythonScriptPath: pyPath)
    }

    /// Remove what we wrote and restore any user `hooks.json` we displaced. Best-effort.
    public func cleanup() {
        let fm = FileManager.default
        try? fm.removeItem(at: pythonScriptPath)
        try? fm.removeItem(at: scriptPath)
        if let priorConfig {
            try? priorConfig.write(to: configPath)
        } else {
            try? fm.removeItem(at: configPath)
        }
        // Remove dirs we created, only if now empty (don't disturb a user's own `.grok/`).
        let hooksDir = scriptPath.deletingLastPathComponent()
        if createdHooksDir, (try? fm.contentsOfDirectory(atPath: hooksDir.path))?.isEmpty == true {
            try? fm.removeItem(at: hooksDir)
        }
        if createdGrokDir, (try? fm.contentsOfDirectory(atPath: grokDir.path))?.isEmpty == true {
            try? fm.removeItem(at: grokDir)
        }
    }

    /// A diagnostic env var pointing at the generated `hooks.json` (consumed by the `fake-grok`
    /// test stub to find the bridge; real `grok` ignores `NUCLEIC_*`). Not how Grok discovers
    /// the hook — that's project-local `.grok/` — so it can never relocate Grok's config/auth.
    public var diagnosticEnv: [String: String] {
        ["NUCLEIC_GROK_HOOKS_CONFIG": configPath.path]
    }

    /// The `hooks.json` Grok loads — the Claude-Code-compatible PreToolUse shape (matcher `*`
    /// → run our command for every tool call), which Grok mirrors (GROK_ADAPTER §1).
    static func renderConfig(command: String) -> String {
        JSONValue.object([
            "hooks": .object([
                "PreToolUse": .array([
                    .object([
                        "matcher": .string("*"),
                        "hooks": .array([
                            .object([
                                "type": .string("command"),
                                "command": .string(command),
                            ])
                        ]),
                    ])
                ])
            ])
        ]).canonicalString()
    }

    /// The PreToolUse hook script. Python 3 (present on macOS hosts; v1 is host-only), no
    /// third-party deps — reads the event on stdin, calls our server, prints Grok's decision.
    /// Fails **closed** (deny) on any transport/parse error so a broken bridge never auto-allows.
    static func renderScript(serverURL: String, token: String) -> String {
        // The URL + token are injected as double-quoted literals (JSON string syntax == Python
        // str syntax for plain values), with safe quoting via `stringLiteral`.
        let urlLiteral = stringLiteral(serverURL)
        let tokenLiteral = stringLiteral("Bearer \(token)")
        return """
        #!/usr/bin/env python3
        # Nucleic-generated Grok Build PreToolUse hook (GROK_ADAPTER Tier A).
        # Bridges each gated tool call to Nucleic's approval server and prints Grok's decision.
        import json, sys, urllib.request

        SERVER_URL = \(urlLiteral)
        AUTH = \(tokenLiteral)

        def emit(decision, reason):
            # Claude-Code-compatible PreToolUse decision (Grok mirrors this surface). `allow`
            # proceeds; `deny` blocks the call and feeds `reason` back to the model.
            print(json.dumps({"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": decision,
                "permissionDecisionReason": reason,
            }}))
            # Exit 0: the decision rides in the JSON, not the exit code.
            sys.exit(0)

        def main():
            try:
                event = json.load(sys.stdin)
            except Exception:
                # Couldn't read the event — fail closed.
                emit("deny", "Nucleic approval bridge could not read the tool event.")
                return

            tool = event.get("tool") if isinstance(event.get("tool"), dict) else {}
            tool_name = event.get("tool_name") or tool.get("name") or event.get("name") or "unknown"
            tool_input = event.get("tool_input")
            if tool_input is None:
                tool_input = tool.get("input") if isinstance(tool, dict) else None
            if tool_input is None:
                tool_input = event.get("input") or {}
            tool_call_id = (event.get("tool_call_id") or event.get("tool_use_id")
                            or (tool.get("id") if isinstance(tool, dict) else None)
                            or event.get("id"))

            payload = json.dumps({
                "tool_name": tool_name,
                "input": tool_input,
                "tool_call_id": tool_call_id,
            }).encode("utf-8")
            req = urllib.request.Request(SERVER_URL, data=payload, method="POST")
            req.add_header("Content-Type", "application/json")
            req.add_header("Authorization", AUTH)
            try:
                # No timeout: a gated call legitimately suspends until a human answers, which
                # may be many minutes. Grok keeps the hook (and the tool call) blocked meanwhile.
                with urllib.request.urlopen(req) as resp:
                    reply = json.loads(resp.read().decode("utf-8"))
            except Exception as exc:
                emit("deny", "Nucleic approval bridge unreachable: %s" % exc)
                return

            if reply.get("behavior") == "allow":
                emit("allow", "Approved in Nucleic.")
            else:
                emit("deny", reply.get("message") or "Denied in Nucleic.")

        main()
        """
    }

    // MARK: - helpers

    /// A safe double-quoted string literal for `value` (JSON string syntax, which is also a
    /// valid Python `str` literal for plain values), robust to embedded quotes/backslashes.
    /// Built by encoding a one-element array and stripping the brackets, so it never depends on
    /// top-level JSON *fragment* encoding (which Foundation has historically rejected).
    static func stringLiteral(_ value: String) -> String {
        let encoded = (try? JSONValue.array([.string(value)]).encodedData())
            .map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
        return String(encoded.dropFirst().dropLast())
    }

    /// Single-quote a path for safe embedding in the `/bin/sh` wrapper.
    static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Append `pattern` to the worktree's git exclude so the generated `.grok/` never appears in
    /// the session diff or gets committed. Handles both a normal `.git` directory and a linked
    /// worktree (`.git` is a `gitdir: …` file). Best-effort — silently no-ops outside a repo.
    static func addGitExclude(worktreePath: String, pattern: String) {
        let fm = FileManager.default
        let dotGit = URL(fileURLWithPath: worktreePath).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) else { return }

        let infoDir: URL
        if isDir.boolValue {
            infoDir = dotGit.appendingPathComponent("info", isDirectory: true)
        } else if let content = try? String(contentsOf: dotGit, encoding: .utf8),
            let line = content.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
        {
            // Linked worktree: `.git` is `gitdir: <common>/worktrees/<name>`. Git reads the
            // *common* `info/exclude` (confirmed via `git rev-parse --git-path info/exclude`),
            // not the per-worktree gitdir's — so resolve back to the common dir.
            let gitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            let commonDir = gitDir.range(of: "/worktrees/").map { String(gitDir[..<$0.lowerBound]) }
                ?? gitDir
            infoDir = URL(fileURLWithPath: commonDir).appendingPathComponent("info", isDirectory: true)
        } else {
            return
        }

        try? fm.createDirectory(at: infoDir, withIntermediateDirectories: true)
        let exclude = infoDir.appendingPathComponent("exclude")
        let existing = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
        guard !existing.split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == pattern })
        else { return }
        let updated = existing.isEmpty || existing.hasSuffix("\n")
            ? existing + pattern + "\n"
            : existing + "\n" + pattern + "\n"
        try? updated.write(to: exclude, atomically: true, encoding: .utf8)
    }
}
