import Foundation
import HydrangeaProtocol

/// Per-turn Grok `PreToolUse` hook that translates Grok's camel-case hook envelope to the
/// host's `/pre-tool-use` gate. Project hooks are enabled only for this child process;
/// the generated files are excluded from git and removed when the turn ends.
public struct GrokHookConfig: Sendable {
    /// The host's spellings: the generated files' prefix (`<filePrefix>-<uuid>.py`/`.json`, excluded
    /// from git as `.grok/hooks/<filePrefix>-*`), the environment key naming the generated config,
    /// and the gate's name in the denial the script prints when the bridge is unreachable.
    public struct Naming: Sendable, Equatable {
        public let filePrefix: String
        public let configEnvironmentKey: String
        public let bridgeName: String

        public init(filePrefix: String, configEnvironmentKey: String, bridgeName: String) {
            self.filePrefix = filePrefix
            self.configEnvironmentKey = configEnvironmentKey
            self.bridgeName = bridgeName
        }
    }

    public let configPath: URL
    public let scriptPath: URL
    private let configEnvironmentKey: String
    private let createdGrokDirectory: Bool
    private let createdHooksDirectory: Bool

    public static func generate(
        inWorktree worktreePath: String, serverURL: String, token: String, naming: Naming
    ) throws -> GrokHookConfig {
        let fm = FileManager.default
        let grokDirectory = URL(fileURLWithPath: worktreePath, isDirectory: true)
            .appendingPathComponent(".grok", isDirectory: true)
        let hooksDirectory = grokDirectory.appendingPathComponent("hooks", isDirectory: true)
        let createdGrokDirectory = !fm.fileExists(atPath: grokDirectory.path)
        let createdHooksDirectory = !fm.fileExists(atPath: hooksDirectory.path)
        try fm.createDirectory(at: hooksDirectory, withIntermediateDirectories: true)

        let suffix = UUID().uuidString.lowercased()
        let scriptPath = hooksDirectory.appendingPathComponent("\(naming.filePrefix)-\(suffix).py")
        let configPath = hooksDirectory.appendingPathComponent("\(naming.filePrefix)-\(suffix).json")
        try script(serverURL: serverURL, token: token, bridgeName: naming.bridgeName).write(
            to: scriptPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath.path)
        try config(command: scriptPath.path).write(
            to: configPath, atomically: true, encoding: .utf8)
        GrokWorktreeExclude.add(
            worktreePath: worktreePath, pattern: ".grok/hooks/\(naming.filePrefix)-*")
        return GrokHookConfig(
            configPath: configPath, scriptPath: scriptPath,
            configEnvironmentKey: naming.configEnvironmentKey,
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
    /// process and is necessary because the host creates and owns this ephemeral hook itself.
    public var environment: [String: String] {
        [
            "GROK_FOLDER_TRUST": "0",
            configEnvironmentKey: configPath.path,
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

    static func script(serverURL: String, token: String, bridgeName: String) -> String {
        let url = literal(serverURL)
        let authorization = literal("Bearer \(token)")
        let unavailable = literal("\(bridgeName) approval bridge unavailable: %s")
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
            deny(\(unavailable) % error)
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

}
