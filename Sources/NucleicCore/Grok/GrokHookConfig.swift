import Foundation

/// Generates the Grok Build **PreToolUse hook** that bridges the agent's gated tool calls back
/// to Nucleic's approval server (GROK_ADAPTER §3–4, Tier A). Grok's hooks are blocking and
/// JSON-in / JSON-out: at each tool-call lifecycle point the agent feeds the hook script an
/// event on **stdin** and reads a decision on **stdout**, and the hook can deny the call (even
/// under auto-approve) — that is the interactive-approval seam.
///
/// The generated script is the adapter between Grok's hook contract and our HTTP server: it
/// reads the PreToolUse event, POSTs `{tool_name,input,tool_call_id}` to `POST /grok-hook` with
/// the per-session bearer token (where the request suspends on `ApprovalCoordinator` until a
/// human answers — the same Mac/iPhone UX as Claude), then prints Grok's allow/deny JSON.
///
/// **Inferred surface (GROK_ADAPTER §2, items 2 & 4 — re-pin against a real capture).** Two
/// pieces are xAI's contract, not ours, and are confined to this file so a spike finding is a
/// local edit: (a) how Grok finds the hook config — `hooksConfigEnv`/`hooksConfigArgs`; and
/// (b) the stdin event field names + the stdout decision shape — baked into `script`. The script
/// accepts several plausible field spellings and emits a Claude-Code-compatible decision object
/// (Grok mirrors that hook surface), so it is robust to the most likely shapes.
public struct GrokHookConfig: Sendable {
    /// Absolute path to the per-session config directory holding `hooks.json` + the script.
    public let directory: URL
    /// Absolute path to the generated PreToolUse hook script.
    public let scriptPath: URL
    /// Absolute path to the generated `hooks.json`.
    public let configPath: URL

    private init(directory: URL, scriptPath: URL, configPath: URL) {
        self.directory = directory
        self.scriptPath = scriptPath
        self.configPath = configPath
    }

    /// Write the hook script + `hooks.json` under `directory`, wired to reach `serverURL`
    /// (e.g. `http://127.0.0.1:<port>/grok-hook`) with `token`. `directory` is created if
    /// needed; the script is made executable.
    @discardableResult
    public static func generate(in directory: URL, serverURL: String, token: String) throws
        -> GrokHookConfig
    {
        let fm = FileManager.default
        let hooksDir = directory.appendingPathComponent("hooks", isDirectory: true)
        try fm.createDirectory(at: hooksDir, withIntermediateDirectories: true)

        let scriptPath = hooksDir.appendingPathComponent("pre_tool.py")
        let script = renderScript(serverURL: serverURL, token: token)
        try script.write(to: scriptPath, atomically: true, encoding: .utf8)
        // rwxr-x--- : the agent (and Grok) must execute it; no world access (it carries the token).
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: scriptPath.path)

        let configPath = directory.appendingPathComponent("hooks.json")
        let config = renderConfig(scriptPath: scriptPath.path)
        try config.write(to: configPath, atomically: true, encoding: .utf8)

        return GrokHookConfig(directory: directory, scriptPath: scriptPath, configPath: configPath)
    }

    /// Environment that points Grok at this hook config (inferred — GROK_ADAPTER §2). Set on the
    /// spawned `grok` process. We export several plausible keys so the right one takes effect
    /// regardless of which the CLI actually reads; extras are harmless.
    public var hooksConfigEnv: [String: String] {
        [
            "GROK_CONFIG_DIR": directory.path,
            "GROK_HOOKS_CONFIG": configPath.path,
        ]
    }

    /// CLI args that point Grok at this hook config (inferred — GROK_ADAPTER §2), appended after
    /// the core flags. Kept separate from `hooksConfigEnv` so the spike can settle which path
    /// Grok honors without touching the backend.
    public var hooksConfigArgs: [String] {
        ["--hooks-config", configPath.path]
    }

    /// The `hooks.json` Grok loads — the Claude-Code-compatible PreToolUse shape (matcher `*`
    /// → run our command for every tool call), which Grok mirrors (GROK_ADAPTER §1).
    static func renderConfig(scriptPath: String) -> String {
        JSONValue.object([
            "hooks": .object([
                "PreToolUse": .array([
                    .object([
                        "matcher": .string("*"),
                        "hooks": .array([
                            .object([
                                "type": .string("command"),
                                "command": .string(scriptPath),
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

    /// A safe double-quoted string literal for `value` (JSON string syntax, which is also a
    /// valid Python `str` literal for plain values), robust to embedded quotes/backslashes.
    /// Built by encoding a one-element array and stripping the brackets, so it never depends on
    /// top-level JSON *fragment* encoding (which Foundation has historically rejected).
    static func stringLiteral(_ value: String) -> String {
        let encoded = (try? JSONValue.array([.string(value)]).encodedData())
            .map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
        return String(encoded.dropFirst().dropLast())
    }
}
