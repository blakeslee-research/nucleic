import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import Testing

private typealias F = ToolServerFixtures

/// Byte pins for the leases the SDK server hands out (`hydrangea/fixtures/tool-endpoint-lease/v1/`).
///
/// A lease is an in-process value, so the corpus pins two things a plugin consumes: the lease's
/// canonical JSON (``ToolEndpointLeaseCoding``) and the client configurations the plugin kit renders
/// from it (Codex `-c` overrides, Grok's project sections, ACP's `mcpServers`). A plugin that moves
/// from a host's own endpoint onto this server reads the same bytes. A host-placed lease's loopback
/// port is ephemeral, so its files carry `PORT` in its place.
///
/// After an intentional change, regenerate from the `hydrangea/` package root with
///
///     HYDRANGEA_UPDATE_TOOL_ENDPOINT_LEASE=1 swift test --filter ToolEndpointLeaseGoldenTests
///
/// and review the diff as a plugin-contract change.
@Suite(.serialized) struct ToolEndpointLeaseGoldenTests {
    static let corpus = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaToolServerTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/tool-endpoint-lease/v1", isDirectory: true)

    static var regenerate: Bool {
        ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_TOOL_ENDPOINT_LEASE"] == "1"
    }

    static let token = "00000000-0000-4000-8000-0000000000D1"
    static let bridgePort: UInt16 = 5880

    struct Vector: Sendable {
        let name: String
        let placement: WorkspacePlacement
        let backend: BackendID
        let callbacks: ToolEndpointCallbacks
        let tools: [HostTool]
        let extras: ToolServerLeaseExtras
    }

    static let noop: @Sendable (HostToolCall) async -> HostToolResult = { _ in .text("{}") }

