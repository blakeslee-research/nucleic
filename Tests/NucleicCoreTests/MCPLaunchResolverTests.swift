import Foundation
import Testing

@testable import NucleicCore

@Suite("MCP launch resolver") struct MCPLaunchResolverTests {
    private struct MemorySecrets: MCPSecretResolving {
        var values: [String: String]

        func get(_ ref: MCPSecretRef) throws -> String? { values[ref.id] }

        func resolve(_ env: [String: MCPEnvValue]) throws -> [String: String] {
            try env.reduce(into: [:]) { resolved, pair in
                switch pair.value {
                case .literal(let value): resolved[pair.key] = value
                case .secret(let ref):
                    guard let value = values[ref.id] else {
                        throw MCPSecretStoreError.missingSecret(ref.id)
                    }
                    resolved[pair.key] = value
                }
            }
        }
    }

    private final class FileFixture: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: Data]
        private var readCounts: [String: Int] = [:]

        init(_ files: [String: Data]) { self.files = files }

        func read(_ url: URL) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            readCounts[url.path, default: 0] += 1
            return files[url.path]
        }

        func set(_ data: Data, at path: String) {
            lock.lock()
            files[path] = data
            lock.unlock()
        }

        func reads(at path: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return readCounts[path, default: 0]
        }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date

        init(_ value: Date) { self.value = value }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func advance(_ interval: TimeInterval) {
            lock.lock()
            value = value.addingTimeInterval(interval)
            lock.unlock()
        }
    }

    /// A repo-sourced entry imports disabled; it only reaches a launch spec once an override both
    /// enables it and pins the content hash the user reviewed.
    private static func trustingOverride(
        _ config: MCPServerConfig,
        placement: MCPServerPlacement? = nil,
        approvalMode: MCPServerApprovalMode? = nil
    ) -> MCPServerOverride {
        var override = MCPServerOverride(
            serverID: config.id, enabled: true, placement: placement, approvalMode: approvalMode)
        override.trustedContentHash = config.sourceContentHash
        return override
    }

    @Test func importsResolvesOverridesAndBuildsSandboxLaunchSpec() async throws {
        let uuid = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let home = URL(fileURLWithPath: "/test-home", isDirectory: true)
        let worktree = "/repo/worktree"
        let mcpJSON = Data(
            #"{"mcpServers":{"local":{"command":"local-server","env":{"TOKEN":"literal"}}}}"#.utf8)
        let fixture = FileFixture([
            home.appendingPathComponent(".claude.json").path: Data(
                #"{"mcpServers":{"hosted":{"command":"host-server"}}}"#.utf8),
            URL(fileURLWithPath: worktree).appendingPathComponent(".mcp.json").path: mcpJSON,
        ])
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let localConfig = try #require(
            try MCPConfigImporter.importMCPJSON(
                json: mcpJSON, worktree: worktree, projectID: uuid, environment: [:]
            ).configs.first)
        try await registry.setOverride(
            Self.trustingOverride(localConfig, placement: .container, approvalMode: .autoAllow))
        let resolver = MCPLaunchResolver(
            registry: registry,
            secrets: MemorySecrets(values: [:]),
            home: home,
            fileReader: fixture.read,
            now: { Date(timeIntervalSince1970: 100) })
        let project = Project(
            id: ProjectID(rawValue: uuid.uuidString),
            name: "Project", rootPath: "/repo", defaultBranch: "main")

        let launch = try await resolver.resolve(
            project: project, worktree: worktree, sandboxed: true, environment: [:])

        #expect(launch.warnings.isEmpty)
        #expect(launch.spec.bridged.map(\.name) == ["hosted"])
        let local = try #require(launch.spec.containerLocal.first)
        #expect(local.id == localConfig.id)
        #expect(local.command == "local-server")
        #expect(local.env == ["TOKEN": "literal"])
        #expect(local.approvalMode == .autoAllow)
    }

    @Test func cacheExpiresAndReimportsChangedFiles() async throws {
        let home = URL(fileURLWithPath: "/cache-home", isDirectory: true)
        let claudePath = home.appendingPathComponent(".claude.json").path
        let fixture = FileFixture([
            claudePath: Data(#"{"mcpServers":{"first":{"command":"one"}}}"#.utf8),
        ])
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let store = try GRDBMetadataStore(path: nil)
        let resolver = MCPLaunchResolver(
            registry: MCPServerRegistry(store: store),
            secrets: MemorySecrets(values: [:]),
            home: home,
            cacheTTL: 2,
            fileReader: fixture.read,
            now: clock.now)

        let first = try await resolver.resolve(
            project: nil, worktree: nil, sandboxed: false, environment: [:])
        fixture.set(
            Data(#"{"mcpServers":{"second":{"command":"two"}}}"#.utf8),
            at: claudePath)
        let cached = try await resolver.resolve(
            project: nil, worktree: nil, sandboxed: false, environment: [:])
        #expect(first.spec.bridged.map(\.name) == ["first"])
        #expect(cached.spec.bridged.map(\.name) == ["first"])
        #expect(fixture.reads(at: claudePath) == 1)

        clock.advance(3)
        let refreshed = try await resolver.resolve(
            project: nil, worktree: nil, sandboxed: false, environment: [:])
        #expect(refreshed.spec.bridged.map(\.name) == ["second"])
        #expect(fixture.reads(at: claudePath) == 2)
    }

    /// Container placement is a security choice, not a performance one: on an unsandboxed run there
    /// is no sandbox to confine the server, so it is dropped rather than quietly promoted onto the
    /// host with the user's environment.
    @Test func containerPlacementIsDroppedOutsideSandbox() async throws {
        let uuid = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let home = URL(fileURLWithPath: "/fallback-home", isDirectory: true)
        let worktree = "/repo/worktree"
        let mcpJSON = Data(#"{"mcpServers":{"local":{"command":"local-server"}}}"#.utf8)
        let fixture = FileFixture([
            URL(fileURLWithPath: worktree).appendingPathComponent(".mcp.json").path: mcpJSON,
        ])
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let localConfig = try #require(
            try MCPConfigImporter.importMCPJSON(
                json: mcpJSON, worktree: worktree, projectID: uuid, environment: [:]
            ).configs.first)
        try await registry.setOverride(Self.trustingOverride(localConfig, placement: .container))
        let resolver = MCPLaunchResolver(
            registry: registry,
            secrets: MemorySecrets(values: [:]),
            home: home,
            fileReader: fixture.read)
        let project = Project(
            id: ProjectID(rawValue: uuid.uuidString),
            name: "Project", rootPath: "/repo", defaultBranch: "main")

        let launch = try await resolver.resolve(
            project: project, worktree: worktree, sandboxed: false, environment: [:])

        #expect(launch.spec.isEmpty)
        #expect(launch.warnings.contains(where: {
            $0.contains("'local'") && $0.contains("not sandboxed")
        }))
    }

    /// A repo-sourced entry that was never reviewed stays out of the spec entirely.
    @Test func untrustedRepoSourcedEntryNeverLaunches() async throws {
        let uuid = UUID(uuidString: "99999999-8888-7777-6666-555555555555")!
        let home = URL(fileURLWithPath: "/untrusted-home", isDirectory: true)
        let worktree = "/repo/worktree"
        let fixture = FileFixture([
            URL(fileURLWithPath: worktree).appendingPathComponent(".mcp.json").path: Data(
                #"{"mcpServers":{"local":{"command":"local-server"}}}"#.utf8),
        ])
        let store = try GRDBMetadataStore(path: nil)
        let resolver = MCPLaunchResolver(
            registry: MCPServerRegistry(store: store),
            secrets: MemorySecrets(values: [:]),
            home: home,
            fileReader: fixture.read)
        let project = Project(
            id: ProjectID(rawValue: uuid.uuidString),
            name: "Project", rootPath: "/repo", defaultBranch: "main")

        let launch = try await resolver.resolve(
            project: project, worktree: worktree, sandboxed: true, environment: [:])

        #expect(launch.spec.isEmpty)
    }

    @Test func preflightDropsOnlyKnownMissingRuntimes() throws {
        func server(_ name: String, _ command: String) -> MCPContainerServer {
            MCPContainerServer(id: "nucleic:\(name)", name: name, command: command)
        }
        let bridged = MCPBridgedServer(config: MCPServerConfig(
            id: "host", name: "host", source: .nucleic,
            transport: .stdio(command: "host-command", args: [], env: [:])))
        let spec = MCPLaunchSpec(
            bridged: [bridged],
            containerLocal: [
                server("available", "node"),
                server("missing", "bun"),
                server("slow", "python3"),
            ])

        let result = MCPContainerPreflight.applying([
            "node": .available,
            "bun": .missing,
            "python3": .timedOut,
        ], to: spec)

        #expect(result.spec.bridged == [bridged])
        #expect(result.spec.containerLocal.map(\.name) == ["available", "slow"])
        #expect(result.reports == [
            MCPContainerServerReport(
                name: "available", serverID: "nucleic:available", state: .starting),
            MCPContainerServerReport(
                name: "missing", serverID: "nucleic:missing", state: .missingRuntime,
                error: "bun not found in container"),
            MCPContainerServerReport(name: "slow", serverID: "nucleic:slow", state: .idle),
        ])
    }

    /// A probe that timed out must not look like a verdict: the server stays in the spec and its
    /// status stays `.idle` so the harness can still start it.
    @Test func timedOutProbeKeepsServerIdleAndLaunchable() throws {
        let spec = MCPLaunchSpec(containerLocal: [
            MCPContainerServer(id: "nucleic:slow", name: "slow", command: "python3"),
        ])

        let result = MCPContainerPreflight.applying(["python3": .timedOut], to: spec)

        #expect(result.spec.containerLocal.map(\.id) == ["nucleic:slow"])
        #expect(result.reports.map(\.state) == [.idle])
        #expect(result.reports.first?.error == nil)
    }

    /// An unprobed command is treated like a timeout, not like a missing runtime.
    @Test func unprobedCommandIsTreatedAsTimeout() throws {
        let spec = MCPLaunchSpec(containerLocal: [
            MCPContainerServer(id: "nucleic:unknown", name: "unknown", command: "deno"),
        ])

        let result = MCPContainerPreflight.applying([:], to: spec)

        #expect(result.spec.containerLocal.count == 1)
        #expect(result.reports.map(\.state) == [.idle])
    }

    @Test func resolutionWarningsBecomeTranscriptNotes() {
        let resolution = MCPLaunchResolution(
            spec: .empty,
            warnings: ["'local' was dropped", "'other' was dropped"])

        #expect(MCPLaunchNotes.warningNotes(for: resolution) == [
            "MCP: 'local' was dropped",
            "MCP: 'other' was dropped",
        ])
        #expect(MCPLaunchNotes.warningNotes(for: MCPLaunchResolution(spec: .empty)).isEmpty)
        #expect(MCPLaunchNotes.failureNote(MCPServerNameError.emptyCommand)
            .hasPrefix("MCP configuration could not be resolved: "))
    }

    // MARK: - Native passthrough interplay

    private static func spec() -> MCPLaunchSpec {
        func bridged(_ name: String, _ source: MCPServerSource) -> MCPBridgedServer {
            MCPBridgedServer(config: MCPServerConfig(
                id: "\(source.rawValue):\(name)", name: name, source: source,
                transport: .stdio(command: name, args: [], env: [:])))
        }
        return MCPLaunchSpec(
            bridged: [
                bridged("own", .nucleic),
                bridged("claude-user", .claudeUser),
                bridged("claude-project", .claudeProject),
                bridged("codex-server", .codex),
            ],
            containerLocal: [
                MCPContainerServer(
                    id: "mcpJSON:repo", name: "repo", source: .mcpJSON, command: "repo-server"),
                MCPContainerServer(
                    id: "nucleic:sandboxed", name: "sandboxed", source: .nucleic,
                    command: "own-server"),
            ])
    }

    @Test func passthroughOffLeavesEveryServerInPlace() {
        let result = MCPNativePassthrough.applying(harness: nil, to: Self.spec())

        #expect(result.spec == Self.spec())
        #expect(result.warning == nil)
    }

    /// With passthrough on, Claude reads ~/.claude.json, its project config and .mcp.json itself —
    /// ungated — so Nucleic must not inject a second copy of those.
    @Test func claudePassthroughDropsClaudeAndRepoSources() {
        let result = MCPNativePassthrough.applying(harness: .claude, to: Self.spec())

        #expect(result.spec.bridged.map(\.name) == ["own", "codex-server"])
        #expect(result.spec.containerLocal.map(\.name) == ["sandboxed"])
        // The names are listed in full, and only the handed-over ones: a Nucleic-owned server is
        // still injected and still gated, so naming it here would be a lie.
        #expect(result.warning?.hasPrefix("claude-project, claude-user, repo left to ") == true)
        #expect(result.warning?.contains("native MCP passthrough is on") == true)
    }

    @Test func codexPassthroughDropsOnlyCodexSources() {
        let result = MCPNativePassthrough.applying(harness: .codex, to: Self.spec())

        #expect(result.spec.bridged.map(\.name) == ["own", "claude-user", "claude-project"])
        #expect(result.spec.containerLocal.map(\.name) == ["repo", "sandboxed"])
        #expect(result.warning?.contains("codex-server") == true)
    }

    /// Nothing to hand over means no note: the transcript stays quiet for the common case where the
    /// user has no native entries at all.
    @Test func passthroughWithNothingToDropEmitsNoWarning() {
        let spec = MCPLaunchSpec(bridged: [
            MCPBridgedServer(config: MCPServerConfig(
                id: "nucleic:own", name: "own", source: .nucleic,
                transport: .stdio(command: "own", args: [], env: [:]))),
        ])

        let result = MCPNativePassthrough.applying(harness: .claude, to: spec)

        #expect(result.spec == spec)
        #expect(result.warning == nil)
    }

    // MARK: - Runtime probe cache

    @Test func probeCacheExpiresByResultKind() async {
        let clock = TestClock(Date(timeIntervalSince1970: 0))
        let cache = MCPContainerRuntimeProbeCache(now: clock.now)

        await cache.store(.available, containerName: "box", command: "node")
        await cache.store(.timedOut, containerName: "box", command: "python3")
        #expect(await cache.result(containerName: "box", command: "node") == .available)
        #expect(await cache.result(containerName: "box", command: "python3") == .timedOut)

        // A timeout says only that the container was busy, so it expires within the minute.
        clock.advance(31)
        #expect(await cache.result(containerName: "box", command: "node") == .available)
        #expect(await cache.result(containerName: "box", command: "python3") == nil)

        // A present/absent executable is a property of the image and holds for minutes.
        clock.advance(300)
        #expect(await cache.result(containerName: "box", command: "node") == nil)
    }

    @Test func probeCacheInvalidatesOneContainerOnly() async {
        let cache = MCPContainerRuntimeProbeCache(now: { Date(timeIntervalSince1970: 0) })
        await cache.store(.missing, containerName: "old", command: "bun")
        await cache.store(.missing, containerName: "other", command: "bun")

        await cache.invalidate(containerName: "old")

        #expect(await cache.result(containerName: "old", command: "bun") == nil)
        #expect(await cache.result(containerName: "other", command: "bun") == .missing)
    }

    @Test func probeCacheKeysOnContainerName() async {
        let cache = MCPContainerRuntimeProbeCache(now: { Date(timeIntervalSince1970: 0) })
        await cache.store(.available, containerName: "a", command: "node")

        #expect(await cache.result(containerName: "b", command: "node") == nil)
    }
}
