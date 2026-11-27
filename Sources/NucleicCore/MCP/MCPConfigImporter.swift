import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// `${VAR}` / `${VAR:-default}` expansion, shared by the importer and the registry.
///
/// Expansion never happens at import time, for any source: the text the user reviews and trusts has
/// to be the text that is on disk, and an import is also the wrong moment to bake in an environment
/// that belongs to a particular run. Every source is substituted in `MCPServerRegistry.resolveDetailed`
/// instead, against that run's environment — for repo-supplied sources only after the entry has
/// passed the trust gate, for user-authored ones unconditionally.
enum MCPEnvExpansion {
    /// Returns the expanded string plus the names of any `${VAR}` references that had neither a
    /// value in `environment` nor a `:-default`.
    static func expand(
        _ input: String, environment: [String: String]
    ) -> (value: String, unresolved: [String]) {
        var result = ""
        var unresolved: [String] = []
        var cursor = input.startIndex
        while let start = input.range(of: "${", range: cursor..<input.endIndex)?.lowerBound {
            result += input[cursor..<start]
            guard let close = input[start...].firstIndex(of: "}") else {
                result += input[start...]
                return (result, unresolved)
            }
            let contentStart = input.index(start, offsetBy: 2)
            let expression = String(input[contentStart..<close])
            if let separator = expression.range(of: ":-") {
                let name = String(expression[..<separator.lowerBound])
                let fallback = String(expression[separator.upperBound...])
                result += environment[name].flatMap { $0.isEmpty ? nil : $0 } ?? fallback
            } else if let value = environment[expression] {
                result += value
            } else {
                // Leave the reference verbatim rather than silently substituting an empty string,
                // so the warning the caller emits points at something the user can still see.
                result += "${\(expression)}"
                unresolved.append(expression)
            }
            cursor = input.index(after: close)
        }
        result += input[cursor...]
        return (result, unresolved)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Canonical JSON rendering, used to content-hash a single MCP server definition.
///
/// The trust hash has to cover exactly the bytes that decide what gets executed and nothing else.
/// Hashing the whole file it came from is wrong for `~/.claude.json`, which the Claude CLI rewrites
/// on almost every run (last-used model, tips shown, per-project history) — the hash would re-arm the
/// review prompt constantly without the reviewed definition having changed. So both repo-supplied
/// sources hash their *own* entry, rendered canonically: object keys sorted, no whitespace, integral
/// numbers rendered without a fraction. Reformatting the file or editing a neighbouring server keeps
/// trust; changing this entry's command, args, env, url or headers breaks it.
enum MCPCanonicalJSON {
    static func text(_ value: JSONValue) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let bool):
            return bool ? "true" : "false"
        case .number(let number):
            if number == number.rounded(), abs(number) < 9_007_199_254_740_992 {
                return String(Int64(number))
            }
            return String(number)
        case .string(let string):
            return quoted(string)
        case .array(let array):
            return "[" + array.map(text).joined(separator: ",") + "]"
        case .object(let object):
            let pairs = object.keys.sorted().map { key in
                "\(quoted(key)):\(text(object[key] ?? .null))"
            }
            return "{" + pairs.joined(separator: ",") + "}"
        }
    }

    static func hash(_ value: JSONValue) -> String {
        MCPEnvExpansion.sha256Hex(Data(text(value).utf8))
    }

    private static func quoted(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

public struct MCPImportResult: Sendable, Equatable {
    public var configs: [MCPServerConfig]
    public var warnings: [String]

    public init(configs: [MCPServerConfig] = [], warnings: [String] = []) {
        self.configs = configs
        self.warnings = warnings
    }

    mutating func append(_ other: MCPImportResult) {
        configs.append(contentsOf: other.configs)
        warnings.append(contentsOf: other.warnings)
    }
}

public enum MCPConfigImporter: Sendable {
    public static func importClaudeUserConfig(
        json: Data,
        projectPath: String?,
        projectID: UUID? = nil,
        environment: [String: String] = defaultEnvironment()
    ) throws -> MCPImportResult {
        let document = try JSONDecoder().decode(JSONValue.self, from: json)
        guard let root = document.objectValue else {
            throw MCPConfigImporterError.invalidDocument("Claude configuration must be an object")
        }

        var result = parseEntries(
            root["mcpServers"]?.objectValue ?? [:],
            source: .claudeUser,
            projectID: nil,
            scopePath: nil,
            defaultCWD: nil)

        if let projectPath,
            let project = root["projects"]?.objectValue?[projectPath]?.objectValue,
            let entries = project["mcpServers"]?.objectValue
        {
            result.append(parseEntries(
                entries,
                source: .claudeProject,
                projectID: projectID,
                scopePath: projectPath,
                defaultCWD: projectPath))
        }
        _ = environment
        return result
    }

    /// Imports a repository's `.mcp.json`. Anyone who can land a commit can edit this file, so
    /// nothing here is trusted at import time: every entry comes back disabled, placed in the
    /// container rather than on the host, stamped with the canonical hash of its own definition, and
    /// with its `${VAR}` references left verbatim. `MCPServerRegistry.resolveDetailed` will only
    /// launch — and only then expand — an entry whose hash the user has explicitly trusted.
    ///
    /// `environment` is accepted for call-site symmetry with the other importers and is unused.
    public static func importMCPJSON(
        json: Data,
        worktree: String,
        projectID: UUID,
        environment: [String: String] = defaultEnvironment()
    ) throws -> MCPImportResult {
        let document = try JSONDecoder().decode(JSONValue.self, from: json)
        guard let root = document.objectValue else {
            throw MCPConfigImporterError.invalidDocument(".mcp.json must be an object")
        }
        let entries = root["mcpServers"]?.objectValue ?? [:]
        _ = environment
        return parseEntries(
            entries,
            source: .mcpJSON,
            projectID: projectID,
            scopePath: worktree,
            defaultCWD: worktree)
    }

    public static func importCodexConfig(
        toml: String,
        environment: [String: String] = defaultEnvironment()
    ) throws -> MCPImportResult {
        // Read leniently: `config.toml` is Codex's own file and holds plenty of TOML we do not
        // model, none of which should cost the user the MCP servers defined alongside it.
        let document = MCPTOMLReader.parseLenient(toml)
        let entries = document.values["mcp_servers"]?.objectValue ?? [:]
        var result = MCPImportResult()
        result.warnings = document.warnings.map { "~/.codex/config.toml: \($0)" }

        for name in entries.keys.sorted() {
            guard let entry = entries[name]?.objectValue else {
                result.warnings.append("Skipped Codex MCP server '\(name)': configuration is not a table.")
                continue
            }
            var enabled = entry["enabled"]?.boolValue ?? true
            let transport: MCPServerTransport
            if let rawURL = entry["url"]?.stringValue, let url = URL(string: rawURL) {
                var headers = envValues(entry["headers"]?.objectValue ?? [:])
                if let variable = entry["bearer_token_env_var"]?.stringValue {
                    if let token = environment[variable], !token.isEmpty {
                        headers["Authorization"] = .literal("Bearer \(token)")
                    } else {
                        headers["Authorization"] = .literal("Bearer ${\(variable)}")
                        enabled = false
                        result.warnings.append(
                            "Disabled Codex MCP server '\(name)': environment variable '\(variable)' is unset.")
                    }
                }
                transport = .http(url: url, headers: headers)
            } else if let command = entry["command"]?.stringValue {
                transport = .stdio(
                    command: command,
                    args: stringArray(entry["args"]),
                    env: envValues(entry["env"]?.objectValue ?? [:]))
            } else {
                result.warnings.append(
                    "Skipped Codex MCP server '\(name)': expected either command or url.")
                continue
            }

            let config = MCPServerConfig(
                id: "\(MCPServerSource.codex.rawValue):\(name)",
                name: name,
                source: .codex,
                transport: transport,
                placement: .host,
                approvalMode: .gated,
                enabled: enabled,
                cwd: entry["cwd"]?.stringValue)
            appendIfValid(config, label: "Codex", to: &result)
        }
        return result
    }

    /// The most bytes of a repository's `.mcp.json` Nucleic reads (round 6i, K-5); a larger file is not read.
    static let repositoryFileLimit = 1 << 20

    /// Reads a repository's tool-configuration file (`.mcp.json`) safely (round 6i, K-5): the folder is opened link-free
    /// from `/`, the file is opened without waiting for a writer, only a regular file of at most
    /// `repositoryFileLimit` bytes is read, and a final link at the name is followed only when the folder is NOT inside
    /// an agent-writable folder (an exempt folder keeps today's behaviour). Nil when there is nothing safe to read: the
    /// file is missing, a link, a pipe, a folder, too large or unreadable. Never blocks.
    public static func readRepositoryFile(_ url: URL) -> Data? {
        if case .data(let data) = readRepositoryFileResult(url) { return data }
        return nil
    }

    /// Round 6j (K2-5; j-mcp-note): what one read of a repository's `.mcp.json` came to: its bytes, or why there are none
    /// (the typed failure of the descriptor read: `.missing`, `.notPlain` (a link, or a worktree reached through one),
    /// `.notRegular`, `.tooLarge`, ...).
    enum RepositoryFileRead: Sendable, Equatable {
        case data(Data)
        case failure(HostFileFailure)
    }

    /// The same read as `readRepositoryFile`, with its failure kept. Never blocks.
    static func readRepositoryFileResult(_ url: URL) -> RepositoryFileRead {
        #if os(Windows)
        if let data = try? Data(contentsOf: url) { return .data(data) }
        return .failure(.missing)
        #else
        let folder = url.deletingLastPathComponent().path
        do {
            return .data(try SmallFileReads.readRegularFile(
                named: url.lastPathComponent, inFolder: folder, limit: repositoryFileLimit,
                finalLinkAllowed: !AgentWritableFolders.contains(folder)))
        } catch let failure as HostFileFailure {
            return .failure(failure)
        } catch {
            return .failure(.failed(EIO))
        }
        #endif
    }

    /// The default reader of `importAll` and of `MCPLaunchResolver`: a `.mcp.json` goes through `readRepositoryFile`;
    /// every other file (the user's own home files) keeps the plain read.
    public static func defaultFileReader(_ url: URL) -> Data? {
        if url.lastPathComponent == ".mcp.json" { return readRepositoryFile(url) }
        return try? Data(contentsOf: url)
    }

    /// The warning for a `.mcp.json` that `readRepositoryFile` refused (M63), or nil when there is nothing to say. Derived
    /// from the typed failure of the descriptor read (round 6j, K2-5), never from a second look at the path by
    /// `lstat` (which follows a link in a parent folder and saw a plain file the read had refused): `.notPlain` (a link at the
    /// name or above it), `.notRegular` (a pipe, a device, a folder) and `.tooLarge` say M63; `.missing` says nothing, and
    /// nor does a read that gave bytes or failed for a reason of the system (permission, I/O).
    static func repositoryFileNote(for read: RepositoryFileRead, folder: String) -> String? {
        switch read {
        case .data:
            return nil
        case .failure(let failure):
            switch failure {
            case .notPlain, .notRegular, .tooLarge:
                return HostWriteTexts.mcpFileNotPlain(folder: folder)
            case .missing, .exists, .cancelled, .failed:
                return nil
            }
        }
    }

    /// `repositoryFileNote(for:folder:)` of one read of `url` (the caller took no read of its own).
    static func repositoryFileNote(_ url: URL) -> String? {
        repositoryFileNote(for: readRepositoryFileResult(url), folder: url.deletingLastPathComponent().path)
    }

    public static func importAll(
        home: URL,
        projectPath: String?,
        worktree: String?,
        projectID: UUID?,
        fileReader: (URL) -> Data? = MCPConfigImporter.defaultFileReader,
        environment: [String: String] = defaultEnvironment()
    ) -> MCPImportResult {
        var result = MCPImportResult()
        let claudeURL = home.appendingPathComponent(".claude.json")
        if let data = fileReader(claudeURL) {
            do {
                result.append(try importClaudeUserConfig(
                    json: data,
                    projectPath: projectPath,
                    projectID: projectID,
                    environment: environment))
            } catch {
                result.warnings.append("Could not import \(claudeURL.path): \(error)")
            }
        }

        if let worktree, let projectID {
            let mcpURL = URL(fileURLWithPath: worktree).appendingPathComponent(".mcp.json")
            if let data = fileReader(mcpURL) {
                do {
                    result.append(try importMCPJSON(
                        json: data,
                        worktree: worktree,
                        projectID: projectID,
                        environment: environment))
                } catch {
                    result.warnings.append("Could not import \(mcpURL.path): \(error)")
                }
            } else if let note = repositoryFileNote(mcpURL) {
                result.warnings.append(note)
            }
        }

        let codexURL = home.appendingPathComponent(".codex/config.toml")
        if let data = fileReader(codexURL) {
            guard let text = String(data: data, encoding: .utf8) else {
                result.warnings.append("Could not import \(codexURL.path): file is not UTF-8.")
                return result
            }
            do {
                result.append(try importCodexConfig(toml: text, environment: environment))
            } catch {
                result.warnings.append("Could not import \(codexURL.path): \(error)")
            }
        }
        return result
    }

    public static func defaultEnvironment() -> [String: String] {
        let process = ProcessInfo.processInfo.environment
        let withLoginVariables = LoginShellEnv.merged(delta: LoginShellEnv.cached, into: process)
        return LoginShellPATH.augment(withLoginVariables)
    }

    private static func parseEntries(
        _ entries: [String: JSONValue],
        source: MCPServerSource,
        projectID: UUID?,
        scopePath: String?,
        defaultCWD: String?
    ) -> MCPImportResult {
        var result = MCPImportResult()
        for name in entries.keys.sorted() {
            guard let entry = entries[name]?.objectValue else {
                result.warnings.append(
                    "Skipped \(source.rawValue) MCP server '\(name)': configuration is not an object.")
                continue
            }

            // No `${VAR}` expansion here for any source: see `MCPEnvExpansion`.
            func expanded(_ value: String) -> String { value }

            let type = entry["type"]?.stringValue?.lowercased()
            let transport: MCPServerTransport
            if type == "http" || type == "sse" || entry["url"]?.stringValue != nil {
                guard let rawURL = entry["url"]?.stringValue,
                    let url = URL(string: expanded(rawURL))
                else {
                    result.warnings.append(
                        "Skipped \(source.rawValue) MCP server '\(name)': invalid or missing url.")
                    continue
                }
                let headers = (entry["headers"]?.objectValue ?? [:]).reduce(
                    into: [String: MCPEnvValue]()
                ) {
                    values, pair in
                    if let value = pair.value.stringValue {
                        values[pair.key] = .literal(expanded(value))
                    }
                }
                transport = .http(url: url, headers: headers)
            } else {
                guard let rawCommand = entry["command"]?.stringValue else {
                    result.warnings.append(
                        "Skipped \(source.rawValue) MCP server '\(name)': missing command.")
                    continue
                }
                let env = (entry["env"]?.objectValue ?? [:]).reduce(
                    into: [String: MCPEnvValue]()
                ) { values, pair in
                    if let value = pair.value.stringValue {
                        values[pair.key] = .literal(expanded(value))
                    }
                }
                transport = .stdio(
                    command: expanded(rawCommand),
                    args: stringArray(entry["args"]).map(expanded),
                    env: env)
            }

            let idScope: String
            if let projectID {
                idScope = ":\(projectID.uuidString)"
            } else if source == .claudeProject, let scopePath {
                idScope = ":path:\(scopePath)"
            } else {
                idScope = ""
            }
            let explicitCWD = entry["cwd"]?.stringValue.map(expanded)
            // A definition that lives in the repository — a checked-in `.mcp.json`, or a
            // `~/.claude.json` entry another tool wrote for this checkout — starts inert and
            // container-placed, whichever of the two sources it came from. Only an override that
            // names the reviewed content hash can enable it, and nothing can promote it onto the
            // host.
            let repoSupplied = source.isRepoSupplied
            // The trust hash covers this entry's own definition, canonically rendered, never the
            // whole file: see `MCPCanonicalJSON`.
            let sourceContentHash = repoSupplied
                ? MCPCanonicalJSON.hash(entries[name] ?? .null) : nil
            let config = MCPServerConfig(
                id: "\(source.rawValue)\(idScope):\(name)",
                name: name,
                source: source,
                transport: transport,
                placement: repoSupplied ? .container : .host,
                approvalMode: .gated,
                enabled: repoSupplied ? false : (entry["enabled"]?.boolValue ?? true),
                projectID: projectID,
                cwd: explicitCWD ?? defaultCWD,
                sourceContentHash: sourceContentHash)
            appendIfValid(config, label: source.rawValue, to: &result)
        }
        return result
    }

    private static func appendIfValid(
        _ config: MCPServerConfig, label: String, to result: inout MCPImportResult
    ) {
        do {
            try config.validate()
            result.configs.append(config)
        } catch {
            result.warnings.append("Skipped \(label) MCP server '\(config.name)': \(error)")
        }
    }

    private static func stringArray(_ value: JSONValue?) -> [String] {
        value?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    private static func envValues(_ object: [String: JSONValue]) -> [String: MCPEnvValue] {
        object.reduce(into: [:]) { values, pair in
            if let value = pair.value.stringValue { values[pair.key] = .literal(value) }
        }
    }

}

public enum MCPConfigImporterError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidDocument(String)

    public var description: String {
        switch self {
        case .invalidDocument(let message): return message
        }
    }
}