    static let vectors: [Vector] = [
        // A host run whose CLI routes its permission prompt through the endpoint (Claude's shape).
        Vector(
            name: "host-permission-prompt", placement: .host, backend: .claudeCode,
            callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "") }),
            tools: [], extras: ToolServerLeaseExtras()),
        // A containerized run with native approvals and only the edit gate (Codex's shape), with
        // the host's interceptor env.
        Vector(
            name: "container-hook-only", placement: F.container(), backend: .codex,
            callbacks: ToolEndpointCallbacks(preToolUse: { _ in .allow }), tools: [],
            extras: ToolServerLeaseExtras(hookEnv: [
                "ACME_HOOK_URL": "http://127.0.0.1:5880", "ACME_HOOK_TOKEN": token,
            ])),
        // Everything a lease can carry: host tools with roles, risk and long-running, blocked
        // natives, an unattended run, a bridged and a workspace server, a skipped server.
        Vector(
            name: "container-full", placement: F.container(), backend: .claudeCode,
            callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "") }),
            tools: [
                HostTool(
                    name: "host_shell", description: "Run on the host.", approvalGated: true,
                    longRunning: true, risk: .hostExec, handler: noop),
                HostTool(
                    name: "spawn_worker", description: "Spawn a worker.",
                    replacesNative: [.subagentSpawn], handler: noop),
                HostTool(
                    name: "watch", description: "Watch a source.", replacesNative: [.monitor],
                    longRunning: true, handler: noop),
            ],
            extras: ToolServerLeaseExtras(
                blockedNatives: [.askUser], unattended: true,
                servers: [
                    AdvertisedServer(
                        name: "docs",
                        transport: .http(url: "http://127.0.0.1:5880/mcp/bridged/docs", bearerEnv: nil),
                        autoApprove: true),
                    AdvertisedServer(
                        name: "db",
                        transport: .stdio(
                            command: "/bin/sh", args: ["-c", "exec db-mcp"],
                            env: ["DB_SECRET_HOLDER": "s3cret"]),
                        workspace: WorkspaceServerLaunch(
                            command: "db-mcp", args: ["--stdio"], cwd: "/wt",
                            env: ["DB_MODE": "ro"], secretsPresent: true)),
                ],
                skipped: [SkippedServer(name: "figma", reason: "the host bridge is not running")])),
    ]

    static func lease(_ vector: Vector) async throws -> (ToolEndpointLease, UInt16?) {
        let extras = vector.extras
        let server = ToolEndpointServer(
            configuration: ToolServerConfiguration(
                identity: F.identity, guestBridgePort: bridgePort, tokenSource: { token },
                leaseExtras: { _, _ in extras }),
            tools: try HostToolRegistry(vector.tools))
        let lease = try await server.lease(
            F.request(vector.placement, backend: vector.backend), callbacks: vector.callbacks)
        let port = await server.boundLoopbackPort
        await server.stop()
        return (lease, port)
    }

    /// The file a vector pins: the lease and every client rendering of it.
    static func document(_ lease: ToolEndpointLease) -> JSONValue {
        let codex = MCPClientConfig.codexArgs(lease, hostServer: true, exec: false)
        let grok = MCPClientConfig.grokSections(lease)
        return .object([
            "lease": ToolEndpointLeaseCoding.encode(lease),
            "clients": .object([
                "codexHostServerArgs": .array(
                    MCPClientConfig.codexHostServerArgs(lease).map(JSONValue.string)),
                "codexArgs": .object([
                    "args": .array(codex.args.map(JSONValue.string)),
                    "harnessEnv": .object(codex.harnessEnv.mapValues(JSONValue.string)),
                    "warnings": .array(codex.warnings.map(JSONValue.string)),
                ]),
                "grokSections": .object([
                    "sections": .array(grok.sections.map(JSONValue.string)),
                    "harnessEnv": .object(grok.harnessEnv.mapValues(JSONValue.string)),
                ]),
                "acpServers": MCPClientConfig.acpServers(lease),
            ]),
        ])
    }

    static func text(_ lease: ToolEndpointLease, port: UInt16?) -> String {
        var text = document(lease).prettyCanonical + "\n"
        if let port { text = text.replacingOccurrences(of: "127.0.0.1:\(port)", with: "127.0.0.1:PORT") }
        return text
    }

    @Test("every vector matches its corpus file byte for byte", arguments: vectors.map(\.name))
    func vectorMatchesCorpus(_ name: String) async throws {
        let vector = try #require(Self.vectors.first { $0.name == name })
        let (lease, port) = try await Self.lease(vector)
        let actual = Self.text(lease, port: port)
        let file = Self.corpus.appendingPathComponent("\(name).json")
        if Self.regenerate {
            try FileManager.default.createDirectory(at: Self.corpus, withIntermediateDirectories: true)
            try Data(actual.utf8).write(to: file)
        }
        let expected = try String(contentsOf: file, encoding: .utf8)
        #expect(actual == expected)
    }

    @Test("the corpus holds exactly the vectors")
    func corpusFileSet() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path)
            .filter { $0.hasSuffix(".json") }.sorted()
        #expect(files == Self.vectors.map { "\($0.name).json" }.sorted())
    }

    @Test("decoding a corpus lease gives back the same lease", arguments: vectors.map(\.name))
    func roundTrip(_ name: String) async throws {
        let vector = try #require(Self.vectors.first { $0.name == name })
        let (lease, _) = try await Self.lease(vector)
        let decoded = try ToolEndpointLeaseCoding.decode(ToolEndpointLeaseCoding.encode(lease))
        #expect(decoded == lease)
        #expect(decoded.nativeRolesToBlock == lease.nativeRolesToBlock)
    }

    /// The shape an embedding app's own endpoint hands out today, transcribed with the server name
    /// as a parameter: URL `http://127.0.0.1:<port>/mcp`, the MCP document `{"mcpServers":{<name>:
    /// {"headers":{"Authorization":"Bearer <token>"},"type":"http","url":<url>}}}` canonical, the
    /// permission prompt advertised as `approve` / `mcp__<name>__approve`, ungated. The SDK lease
    /// must equal it field for field, so a plugin cannot tell the two endpoints apart.
    @Test("a permission-prompt lease equals the transcribed app-endpoint shape")
    func matchesTranscribedAppShape() async throws {
        let server = ToolEndpointServer(
            configuration: ToolServerConfiguration(
                identity: F.identity, guestBridgePort: Self.bridgePort, tokenSource: { Self.token }))
        let lease = try await server.lease(
            F.request(F.container()),
            callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "") }))
        await server.stop()
        let name = F.identity.serverName
        let url = "http://127.0.0.1:\(Self.bridgePort)/mcp"
        let document = JSONValue.object([
            "mcpServers": .object([
                name: .object([
                    "type": .string("http"), "url": .string(url),
                    "headers": .object(["Authorization": .string("Bearer \(Self.token)")]),
                ])
            ])
        ]).canonicalString()
        let transcribed = ToolEndpointLease(
            token: Self.token, url: url, mcpConfigJSON: document,
            tools: [
                AdvertisedTool(
                    name: "approve", qualifiedName: "mcp__\(name)__approve", approvalGated: false)
            ],
            hookEnv: [:], serverName: name, tokenEnvVar: F.identity.tokenEnvVar)
        #expect(lease == transcribed)
        #expect(
            lease.mcpConfigJSON
                == #"{"mcpServers":{"acme":{"headers":{"Authorization":"Bearer 00000000-0000-4000-8000-0000000000D1"},"type":"http","url":"http://127.0.0.1:5880/mcp"}}}"#)
    }
}
