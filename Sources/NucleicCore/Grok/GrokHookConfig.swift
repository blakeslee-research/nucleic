import Foundation

/// Per-turn Grok `PreToolUse` hook that translates Grok's camel-case hook envelope to the
/// existing Nucleic `/pre-tool-use` gate. Project hooks are enabled only for this child process;
/// the generated files are excluded from git and removed when the turn ends.
public struct GrokHookConfig: Sendable {
    public let configPath: URL
    public let scriptPath: URL
    private let createdGrokDirectory: Bool
    private let createdHooksDirectory: Bool

    public static func generate(
        inWorktree worktreePath: String, serverURL: String, token: String
    ) throws -> GrokHookConfig {
        let fm = FileManager.default
        let grokDirectory = URL(fileURLWithPath: worktreePath, isDirectory: true)
            .appendingPathComponent(".grok", isDirectory: true)
        let hooksDirectory = grokDirectory.appendingPathComponent("hooks", isDirectory: true)
        let createdGrokDirectory = !fm.fileExists(atPath: grokDirectory.path)
        let createdHooksDirectory = !fm.fileExists(atPath: hooksDirectory.path)
        try fm.createDirectory(at: hooksDirectory, withIntermediateDirectories: true)

        let suffix = UUID().uuidString.lowercased()
        let scriptPath = hooksDirectory.appendingPathComponent("nucleic-\(suffix).py")
        let configPath = hooksDirectory.appendingPathComponent("nucleic-\(suffix).json")
        try script(serverURL: serverURL, token: token).write(
            to: scriptPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath.path)
        try config(command: scriptPath.path).write(
            to: configPath, atomically: true, encoding: .utf8)
        addGitExclude(worktreePath: worktreePath, pattern: ".grok/hooks/nucleic-*")
        return GrokHookConfig(
            configPath: configPath, scriptPath: scriptPath,
            createdGrokDirectory: createdGrokDirectory,
            createdHooksDirectory: createdHooksDirectory)
    }

    public func cleanup() {
        let fm = FileManager.default
        try? fm.removeItem(at: configPath)
        try? fm.removeItem(at: scriptPath)
        let hooksDirectory = configPath.deletingLastPathComponent()
        let grokDirectory = hooksDirectory.deletingLastPathComponent()
        if createdHooksDirectory,
            (try? fm.contentsOfDirectory(atPath: hooksDirectory.path))?.isEmpty == true
        {
            try? fm.removeItem(at: hooksDirectory)
        }
        if createdGrokDirectory,
            (try? fm.contentsOfDirectory(atPath: grokDirectory.path))?.isEmpty == true
        {
            try? fm.removeItem(at: grokDirectory)
        }
    }

    /// Grok project hooks are normally trust-gated. This opt-out is scoped to the spawned Grok
    /// process and is necessary because Nucleic creates and owns this ephemeral hook itself.
    public var environment: [String: String] {
        [
            "GROK_FOLDER_TRUST": "0",
            "NUCLEIC_GROK_HOOK_CONFIG": configPath.path,
        ]
    }

    static func config(command: String) -> String {
        JSONValue.object([
            "hooks": .object([
                "PreToolUse": .array([.object([
                    "matcher": .string(".*"),
                    "hooks": .array([.object([
                        "type": .string("command"),
                        "command": .string("python3 \(shellQuote(command))"),
                        "timeout": .number(86_400),
                    ])]),
                ])]),
            ]),
        ]).canonicalString()
    }

    static func script(serverURL: String, token: String) -> String {
        let url = literal(serverURL)
        let authorization = literal("Bearer \(token)")
        return """
        #!/usr/bin/env python3
        import json, sys, urllib.request

        URL = \(url)
        AUTHORIZATION = \(authorization)

        def deny(reason):
            print(json.dumps({"decision": "deny", "reason": reason}))
            sys.exit(0)

        try:
            event = json.load(sys.stdin)
            if event.get("toolInputTruncated") or event.get("tool_input_truncated"):
                deny("Grok truncated the tool input before approval; refusing to run it")
            payload = json.dumps({
                "tool_name": event.get("toolName") or event.get("tool_name") or "unknown",
                "tool_input": event.get("toolInput") or event.get("tool_input") or {},
                "tool_use_id": event.get("toolUseId") or event.get("tool_use_id"),
                "cwd": event.get("cwd"),
            }).encode("utf-8")
            request = urllib.request.Request(URL, data=payload, method="POST")
            request.add_header("Content-Type", "application/json")
            request.add_header("Authorization", AUTHORIZATION)
            with urllib.request.urlopen(request) as response:
                reply = json.loads(response.read().decode("utf-8"))
            print(json.dumps(reply))
        except Exception as error:
            deny("Nucleic approval bridge unavailable: %s" % error)
        """
    }

    static func literal(_ value: String) -> String {
        let encoded = (try? JSONValue.array([.string(value)]).encodedData())
            .map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
        return String(encoded.dropFirst().dropLast())
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func addGitExclude(worktreePath: String, pattern: String) {
        let fm = FileManager.default
        let dotGit = URL(fileURLWithPath: worktreePath).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return }

        let infoDirectory: URL
        if isDirectory.boolValue {
            infoDirectory = dotGit.appendingPathComponent("info", isDirectory: true)
        } else if let text = try? String(contentsOf: dotGit, encoding: .utf8),
            let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
        {
            let gitDirectory = line.dropFirst("gitdir:".count)
                .trimmingCharacters(in: .whitespaces)
            let common = gitDirectory.range(of: "/worktrees/").map {
                String(gitDirectory[..<$0.lowerBound])
            } ?? gitDirectory
            infoDirectory = URL(fileURLWithPath: common).appendingPathComponent("info")
        } else {
            return
        }

        try? fm.createDirectory(at: infoDirectory, withIntermediateDirectories: true)
        let exclude = infoDirectory.appendingPathComponent("exclude")
        let existing = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
        guard !existing.split(separator: "\n").contains(where: {
            $0.trimmingCharacters(in: .whitespaces) == pattern
        }) else { return }
        let updated = existing + (existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n")
            + pattern + "\n"
        try? updated.write(to: exclude, atomically: true, encoding: .utf8)
    }
}
