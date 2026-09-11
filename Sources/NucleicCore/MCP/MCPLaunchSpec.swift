import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

#if canImport(os)
import os

private let mcpHarnessLog = Logger(subsystem: "com.nucleic", category: "mcp.harness")
#endif

public struct MCPBridgedServer: Sendable, Equatable, Identifiable {
    public var config: MCPServerConfig
    public var id: String { config.id }
    public var name: String { config.name }
    public var approvalMode: MCPServerApprovalMode

    public init(config: MCPServerConfig, approvalMode: MCPServerApprovalMode? = nil) {
        self.config = config
        self.approvalMode = approvalMode ?? config.approvalMode
    }
}

public struct MCPContainerServer: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var source: MCPServerSource
    public var command: String
    public var args: [String]
    /// Literal, non-secret environment values. Safe to write into a config file in the worktree.
    public var env: [String: String]
    /// Values resolved from `.secret` refs. These must never be written into argv, into any file
    /// in the worktree, or into a status record — pass them to the harness process environment
    /// via `shellLaunch(secretEnvPrefix:)` instead.
    public var secretEnv: [String: String]
    public var cwd: String?
    public var approvalMode: MCPServerApprovalMode

    public init(
        id: String,
        name: String,
        source: MCPServerSource = .nucleic,
        command: String,
        args: [String] = [],
        env: [String: String] = [:],
        secretEnv: [String: String] = [:],
        cwd: String? = nil,
        approvalMode: MCPServerApprovalMode = .gated
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.command = command
        self.args = args
        self.env = env
        self.secretEnv = secretEnv
        self.cwd = cwd
        self.approvalMode = approvalMode
    }

    /// A launch that carries `cwd` and secrets without ever putting a secret value on a command
    /// line or into a file. When there is a `cwd` or any `secretEnv`, the result is a `/bin/sh -c`
    /// wrapper that changes directory, re-exports each secret from a prefixed variable read out of
    /// the harness process environment, then `exec`s the real command. `harnessEnv` maps
    /// `<prefix>_<KEY>` to the secret value; the caller puts exactly that into the child
    /// environment of whatever spawns this command. With no cwd and no secrets the command and
    /// args are returned unchanged.
    public func shellLaunch(
        secretEnvPrefix: String
    ) -> (command: String, args: [String], harnessEnv: [String: String]) {
        guard cwd != nil || !secretEnv.isEmpty else { return (command, args, [:]) }
        var script = ""
        if let cwd, !cwd.isEmpty {
            script += "cd \(Self.shellQuoted(cwd)) || exit 127\n"
        }
        var harnessEnv: [String: String] = [:]
        var assignments: [String] = []
        for key in secretEnv.keys.sorted() {
            let holder = Self.harnessKey(prefix: secretEnvPrefix, key: key)
            harnessEnv[holder] = secretEnv[key]
            // The value is never interpolated into the script: only the holder's name is, and the
            // inner shell dereferences it from its own environment at exec time.
            if Self.isShellIdentifier(key) {
                script += "export \(key)=\"$\(holder)\"\n"
            } else {
                // Not a nameable shell variable, so `export` would be a syntax error and take the
                // whole script down with it. `env` accepts the assignment verbatim.
                assignments.append("\(Self.shellQuoted(key))=\"$\(holder)\"")
            }
        }
        var exec = ["exec"]
        if !assignments.isEmpty {
            exec.append("env")
            exec.append(contentsOf: assignments)
        }
        exec.append(Self.shellQuoted(command))
        exec.append(contentsOf: args.map(Self.shellQuoted))
        script += exec.joined(separator: " ")
        return ("/bin/sh", ["-c", script], harnessEnv)
    }

    /// `<prefix>_<KEY>`, with anything that is not a portable shell identifier character folded to
    /// `_` so the generated `export` line always references a nameable variable.
    ///
    /// Folding is lossy — `A-B` and `A_B` both become `A_B` — and two servers sharing a holder name
    /// would mean the second one's secret silently replacing the first one's. So when the key
    /// actually lost characters to the fold, its unfolded form is disambiguated with a short hash
    /// suffix. A key that is already a shell identifier is unchanged, which keeps the common case
    /// readable in a process listing and keeps existing expectations intact.
    public static func harnessKey(prefix: String, key: String) -> String {
        let raw = "\(prefix)_\(key)"
        let folded = fold(raw)
        guard folded != raw else { return folded }
        return "\(folded)_\(shortHash(of: key))"
    }

    /// First 8 hex digits of the SHA-256 of `text`. Long enough that an accidental collision between
    /// two names in one session is not a practical concern, short enough to keep the variable name
    /// readable. Not a secret and never derived from one — only from names.
    public static func shortHash(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
            .prefix(8)
            .lowercased()
    }

    /// Every scalar that is not `[A-Za-z0-9_]` replaced by `_`.
    public static func fold(_ raw: String) -> String {
        String(raw.unicodeScalars.map { scalar -> Character in
            let isAllowed = (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar.value == 95
            return isAllowed ? Character(scalar) : "_"
        })
    }

    private static func isShellIdentifier(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first, first == "_" || CharacterSet.letters.contains(first)
        else { return false }
        return key.unicodeScalars.allSatisfy {
            $0 == "_" || CharacterSet.alphanumerics.contains($0)
        } && key.allSatisfy(\.isASCII)
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Accumulates the `<prefix>_<KEY>` holder variables from several servers' `shellLaunch` results.
///
/// Two servers must never share a holder: the later write would hand one server's secret to the
/// other's command, and a plain `merge(_:uniquingKeysWith:)` that keeps the newer value does exactly
/// that without saying a word. Holder names are derived from names and keys that get folded onto a
/// shell-safe alphabet, so a collision is possible even with the hash disambiguation in
/// `harnessKey`. This type refuses the second claim and reports the holder — never the value.
public struct MCPHarnessEnvMerge: Sendable {
    public private(set) var env: [String: String] = [:]
    public private(set) var warnings: [String] = []
    private var owners: [String: String] = [:]

    public init() {}

    /// Claims `addition`'s holders for `server`. A holder that is already claimed is skipped,
    /// leaving the first claimant's value in place and adding a warning.
    ///
    /// Every server in a launch adds exactly once, so an already-claimed holder always means two
    /// servers — including two definitions that share a name, which is a collision like any other
    /// and not a repeat of the same claim.
    public mutating func add(_ addition: [String: String], server: String) {
        for key in addition.keys.sorted() {
            if let owner = owners[key] {
                warnings.append(
                    owner == server
                        ? "Two MCP servers named '\(server)' both need harness environment variable '\(key)'. Nucleic kept the first definition's value, so the second starts without it — rename one of the two servers."
                        : "MCP server '\(server)' needs harness environment variable '\(key)', which MCP server '\(owner)' already uses. Nucleic did not overwrite it, so '\(server)' starts without that value — rename one of the two servers.")
                #if canImport(os)
                // Loud even for a call site with nowhere to put a warning: the alternative is one
                // server silently receiving another's credential.
                mcpHarnessLog.error(
                    """
                    MCP harness env collision on \(key, privacy: .public): \
                    '\(server, privacy: .public)' skipped, owned by '\(owner, privacy: .public)'
                    """)
                #endif
                continue
            }
            owners[key] = server
            env[key] = addition[key]
        }
    }
}

public struct MCPLaunchSpec: Sendable, Equatable {
    public var bridged: [MCPBridgedServer]
    public var containerLocal: [MCPContainerServer]
    /// The project this spec was resolved for, carried explicitly because it cannot be recovered
    /// from the servers: a run whose servers are all global has `projectID == nil` on every config,
    /// and the host bridge needs the project to key stdio instances per project rather than sharing
    /// one process across every project that enabled the same global server.
    public var projectID: UUID?

    public init(
        bridged: [MCPBridgedServer] = [],
        containerLocal: [MCPContainerServer] = [],
        projectID: UUID? = nil
    ) {
        self.bridged = bridged
        self.containerLocal = containerLocal
        self.projectID = projectID
    }

    public var isEmpty: Bool { bridged.isEmpty && containerLocal.isEmpty }
    public static let empty = MCPLaunchSpec()

    public static func bridgedPath(for name: String) -> String {
        "/mcp/servers/\(name)"
    }

    /// The same spec with every server that came from one of `sources` removed, on both sides.
    public func excluding(sources: Set<MCPServerSource>) -> MCPLaunchSpec {
        guard !sources.isEmpty else { return self }
        return MCPLaunchSpec(
            bridged: bridged.filter { !sources.contains($0.config.source) },
            containerLocal: containerLocal.filter { !sources.contains($0.source) },
            projectID: projectID)
    }
}

public struct MCPBridgeScope: Sendable, Hashable {
    public var projectID: UUID?
    public var sessionID: UUID
    public var worktree: String?

    public init(projectID: UUID? = nil, sessionID: UUID, worktree: String? = nil) {
        self.projectID = projectID
        self.sessionID = sessionID
        self.worktree = worktree
    }
}
