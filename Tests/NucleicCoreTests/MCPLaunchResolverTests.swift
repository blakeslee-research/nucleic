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

    // MARK: - Runtime probe cache

}
