import Foundation
import Testing

@testable import NucleicCore

@Suite("ClaudeMCPLaunch", .serialized)
struct ClaudeMCPLaunchTests {
    @Test func configIncludesBridgedAndContainerLocalServers() throws {
        let launch = MCPLaunchSpec(
            bridged: [Self.bridgedServer("linear")],
            containerLocal: [
                MCPContainerServer(
                    id: "local-id", name: "local-db", command: "/usr/bin/local-mcp",
                    args: ["--stdio", "two words"], env: ["TOKEN": "secret"]),
                MCPContainerServer(
                    id: "cwd-id", name: "cwd-server", command: "/opt/bin/server",
                    args: ["--flag"], env: ["MODE": "test"],
                    cwd: "/repo/a path/with \"quotes\" and $variables"),
                MCPContainerServer(
                    id: "secret-id", name: "secret-server", command: "/opt/bin/secretive",
                    args: ["--go"], env: ["MODE": "live"], secretEnv: ["API_KEY": "sshh-value"]),
                MCPContainerServer(id: "reserved", name: "nucleic", command: "shadow"),
            ])

        let raw = MCPApprovalServer().mcpConfigJSON(
            host: "192.168.64.1", port: 9099, token: "token", launchSpec: launch)
        let servers = try #require(JSONValue(parsing: raw)["mcpServers"]?.objectValue)

        #expect(Set(servers.keys) == [
            "nucleic", "linear", "local-db", "cwd-server", "secret-server",
        ])
        #expect(servers["nucleic"]?["url"]?.stringValue == "http://192.168.64.1:9099/mcp")
        #expect(
            servers["linear"]?["url"]?.stringValue
                == "http://192.168.64.1:9099/mcp/servers/linear")
        #expect(
            servers["linear"]?["headers"]?["Authorization"]?.stringValue
                == "Bearer token")

        #expect(servers["local-db"]?["type"]?.stringValue == "stdio")
        #expect(servers["local-db"]?["command"]?.stringValue == "/usr/bin/local-mcp")
        #expect(
            servers["local-db"]?["args"]?.arrayValue?.compactMap { $0.stringValue }
                == ["--stdio", "two words"])
        #expect(servers["local-db"]?["env"]?["TOKEN"]?.stringValue == "secret")

        // A `cwd` is carried by the shared `shellLaunch` wrapper rather than a hand-rolled
        // `cd "$0" && exec "$@"` one, so every harness renders the same script.
        #expect(servers["cwd-server"]?["command"]?.stringValue == "/bin/sh")
        #expect(
            servers["cwd-server"]?["args"]?.arrayValue?.compactMap { $0.stringValue } == [
                "-c",
                """
                cd '/repo/a path/with "quotes" and $variables' || exit 127
                exec '/opt/bin/server' '--flag'
                """,
            ])

        // H1: a resolved secret never lands in the document, not even in this private file. The
        // wrapper names the harness variable the backend puts in the agent's own environment. That
        // name ends in a hash of the server name (M4), so it is derived here rather than spelled
        // out — what matters is that the document and the backend agree on it.
        let secretHolder = MCPContainerServer(
            id: "secret-id", name: "secret-server", command: "/opt/bin/secretive"
        ).harnessSecretEnvPrefix + "_API_KEY"
        #expect(!raw.contains("sshh-value"))
        #expect(servers["secret-server"]?["command"]?.stringValue == "/bin/sh")
        #expect(
            servers["secret-server"]?["args"]?.arrayValue?.compactMap { $0.stringValue } == [
                "-c",
                """
                export API_KEY="$\(secretHolder)"
                exec '/opt/bin/secretive' '--go'
                """,
            ])
        #expect(servers["secret-server"]?["env"]?.objectValue?.keys.sorted() == ["MODE"])
    }

    @Test func bridgedServersArePreAllowedButContainerLocalServersAreNot() async throws {
        let sessionUUID = UUID()
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-mcp-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let capturedArguments = temp.appendingPathComponent("arguments.txt")
        let capturedDocument = temp.appendingPathComponent("document.json")
        let capturedMode = temp.appendingPathComponent("mode.txt")
        let executable = temp.appendingPathComponent("fake-claude")
        try #"""
            #!/bin/sh
            IFS= read -r _
            printf '%s\n' "$@" > "$ARG_CAPTURE"
            prev=
            for a in "$@"; do
              if [ "$prev" = "--mcp-config" ]; then CFG=$a; fi
              prev=$a
            done
            if [ -n "$CFG" ] && [ -f "$CFG" ]; then
              cp "$CFG" "$DOC_CAPTURE"
              (stat -f '%Lp' "$CFG" 2>/dev/null || stat -c '%a' "$CFG" 2>/dev/null) > "$MODE_CAPTURE"
            fi
            printf '%s\n' '{"type":"system","subtype":"init","cwd":"/tmp","session_id":"backend-session","tools":[],"model":"test","mcp_servers":[{"name":"nucleic","status":"connected"},{"name":"bridge","status":"connected"},{"name":"local","status":"failed","error":"ENOENT"},{"name":"pending","status":"pending"},{"name":"auth","status":"needs-auth"},{"name":"not-configured","status":"connected"}]}'
            printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"duration_ms":1,"result":"ok","session_id":"backend-session","usage":{"input_tokens":1,"output_tokens":1}}'
            """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let launch = MCPLaunchSpec(
            bridged: [Self.bridgedServer("bridge"), Self.bridgedServer("auth")],
            containerLocal: [
                MCPContainerServer(id: "local", name: "local", command: "local-mcp"),
                MCPContainerServer(id: "pending", name: "pending", command: "pending-mcp"),
            ])
        await MCPContainerStatusBoard.shared.clear(sessionID: sessionUUID)
        // A bridged server is only reachable through a registered bridge, and the backend refuses to
        // advertise one it could not register (M5) — so the run needs a bridge installed to be the
        // "servers were wired up" case this test is about.
        MCPBridgeLocator.install(StubMCPBridge())
        // The locator is process-wide, so the stub would otherwise stay installed for whatever runs
        // after this test and quietly decide *its* registration outcome too.
        defer { MCPBridgeLocator.uninstall() }

        let backend = ClaudeCodeBackend(
            configuration: .init(executable: executable.path, closeStdinAfterPrompt: true))
        let run = RunSpec(
            sessionID: SessionID(rawValue: sessionUUID.uuidString), worktree: temp.path,
            prompt: AgentInput(text: "test"), mcp: launch,
            extraEnv: [
                "ARG_CAPTURE": capturedArguments.path,
                "DOC_CAPTURE": capturedDocument.path,
                "MODE_CAPTURE": capturedMode.path,
                "CLAUDE_CONFIG_DIR": temp.path,
            ])
        for try await _ in backend.start(run) {}
        await backend.shutdown()

        let arguments = try String(contentsOf: capturedArguments, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        let allowedIndex = try #require(arguments.firstIndex(of: "--allowedTools"))
        let allowed = Set(arguments[allowedIndex + 1].split(separator: ",").map(String.init))
        #expect(allowed.contains("mcp__bridge"))
        #expect(allowed.contains("mcp__auth"))
        #expect(!allowed.contains("mcp__local"))
        #expect(!allowed.contains("mcp__pending"))

        // H1: the document carries this run's bearer token, so it travels as a private file rather
        // than as an argv token every local process can read out of `/proc/<pid>/cmdline`.
        let configIndex = try #require(arguments.firstIndex(of: "--mcp-config"))
        let configPath = arguments[configIndex + 1]
        #expect(configPath.hasPrefix(temp.path + "/nucleic-mcp-"))
        #expect(configPath.hasSuffix(".json"))
        #expect(
            try String(contentsOf: capturedMode, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines) == "600")
        let document = try String(contentsOf: capturedDocument, encoding: .utf8)
        let documentServers = try #require(JSONValue(parsing: document)["mcpServers"]?.objectValue)
        #expect(Set(documentServers.keys) == ["nucleic", "bridge", "auth", "local", "pending"])
        // M6: and the *name* of that file is not derived from the token it contains. The directory
        // is readable by anything running as the user, so a token-derived filename would hand out a
        // prefix of the bearer secret to a process that cannot open the file itself.
        let bearer = try #require(
            documentServers["bridge"]?["headers"]?["Authorization"]?.stringValue)
            .replacingOccurrences(of: "Bearer ", with: "")
        #expect(bearer.count >= 16)
        let filename = (configPath as NSString).lastPathComponent
        #expect(!filename.contains(bearer.prefix(8)))
        // …and it does not outlive the token it names.
        #expect(!FileManager.default.fileExists(atPath: configPath))

        let statuses = await MCPContainerStatusBoard.shared.statuses()
            .filter { $0.attachedSessionIDs == [sessionUUID] }
        let byName = Dictionary(uniqueKeysWithValues: statuses.map { ($0.name, $0) })
        #expect(byName["bridge"]?.state == .running)
        #expect(byName["bridge"]?.lastError == nil)
        #expect(byName["local"]?.state == .failed)
        #expect(byName["local"]?.lastError == "ENOENT")
        #expect(byName["pending"]?.state == .starting)
        #expect(byName["pending"]?.lastError == nil)
        #expect(byName["auth"]?.state == .failed)
        #expect(byName["auth"]?.lastError == "needs-auth")
        #expect(byName["not-configured"] == nil)
        #expect(byName["nucleic"] == nil)
        await MCPContainerStatusBoard.shared.clear(sessionID: sessionUUID)
    }

    @Test func resumeAndForkPreserveTheMCPLaunchSpec() {
        let launch = MCPLaunchSpec(
            bridged: [Self.bridgedServer("bridge")],
            containerLocal: [MCPContainerServer(
                id: "local", name: "local", command: "local-mcp")])
        let resume = ResumeSpec(
            sessionID: SessionID.generate(), backendSessionID: "backend-session",
            worktree: "/repo", fork: true, mcp: launch)

        #expect(ClaudeCodeBackend.runSpec(forResume: resume).mcp == launch)
    }

    @Test func statusBoardUpsertsBySessionAndName() async {
        let sessionUUID = UUID()
        let board = MCPContainerStatusBoard()
        await board.report(
            sessionID: sessionUUID, containerName: "sandbox",
            servers: [MCPContainerServerReport(name: "db", serverID: "db-id", state: .starting)])
        await board.report(
            sessionID: sessionUUID, containerName: "sandbox",
            servers: [MCPContainerServerReport(name: "db", serverID: "db-id", state: .running)])

        let statuses = await board.statuses()
        #expect(statuses.count == 1)
        #expect(statuses[0].id == "db#\(sessionUUID.uuidString)")
        // The registry id the launch spec carried, not the display name Claude echoed back.
        #expect(statuses[0].serverID == "db-id")
        #expect(statuses[0].placement == .container)
        #expect(statuses[0].state == .running)
        #expect(statuses[0].attachedSessionIDs == [sessionUUID])
        #expect(statuses[0].containerName == "sandbox")

        await board.clear(sessionID: sessionUUID)
        #expect(await board.statuses().isEmpty)
    }

    /// M5 — a bridged server is only reachable because a registration put it on a virtual path of
    /// the approval server. With no bridge installed (or a session whose id is not a UUID) those
    /// paths do not exist, so the run must leave the server out of the config document and the
    /// pre-allow list rather than hand the agent tools whose every call 404s.
    @Test func serversThatCouldNotBeRegisteredAreNotAdvertised() async {
        let launch = MCPLaunchSpec(
            bridged: [Self.bridgedServer("bridge")],
            containerLocal: [MCPContainerServer(id: "local", name: "local", command: "local-mcp")])
        let backend = ClaudeCodeBackend()
        let server = MCPApprovalServer()

        let noBridge = await backend.registerNucleicTools(
            on: server, token: "token",
            run: RunSpec(
                sessionID: SessionID(rawValue: UUID().uuidString), worktree: "/repo",
                prompt: AgentInput(text: "x"), mcp: launch),
            bridge: nil)
        #expect(noBridge.registered.isEmpty)
        #expect(noBridge.skippedNames == ["bridge"])
        #expect(noBridge.advertised(in: launch)?.bridged.isEmpty == true)
        // Only the bridged half is unreachable; Claude launches the stdio servers itself.
        #expect(noBridge.advertised(in: launch)?.containerLocal.map(\.name) == ["local"])

        let noUUID = await backend.registerNucleicTools(
            on: server, token: "token-2",
            run: RunSpec(
                sessionID: SessionID(rawValue: "not-a-uuid"), worktree: "/repo",
                prompt: AgentInput(text: "x"), mcp: launch),
            bridge: StubMCPBridge())
        #expect(noUUID.skippedNames == ["bridge"])
        #expect(noUUID.advertised(in: launch)?.bridged.isEmpty == true)

        let wired = await backend.registerNucleicTools(
            on: server, token: "token-3",
            run: RunSpec(
                sessionID: SessionID(rawValue: UUID().uuidString), worktree: "/repo",
                prompt: AgentInput(text: "x"), mcp: launch),
            bridge: StubMCPBridge())
        #expect(wired.skipped.isEmpty)
        #expect(wired.advertised(in: launch)?.bridged.map(\.name) == ["bridge"])
        await backend.shutdown()
    }

    /// Status rows are keyed by the server's registry id, so the reports synthesized from Claude's
    /// `init` line have to carry it rather than leaving Settings to key by display name.
    @Test func initStatusReportsCarryTheRegistryServerID() throws {
        let launch = MCPLaunchSpec(
            bridged: [Self.bridgedServer("bridge")],
            containerLocal: [MCPContainerServer(id: "local-id", name: "local", command: "x")])
        let line = Data(#"""
            {"type":"system","subtype":"init","mcp_servers":[{"name":"bridge","status":"connected"},{"name":"local","status":"connected"},{"name":"nucleic","status":"connected"}]}
            """#.utf8)

        let reports = try #require(
            ClaudeCodeBackend.mcpServerReports(fromInitLine: line, launchSpec: launch))
        let byName = Dictionary(uniqueKeysWithValues: reports.map { ($0.name, $0) })
        #expect(byName["bridge"]?.serverID == "bridge-id")
        #expect(byName["local"]?.serverID == "local-id")
        #expect(byName["nucleic"] == nil)
    }

    /// H7: the bridge keys stdio instances by project, so the scope a run registers under decides
    /// whether two projects share one child process. Reading the project off the servers only worked
    /// for project-scoped imports — a run whose servers are all global handed the bridge a nil
    /// project, and every project's session then shared one instance. The project now comes from the
    /// run's own resolved spec.
    @Test func bridgeScopeCarriesTheRunsProjectNotTheServersProject() async throws {
        let recorder = ScopeRecordingBridge()
        let approvalServer = MCPApprovalServer()
        _ = try await approvalServer.start()
        defer { Task { await approvalServer.stop() } }
        let backend = ClaudeCodeBackend(configuration: .init(executable: "/usr/bin/true"))

        // One global server definition, shared by both runs: nothing about it names a project.
        let server = Self.bridgedServer("linear")
        #expect(server.config.projectID == nil)
        let projectA = UUID()
        let projectB = UUID()

        func run(project: UUID, token: String) async {
            let spec = RunSpec(
                sessionID: SessionID(rawValue: UUID().uuidString), worktree: "/tmp/w",
                prompt: AgentInput(text: "test"),
                mcp: MCPLaunchSpec(
                    bridged: [server], containerLocal: [], projectID: project))
            await backend.registerNucleicTools(
                on: approvalServer, token: token, run: spec, bridge: recorder,
                bridgedApproval: { _ in .allow })
        }
        await run(project: projectA, token: "token-a")
        await run(project: projectB, token: "token-b")

        let scopes = await recorder.scopes
        #expect(scopes.count == 2)
        #expect(scopes.map(\.projectID) == [projectA, projectB])
        // Which is what keeps the two runs off one another's stdio child: the bridge's instance key
        // is derived from exactly this field.
        #expect(scopes[0].projectID != scopes[1].projectID)
        #expect(Set(scopes.map(\.sessionID)).count == 2)
    }

    /// H4/M4: the harness environment is flat, so the variable a secret travels in has to be unique
    /// per server. Folding the name to a shell identifier is not enough on its own — these pairs all
    /// fold to the same string — so the prefix carries a hash of the *unfolded* name.
    @Test func harnessSecretPrefixesSurviveNameFolding() {
        func prefix(_ name: String) -> String {
            MCPContainerServer(id: name, name: name, command: "/bin/true").harnessSecretEnvPrefix
        }
        for (left, right) in [("github-api", "github_api"), ("A-B", "A_B"), ("a.b", "a b")] {
            #expect(prefix(left) != prefix(right), "\(left) vs \(right)")
        }
        // Same name, same prefix: the holder has to be reproducible or the wrapper script would
        // export a variable the backend never set.
        #expect(prefix("github-api") == prefix("github-api"))
        #expect(prefix("github-api").hasPrefix("NUCLEIC_MCP_SECRET_GITHUB_API_"))
    }

    /// The launch document and the harness environment have to agree: every `$VAR` the wrapper
    /// script exports must be a key the backend actually puts in the agent's environment, and two
    /// servers must not both claim one.
    @Test func harnessEnvironmentCoversEveryWrapperReferenceWithoutCollisions() throws {
        let servers = [
            MCPContainerServer(
                id: "a", name: "github-api", command: "/opt/a",
                secretEnv: ["TOKEN": "value-a"]),
            MCPContainerServer(
                id: "b", name: "github_api", command: "/opt/b",
                secretEnv: ["TOKEN": "value-b"]),
        ]
        var merge = MCPHarnessEnvMerge()
        for server in servers { merge.add(server.harnessLaunch().harnessEnv, server: server.name) }
        #expect(merge.warnings.isEmpty)
        #expect(merge.env.count == 2)
        #expect(Set(merge.env.values) == ["value-a", "value-b"])

        let raw = MCPApprovalServer().mcpConfigJSON(
            host: "127.0.0.1", port: 9099, token: "token",
            launchSpec: MCPLaunchSpec(bridged: [], containerLocal: servers))
        #expect(!raw.contains("value-a"))
        #expect(!raw.contains("value-b"))
        let document = try #require(JSONValue(parsing: raw)["mcpServers"]?.objectValue)
        for server in servers {
            let args = try #require(document[server.name]?["args"]?.arrayValue?
                .compactMap { $0.stringValue })
            let script = try #require(args.last)
            let holder = "\(server.harnessSecretEnvPrefix)_TOKEN"
            #expect(script.contains("export TOKEN=\"$\(holder)\""))
            #expect(merge.env[holder] != nil)
        }
    }

    private static func bridgedServer(_ name: String) -> MCPBridgedServer {
        MCPBridgedServer(config: MCPServerConfig(
            id: "\(name)-id", name: name, source: .nucleic,
            transport: .http(url: URL(string: "https://example.com/\(name)")!, headers: [:])))
    }
}

/// A stub that also remembers the scope each registration arrived under. `reactivate` is the hook:
/// every non-empty `registerBridgedServers` calls it to clear any retirement left by a previous run.
private actor ScopeRecordingBridge: MCPBridgeProviding {
    private(set) var scopes: [MCPBridgeScope] = []

    func reactivate(scope: MCPBridgeScope) async { scopes.append(scope) }
    func initialize(server: MCPServerConfig, scope: MCPBridgeScope) async throws -> MCPServerInfo {
        MCPServerInfo(name: server.name, protocolVersion: "2025-06-18", capabilities: .object([:]))
    }
    func listTools(server: MCPServerConfig, scope: MCPBridgeScope) async throws
        -> [MCPToolDefinition]
    { [] }
    func callTool(
        server: MCPServerConfig, scope: MCPBridgeScope, name: String, arguments: JSONValue?
    ) async throws -> JSONValue { .object([:]) }
    func forward(
        server: MCPServerConfig, scope: MCPBridgeScope, method: String, params: JSONValue?
    ) async throws -> JSONValue { .object([:]) }
    func detach(scope: MCPBridgeScope) async {}
    func stop(serverID: String) async {}
    func statuses() async -> [MCPServerStatus] { [] }
    func probe(config: MCPServerConfig) async throws -> (MCPServerInfo, [MCPToolDefinition]) {
        (
            MCPServerInfo(name: config.name, protocolVersion: "2025-06-18", capabilities: .object([:])),
            []
        )
    }
    func restart(serverID: String) async {}
    func shutdownAll() async {}
}

/// Enough of `MCPBridgeProviding` to make a registration succeed; no test here drives a call
/// through it.
private struct StubMCPBridge: MCPBridgeProviding {
    func initialize(server: MCPServerConfig, scope: MCPBridgeScope) async throws -> MCPServerInfo {
        MCPServerInfo(name: server.name, protocolVersion: "2025-06-18", capabilities: .object([:]))
    }
    func listTools(server: MCPServerConfig, scope: MCPBridgeScope) async throws
        -> [MCPToolDefinition]
    { [] }
    func callTool(
        server: MCPServerConfig, scope: MCPBridgeScope, name: String, arguments: JSONValue?
    ) async throws -> JSONValue { .object([:]) }
    func forward(
        server: MCPServerConfig, scope: MCPBridgeScope, method: String, params: JSONValue?
    ) async throws -> JSONValue { .object([:]) }
    func detach(scope: MCPBridgeScope) async {}
    func stop(serverID: String) async {}
    func statuses() async -> [MCPServerStatus] { [] }
    func probe(config: MCPServerConfig) async throws -> (MCPServerInfo, [MCPToolDefinition]) {
        (
            MCPServerInfo(name: config.name, protocolVersion: "2025-06-18", capabilities: .object([:])),
            []
        )
    }
    func restart(serverID: String) async {}
    func shutdownAll() async {}
}
