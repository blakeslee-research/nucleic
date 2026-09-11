import Foundation

public struct MCPLaunchResolution: Sendable, Equatable {
    public var spec: MCPLaunchSpec
    public var warnings: [String]

    public init(spec: MCPLaunchSpec, warnings: [String] = []) {
        self.spec = spec
        self.warnings = warnings
    }
}

/// The outcome of a resolve: the servers that may launch, and everything the user should be told
/// about the ones that may not. Warnings are returned rather than parked on the actor so two
/// concurrent resolves cannot read each other's diagnostics.
public struct MCPResolvedServers: Sendable, Equatable {
    public var configs: [MCPServerConfig]
    public var warnings: [String]

    public init(configs: [MCPServerConfig] = [], warnings: [String] = []) {
        self.configs = configs
        self.warnings = warnings
    }
}

public enum MCPServerRegistryError: Error, Sendable, Equatable, CustomStringConvertible {
    case importedServerCannotBePersisted(String)
    case containerPlacementRequiresStdio(String)

    public var description: String {
        switch self {
        case .importedServerCannotBePersisted(let id):
            return "Only Nucleic-owned MCP servers can be persisted by the registry (\(id))."
        case .containerPlacementRequiresStdio(let id):
            return "Container-placed MCP server '\(id)' must use stdio transport."
        }
    }
}

