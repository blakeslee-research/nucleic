import Foundation

/// Resolves the user-visible MCP configuration into the exact server placement used by one turn.
/// Implementations are injected into ``SessionController`` so pipeline tests can omit MCP entirely.
public protocol MCPLaunchResolving: Sendable {
    func resolve(
        project: Project?,
        worktree: String?,
        sandboxed: Bool,
        environment: [String: String]
    ) async throws -> MCPLaunchResolution
}

/// Imports external configuration, applies the Nucleic registry and project overrides, then splits
/// the result into host-bridged and container-local servers. Imports are cached only briefly: a
/// conversational follow-up normally avoids re-reading the same files, while edits made outside
/// Nucleic become visible on a subsequent turn without requiring an explicit refresh action.
public actor MCPLaunchResolver: MCPLaunchResolving {
    public typealias FileReader = @Sendable (URL) -> Data?

    private struct CacheKey: Hashable {
        var home: String
        var worktree: String?
    }

    private struct CacheEntry {
        var imported: MCPImportResult
        var projectID: UUID?
        var projectPath: String?
        var environment: [String: String]
        var expiresAt: Date
    }

    private let registry: MCPServerRegistry
    private let secrets: any MCPSecretResolving
    private let home: URL
    private let cacheTTL: TimeInterval
    private let fileReader: FileReader
    private let now: @Sendable () -> Date
    private var imports: [CacheKey: CacheEntry] = [:]

    public init(
        registry: MCPServerRegistry,
        secrets: any MCPSecretResolving,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        cacheTTL: TimeInterval = 2,
        fileReader: @escaping FileReader = { MCPConfigImporter.defaultFileReader($0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.registry = registry
        self.secrets = secrets
        self.home = home
        self.cacheTTL = max(0, cacheTTL)
        self.fileReader = fileReader
        self.now = now
    }

    public func resolve(
        project: Project?,
        worktree: String?,
        sandboxed: Bool,
        environment: [String: String] = MCPConfigImporter.defaultEnvironment()
    ) async throws -> MCPLaunchResolution {
        let projectID = project.flatMap { UUID(uuidString: $0.id.rawValue) }
        let projectPath = project?.rootPath
        let imported = cachedImport(
            projectID: projectID,
            projectPath: projectPath,
            worktree: worktree,
            environment: environment)
        let resolved = try await registry.resolveDetailed(
            projectID: projectID,
            projectPath: projectPath,
            worktree: worktree,
            projectMCP: project?.mcp,
            imported: imported)
        let launch = try await registry.launchSpec(
            from: resolved.configs, secrets: secrets, sandboxed: sandboxed, projectID: projectID)
        return MCPLaunchResolution(
            spec: launch.spec,
            warnings: resolved.warnings + launch.warnings)
    }

    public func invalidateImportCache() {
        imports.removeAll()
    }

    private func cachedImport(
        projectID: UUID?,
        projectPath: String?,
        worktree: String?,
        environment: [String: String]
    ) -> MCPImportResult {
        let key = CacheKey(home: home.standardizedFileURL.path, worktree: worktree)
        let timestamp = now()
        if let cached = imports[key],
           cached.expiresAt > timestamp,
           cached.projectID == projectID,
           cached.projectPath == projectPath,
           cached.environment == environment {
            return cached.imported
        }

        let imported = MCPConfigImporter.importAll(
            home: home,
            projectPath: projectPath,
            worktree: worktree,
            projectID: projectID,
            fileReader: fileReader,
            environment: environment)
        imports[key] = CacheEntry(
            imported: imported,
            projectID: projectID,
            projectPath: projectPath,
            environment: environment,
            expiresAt: timestamp.addingTimeInterval(cacheTTL))
        return imported
    }
}

/// Result of the quick runtime check for one distinct container-local command.
public enum MCPContainerCommandProbeResult: Sendable, Equatable {
    case available
    case missing
    case timedOut
}

/// Pure preflight policy shared by the live session pipeline and unit tests.
public enum MCPContainerPreflight {
    public struct Result: Sendable, Equatable {
        public var spec: MCPLaunchSpec
        public var reports: [MCPContainerServerReport]

        public init(spec: MCPLaunchSpec, reports: [MCPContainerServerReport]) {
            self.spec = spec
            self.reports = reports
        }
    }

    /// Drops only servers whose executable is known to be absent. A timeout is deliberately soft:
    /// the harness still gets the server and may start it normally once the busy container responds.
    public static func applying(
        _ probes: [String: MCPContainerCommandProbeResult],
        to spec: MCPLaunchSpec
    ) -> Result {
        var kept: [MCPContainerServer] = []
        var reports: [MCPContainerServerReport] = []
        for server in spec.containerLocal {
            switch probes[server.command] ?? .timedOut {
            case .available:
                kept.append(server)
                reports.append(MCPContainerServerReport(
                    name: server.name, serverID: server.id, state: .starting))
            case .missing:
                reports.append(MCPContainerServerReport(
                    name: server.name,
                    serverID: server.id,
                    state: .missingRuntime,
                    error: "\(server.command) not found in container"))
            case .timedOut:
                // A slow probe is not evidence of absence: keep the server and leave it `.idle`
                // so the harness can still start it once the busy container responds.
                kept.append(server)
                reports.append(MCPContainerServerReport(
                    name: server.name, serverID: server.id, state: .idle))
            }
        }
        var filtered = spec
        filtered.containerLocal = kept
        return Result(spec: filtered, reports: reports)
    }
}

/// Process-local memoization for runtime probes. Shared control containers can serve many sessions,
/// so the key includes the logical container name as well as the command.
///
/// Entries expire. Without a TTL a single probe of a *fresh* container pinned its answer for the
/// life of the app, so installing a runtime inside a long-lived container (or rebuilding the image
/// under the same logical name) never became visible. `ContainerManager.ensureRunning` reports only
/// `(name, hostGateway)` — it does not say whether it *started* the container this call — so the
/// preflight has no "freshly started" signal to invalidate on and relies on these TTLs instead;
/// ``invalidate(containerName:)`` exists for callers that do learn of a restart.
actor MCPContainerRuntimeProbeCache {
    static let shared = MCPContainerRuntimeProbeCache()

    /// A present or absent executable is a property of the image, so it is stable for minutes.
    /// A timeout is a property of the container being busy right now, so it expires quickly.
    static let resolvedTTL: TimeInterval = 300
    static let timedOutTTL: TimeInterval = 30

    static func ttl(for result: MCPContainerCommandProbeResult) -> TimeInterval {
        switch result {
        case .available, .missing: resolvedTTL
        case .timedOut: timedOutTTL
        }
    }

    private struct Key: Hashable {
        var containerName: String
        var command: String
    }

    private struct Entry {
        var result: MCPContainerCommandProbeResult
        var expiresAt: Date
    }

    private var results: [Key: Entry] = [:]
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func result(containerName: String, command: String) -> MCPContainerCommandProbeResult? {
        let key = Key(containerName: containerName, command: command)
        guard let entry = results[key] else { return nil }
        guard entry.expiresAt > now() else {
            results[key] = nil
            return nil
        }
        return entry.result
    }

    func store(
        _ result: MCPContainerCommandProbeResult,
        containerName: String,
        command: String
    ) {
        results[Key(containerName: containerName, command: command)] = Entry(
            result: result,
            expiresAt: now().addingTimeInterval(Self.ttl(for: result)))
    }

    /// Forget everything known about one container — for a caller that observed it restart or be
    /// rebuilt and should not wait out the TTL.
    func invalidate(containerName: String) {
        results = results.filter { $0.key.containerName != containerName }
    }
}

/// Which harness reads its own native MCP configuration when the model-scoped
/// "let agents read their native MCP config" opt-in is on for the session's model.
public enum MCPNativeConfigHarness: Sendable, Equatable, CaseIterable {
    case claude
    case codex

    /// The import sources that harness loads by itself once passthrough is on. Nucleic must not
    /// also inject them: the harness would start a second copy of the same server, and — because
    /// the opt-in deliberately hands the harness its own ungated configuration — the two copies
    /// would disagree about approval gating.
    public var nativeSources: Set<MCPServerSource> {
        switch self {
        case .claude: [.claudeUser, .claudeProject, .mcpJSON]
        case .codex: [.codex]
        }
    }
}

/// Pure interplay between the native-MCP passthrough opt-in and Nucleic's own launch spec, so the
/// policy is testable without a live session.
public enum MCPNativePassthrough {
    public struct Result: Sendable, Equatable {
        public var spec: MCPLaunchSpec
        /// One line naming what was handed to the harness instead, or nil when nothing changed.
        public var warning: String?

        public init(spec: MCPLaunchSpec, warning: String? = nil) {
            self.spec = spec
            self.warning = warning
        }
    }

    public static func applying(
        harness: MCPNativeConfigHarness?,
        to spec: MCPLaunchSpec
    ) -> Result {
        guard let harness else { return Result(spec: spec) }
        let sources = harness.nativeSources
        let dropped = removedNames(from: spec, sources: sources)
        guard !dropped.isEmpty else { return Result(spec: spec) }
        return Result(
            spec: spec.excluding(sources: sources),
            warning: "\(dropped.joined(separator: ", ")) left to the agent's own MCP configuration, because native MCP passthrough is on for this model.")
    }

    static func removedNames(
        from spec: MCPLaunchSpec,
        sources: Set<MCPServerSource>
    ) -> [String] {
        let bridged = spec.bridged.filter { sources.contains($0.config.source) }.map(\.name)
        let containerLocal = spec.containerLocal.filter { sources.contains($0.source) }.map(\.name)
        return Array(Set(bridged + containerLocal)).sorted()
    }
}

/// The exact transcript text the session pipeline emits for MCP resolution outcomes. Factored out
/// so the mapping from warnings to notes is testable without driving a whole turn.
public enum MCPLaunchNotes {
    public static func warningNotes(for resolution: MCPLaunchResolution) -> [String] {
        resolution.warnings.map { "MCP: \($0)" }
    }

    public static func failureNote(_ error: any Error) -> String {
        "MCP configuration could not be resolved: \(error)"
    }
}