public actor MCPServerRegistry {
    private let store: any SessionMetadataStore

    public init(store: any SessionMetadataStore) {
        self.store = store
    }

    public func servers() async throws -> [MCPServerConfig] {
        try await store.loadMCPServers().sorted {
            ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id)
        }
    }

    public func upsert(_ server: MCPServerConfig) async throws {
        guard server.source == .nucleic else {
            throw MCPServerRegistryError.importedServerCannotBePersisted(server.id)
        }
        try server.validate()
        try await store.saveMCPServer(server)
    }

    public func remove(id: String) async throws {
        try await store.deleteMCPServer(id: id)
    }

    public func overrides() async throws -> [MCPServerOverride] {
        try await store.loadMCPServerOverrides().sorted { $0.serverID < $1.serverID }
    }

    public func setOverride(_ override: MCPServerOverride) async throws {
        try await store.saveMCPServerOverride(override)
    }

    public func clearOverride(serverID: String) async throws {
        try await store.deleteMCPServerOverride(serverID: serverID)
    }

    /// Thin wrapper over `resolveDetailed` for callers that only want the launchable set.
    public func resolve(
        projectID: UUID?,
        projectPath: String?,
        worktree: String?,
        projectMCP: ProjectMCPConfiguration?,
        imported: MCPImportResult,
        environment: [String: String] = MCPConfigImporter.defaultEnvironment()
    ) async throws -> [MCPServerConfig] {
        try await resolveDetailed(
            projectID: projectID,
            projectPath: projectPath,
            worktree: worktree,
            projectMCP: projectMCP,
            imported: imported,
            environment: environment).configs
    }

    /// Applies overrides, the repo-supplied trust gate, `${VAR}` expansion and name precedence,
    /// and hands back both the launchable servers and the warnings that explain every drop.
    public func resolveDetailed(
        projectID: UUID?,
        projectPath: String?,
        worktree: String?,
        projectMCP: ProjectMCPConfiguration?,
        imported: MCPImportResult,
        environment: [String: String] = MCPConfigImporter.defaultEnvironment()
    ) async throws -> MCPResolvedServers {
        let owned = try await store.loadMCPServers()
        let globalOverrides = try await store.loadMCPServerOverrides()
        let globalByID = Dictionary(globalOverrides.map { ($0.serverID, $0) },
            uniquingKeysWith: { _, later in later })
        let projectByID = Dictionary((projectMCP?.overrides ?? []).map { ($0.serverID, $0) },
            uniquingKeysWith: { _, later in later })

        var newWarnings = imported.warnings
        var candidates: [MCPServerConfig] = []
        for config in owned + imported.configs {
            guard config.name != "nucleic" else {
                newWarnings.append("Dropped MCP server '\(config.id)': name 'nucleic' is reserved.")
                continue
            }
            // Scoping: an entry stamped with a project at import belongs to that project only.
            // Claude project entries imported without a project id carry their path instead, so
            // they stay pinned to the checkout they were written for.
            if let scopedProject = config.projectID {
                guard scopedProject == projectID else { continue }
            } else if config.source == .claudeProject {
                guard let projectPath, let scopePath = config.cwd,
                    standardized(scopePath) == standardized(projectPath)
                else { continue }
            }

            let origin = Self.originLabel(config.source)
            var resolved = config
            var refusedHostPlacement = false
            if let override = globalByID[config.id] {
                if apply(override, to: &resolved) { refusedHostPlacement = true }
            }
            if let override = projectByID[config.id] {
                if apply(override, to: &resolved) { refusedHostPlacement = true }
            }
            // One warning per server, however many overrides asked for the host.
            if refusedHostPlacement {
                newWarnings.append(
                    "MCP server '\(config.name)' from \(origin) is pinned to run inside the container; a saved Host placement was ignored.")
            }

            if config.source.isRepoSupplied {
                let trusted = projectByID[config.id]?.trustedContentHash
                    ?? globalByID[config.id]?.trustedContentHash
                // A definition anyone with commit access can edit runs only after the user has
                // reviewed it: an override must both enable it and record the exact content hash
                // of the definition it was read from.
                guard resolved.enabled, let trusted else {
                    newWarnings.append("\(config.name) from \(origin) needs review in Settings")
                    continue
                }
                guard let current = config.sourceContentHash, trusted == current else {
                    newWarnings.append(
                        "\(config.name) from \(origin) changed since it was trusted; it needs review in Settings")
                    continue
                }
            }
            // Expansion runs for every source, but only ever *here*: repo-supplied entries reach
            // this line only after passing the trust gate above, and the user-authored sources
            // (`.nucleic`, `.claudeUser`, `.codex`) are trusted by definition — the user or their own
            // tools wrote them, so a `${VAR}` in one is a request, not an injection vector.
            let expansion = Self.expanding(resolved, environment: environment, origin: origin)
            resolved = expansion.config
            newWarnings.append(contentsOf: expansion.warnings)
            candidates.append(resolved)
        }

        var winners: [String: MCPServerConfig] = [:]
        for candidate in candidates {
            let key = candidate.name
            guard let current = winners[key] else {
                winners[key] = candidate
                continue
            }
            let candidateRank = Self.precedence(candidate.source)
            let currentRank = Self.precedence(current.source)
            if candidateRank == currentRank {
                // Two entries of the same source with the same name: pick the lower id so the
                // winner does not depend on the order the sources happened to be read in.
                let winner = candidate.id < current.id ? candidate : current
                let loser = candidate.id < current.id ? current : candidate
                newWarnings.append(
                    "Dropped MCP server '\(loser.id)': name '\(loser.name)' is also provided by same-precedence \(winner.source.rawValue) entry '\(winner.id)'.")
                winners[key] = winner
            } else if candidateRank > currentRank {
                newWarnings.append(
                    "Dropped MCP server '\(current.id)': name '\(current.name)' is provided by higher-precedence \(candidate.source.rawValue) entry '\(candidate.id)'.")
                winners[key] = candidate
            } else {
                newWarnings.append(
                    "Dropped MCP server '\(candidate.id)': name '\(candidate.name)' is provided by higher-precedence \(current.source.rawValue) entry '\(current.id)'.")
            }
        }

        return MCPResolvedServers(
            configs: winners.values.filter(\.enabled).sorted {
                ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id)
            },
            warnings: newWarnings)
    }

    /// `projectID` is the project this run belongs to, and it is carried on the spec rather than
    /// inferred later: the host bridge keys stdio instances by project, and a run whose only servers
    /// are global (`projectID == nil` on every config) would otherwise be indistinguishable from a
    /// run of a different project with the same global servers.
    public func launchSpec(
        from resolved: [MCPServerConfig],
        secrets: any MCPSecretResolving,
        sandboxed: Bool,
        projectID: UUID? = nil
    ) throws -> MCPLaunchResolution {
        var bridged: [MCPBridgedServer] = []
        var containerLocal: [MCPContainerServer] = []
        var resolutionWarnings: [String] = []

        for config in resolved {
            if config.placement == .host {
                bridged.append(MCPBridgedServer(config: config))
                continue
            }
            // Container placement is a containment decision, not a preference. Falling back to the
            // host bridge would run the very command the user asked to keep inside the sandbox, so
            // an unsandboxed run drops the server instead.
            guard sandboxed else {
                resolutionWarnings.append(
                    "MCP server '\(config.name)' is set to run inside the container, but this session is not sandboxed. It was not started; enable the sandbox for this project, or change the server to host placement in Settings.")
                continue
            }
            guard case .stdio(let command, let args, let environment) = config.transport else {
                throw MCPServerRegistryError.containerPlacementRequiresStdio(config.id)
            }
            var literalEnv: [String: String] = [:]
            var secretEnv: [String: String] = [:]
            for (key, value) in environment {
                switch value {
                case .literal(let literal):
                    literalEnv[key] = literal
                case .secret(let ref):
                    guard let resolved = try secrets.get(ref) else {
                        throw MCPSecretStoreError.missingSecret(ref.id)
                    }
                    secretEnv[key] = resolved
                }
            }
            containerLocal.append(MCPContainerServer(
                id: config.id,
                name: config.name,
                source: config.source,
                command: command,
                args: args,
                env: literalEnv,
                secretEnv: secretEnv,
                cwd: config.cwd,
                approvalMode: config.approvalMode))
        }

        return MCPLaunchResolution(
            spec: MCPLaunchSpec(
                bridged: bridged, containerLocal: containerLocal, projectID: projectID),
            warnings: resolutionWarnings)
    }

    private static func originLabel(_ source: MCPServerSource) -> String {
        switch source {
        case .mcpJSON: return ".mcp.json"
        case .claudeProject: return "~/.claude.json"
        case .claudeUser: return "~/.claude.json"
        case .codex: return "~/.codex/config.toml"
        case .nucleic: return "Nucleic"
        }
    }

    /// A `${VAR}` / `${VAR:-default}` reference that is still there after expansion.
    private static let unexpandedReference = "\\$\\{[A-Za-z_][A-Za-z0-9_]*(:-[^}]*)?\\}"

    /// Substitutes `${VAR}` / `${VAR:-default}` in a resolved entry, against the environment the run
    /// will use. Expansion happens here rather than at import so the text the user reviewed and
    /// hashed is exactly the text that was on disk, and so the values come from the run's own
    /// environment; the caller decides which entries are eligible.
    private static func expanding(
        _ config: MCPServerConfig, environment: [String: String], origin: String
    ) -> (config: MCPServerConfig, warnings: [String]) {
        var result = config
        var unresolved: [String] = []
        var residual = false
        func substitute(_ value: String) -> String {
            let expansion = MCPEnvExpansion.expand(value, environment: environment)
            unresolved.append(contentsOf: expansion.unresolved)
            // A substituted value is deliberately not re-expanded, so a variable whose *value*
            // contains `${...}` leaves a reference behind that `unresolved` never saw.
            if expansion.value.range(of: Self.unexpandedReference, options: .regularExpression) != nil {
                residual = true
            }
            return expansion.value
        }

        switch config.transport {
        case .stdio(let command, let args, let env):
            result.transport = .stdio(
                command: substitute(command),
                args: args.map(substitute),
                env: env.mapValues { value in
                    switch value {
                    case .literal(let literal): return .literal(substitute(literal))
                    case .secret: return value
                    }
                })
        case .http(let url, let headers):
            // `URL(string:)` percent-encodes the braces of a `${VAR}` at import, so undo exactly
            // that encoding before substituting.
            let raw = url.absoluteString
                .replacingOccurrences(of: "$%7B", with: "${")
                .replacingOccurrences(of: "$%7b", with: "${")
                .replacingOccurrences(of: "%7D", with: "}")
                .replacingOccurrences(of: "%7d", with: "}")
            result.transport = .http(
                url: URL(string: substitute(raw)) ?? url,
                headers: headers.mapValues { value in
                    switch value {
                    case .literal(let literal): return .literal(substitute(literal))
                    case .secret: return value
                    }
                })
        }
        if let cwd = config.cwd { result.cwd = substitute(cwd) }

        if !unresolved.isEmpty {
            let names = Set(unresolved).sorted().joined(separator: ", ")
            return (result, [
                "MCP server '\(config.name)' from \(origin) references unset environment variables: \(names)."
            ])
        }
        if residual {
            return (result, [
                "MCP server '\(config.name)' from \(origin) still contains an unexpanded ${…} reference after expansion; a variable it interpolates has a value that is itself a reference."
            ])
        }
        return (result, [])
    }

    private static func precedence(_ source: MCPServerSource) -> Int {
        switch source {
        case .nucleic: return 5
        case .mcpJSON: return 4
        case .claudeProject: return 3
        case .claudeUser: return 2
        case .codex: return 1
        }
    }

    /// Applies one override. A repo-supplied definition cannot be moved onto the host by an override:
    /// host placement makes Nucleic the MCP client, runs the command outside the sandbox and
    /// re-exposes its tools to the session, so honouring a stored `.host` would let a definition that
    /// lives in a repository opt itself out of containment — either because the file changed under an
    /// override recorded when it was a host-placed entry, or because an override was written for the
    /// wrong id. The placement stays pinned to `.container`; the return value tells the caller to say
    /// so once.
    private func apply(_ override: MCPServerOverride, to config: inout MCPServerConfig) -> Bool {
        if let enabled = override.enabled { config.enabled = enabled }
        var refusedHostPlacement = false
        if let placement = override.placement {
            if config.source.isRepoSupplied, placement == .host {
                refusedHostPlacement = true
            } else {
                config.placement = placement
            }
        }
        if let approvalMode = override.approvalMode { config.approvalMode = approvalMode }
        return refusedHostPlacement
    }

    private func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
