import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport

@testable import HydrangeaPluginClaude

#if !os(Windows)
/// A2 P11b: the Claude backend as a host with no embedding app builds it (D1 slice 4b) — over an
/// `AgentBackendHost` from a `BackendHostFactory`, with plain `ClaudeHostData` plus a model proxy —
/// running a real child process (a shell script standing in for `claude`, replaying a recorded
/// capture) end to end. The lease, the launch, the proxy and the teardown all go through the host the
/// backend was handed.
@Suite struct ClaudeBackendHostTests {
    private let session = SessionID(rawValue: "claude-host-session")

    /// The host's endpoint: one named server advertising one host tool, recording what it is asked.
    actor Endpoint: HydrangeaToolEndpointPort {
        static let document = #"{"mcpServers":{"host":{"type":"http","url":"http://127.0.0.1:9/mcp"}}}"#
        private(set) var requests: [ToolEndpointRequest] = []
        private(set) var released: [String] = []
        private(set) var ended: [SessionID] = []

        func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
            -> ToolEndpointLease
        {
            requests.append(request)
            return ToolEndpointLease(
                token: "tok-\(requests.count)", url: "http://127.0.0.1:9/mcp",
                mcpConfigJSON: Self.document,
                tools: [AdvertisedTool(name: "run", qualifiedName: "mcp__host__run", approvalGated: false)],
                serverName: "host")
        }
        func release(_ lease: ToolEndpointLease) async { released.append(lease.token) }
        func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async {}
        func endSession(_ session: SessionID) async { ended.append(session) }
    }

    /// The D1 shape: the runtime host is the backend host factory.
    struct Factory: BackendHostFactory {
        let base = FakeRuntimeHost()
        let endpoint = Endpoint()
        func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
            base.approvals(for: session)
        }
        var approvalPolicy: any HydrangeaApprovalPolicy { base.approvalPolicy }
        var credentials: any HydrangeaCredentialPort { base.credentials }
        var workspaces: any HydrangeaWorkspaceExecPort { base.workspaces }
        var toolEndpoint: any HydrangeaToolEndpointPort { endpoint }
        var supervision: any HydrangeaProcessSupervisionPort { base.supervision }
        var editGate: (any HydrangeaEditGatePort)? { base.editGate }
        func makeProcessHost() -> AgentProcessHost { AgentProcessHost() }
    }

    /// A model proxy that points host spawns at a fixed base URL and counts its shutdowns.
    actor Proxy: AgentModelProxy {
        private(set) var sessions: [SessionID?] = []
        private(set) var models: [String?] = []
        private(set) var shutdowns = 0

        func hostSpawnEnvironment(
            _ environment: [String: String], session: SessionID?, model: String?
        ) async throws -> [String: String] {
            sessions.append(session)
            models.append(model)
            return environment.merging(["ANTHROPIC_BASE_URL": "http://127.0.0.1:1"]) { _, new in new }
        }
        func containerSpawnEnvironment(
            _ environment: [String: String], session: SessionID?, model: String?,
            container: String, spec: ContainerSpec
        ) async throws -> [String: String] { environment }
        func shutdown() async { shutdowns += 1 }
    }

    /// Stands in for `claude`: records its argv, the `--mcp-config` document, two environment values
    /// and its stdin, then replays `FAKE_FIXTURE`.
    static let script = """
        #!/bin/sh
        dir="$FAKE_DIR"
        : > "$dir/args"
        prev=""
        for a in "$@"; do
          printf '%s\\n' "$a" >> "$dir/args"
          if [ "$prev" = "--mcp-config" ]; then cat "$a" > "$dir/mcp.json"; fi
          prev="$a"
        done
        printf '%s\\n%s\\n' "$MCP_TOOL_TIMEOUT" "$ANTHROPIC_BASE_URL" > "$dir/env"
        cat > "$dir/stdin"
        cat "$FAKE_FIXTURE"
        """

    static func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // HydrangeaPluginClaudeTests
            .appendingPathComponent("Fixtures/claude/\(name).ndjson")
    }

    private func makeBackend(
        _ factory: Factory, configuration: ClaudeCodeBackend.Configuration = .init(),
        policy: AgentHostPolicy = AgentHostPolicy(), hostData: ClaudeHostData = ClaudeHostData()
    ) -> ClaudeCodeBackend {
        ClaudeCodeBackend(
            configuration: configuration,
            backendHost: AgentBackendHost(
                factory: factory, approvals: factory.approvals(for: session), policy: policy),
            hostData: hostData)
    }

    @Test(.timeLimit(.minutes(1))) func aFactoryBuiltBackendRunsATurnThroughItsHost() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("claude-host-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let script = dir.appendingPathComponent("claude")
        try Self.script.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let factory = Factory()
        let proxy = Proxy()
        let backend = makeBackend(
            factory, configuration: .init(executable: script.path),
            hostData: ClaudeHostData(
                contextWindowArguments: {
                    $0.model == "claude-fable-5-2" ? ["--context-window", "1m"] : []
                },
                preAllowedHostTools: { _ in ["mcp__host__run", "mcp__host__absent"] },
                modelProxy: proxy))
        let run = RunSpec(
            sessionID: session, worktree: dir.path, prompt: AgentInput(text: "say hello"),
            model: "claude-fable-5-2",
            extraEnv: [
                "FAKE_DIR": dir.path, "FAKE_FIXTURE": Self.fixture("01-simple-turn").path,
                // The run's private `--mcp-config` file lands in its Claude config home.
                "CLAUDE_CONFIG_DIR": dir.path,
            ],
            extensions: RunExtensions())

        var kinds: [AgentEvent.Kind] = []
        for try await event in backend.start(run) {
            #expect(event.sessionID == session)
            kinds.append(event.kind)
        }
        let tags = kinds.map(\.tag)
        for expected in ["sessionStarted", "assistantText", "turnCompleted", "runFinished"] {
            #expect(tags.contains(expected), "missing \(expected) in \(tags)")
        }
        guard case .runFinished(let finished) = kinds.last else {
            Issue.record("expected runFinished last, got \(tags)")
            return
        }
        #expect(finished.outcome == .completed)
        #expect(await backend.backendSessionID == "sess-claude-001")

        // One lease for the run, from the factory's endpoint, released at teardown.
        let requests = await factory.endpoint.requests
        #expect(requests.count == 1)
        #expect(requests.first?.sessionID == session)
        #expect(requests.first?.backend == .claudeCode)
        #expect(requests.first?.placement == .host)
        #expect(await factory.endpoint.released == ["tok-1"])

        // The launch: the lease's server names the permission tool, the lease's document travels as a
        // private file, and the host's pre-allowed tools are cut to what the lease advertised.
        let args = try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        func value(after flag: String) -> String? {
            guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else {
                return nil
            }
            return args[index + 1]
        }
        #expect(value(after: "--permission-prompt-tool") == "mcp__host__approve")
        #expect(value(after: "--allowedTools") == "Read,Glob,Grep,mcp__host__run")
        #expect(value(after: "--model") == "claude-fable-5-2")
        #expect(value(after: "--context-window") == "1m")
        #expect(args.contains("--strict-mcp-config"))
        #expect(!args.contains("--disallowedTools"))
        let configPath = try #require(value(after: "--mcp-config"))
        #expect(configPath.hasPrefix(dir.path + "/agent-mcp-"))
        #expect(!fm.fileExists(atPath: configPath))  // unlinked at teardown
        #expect(try String(contentsOf: dir.appendingPathComponent("mcp.json"), encoding: .utf8)
            == Endpoint.document)

        // The child's environment: the pinned MCP tool timeout, and the host's model proxy.
        #expect(try String(contentsOf: dir.appendingPathComponent("env"), encoding: .utf8)
            == "2147483647\nhttp://127.0.0.1:1\n")
        #expect(await proxy.sessions == [session])
        #expect(await proxy.models == ["claude-fable-5-2"])
        // The prompt arrived as one stream-json user message.
        let stdin = try String(contentsOf: dir.appendingPathComponent("stdin"), encoding: .utf8)
        #expect(stdin.contains("say hello"))
        #expect(stdin.filter { $0 == "\n" }.count == 1)

        // Shutdown ends the session's host tools and the proxy.
        await backend.shutdown()
        #expect(await factory.endpoint.ended == [session])
        #expect(await proxy.shutdowns == 1)
    }

    @Test func stepBoundariesFollowTheHostUnlessTheConfigurationSays() {
        let factory = Factory()
        func supports(_ configured: Bool?, host: Bool) -> Bool {
            makeBackend(
                factory, configuration: .init(stepBoundaries: configured),
                policy: AgentHostPolicy(stepBoundaries: host)
            ).supportsStepBoundaries
        }
        #expect(supports(nil, host: true))
        #expect(!supports(nil, host: false))
        #expect(!supports(false, host: true))
        #expect(supports(true, host: false))
        // Read directly, an unset setting is off: the backend, not the configuration, asks the host.
        #expect(ClaudeCodeBackend.Configuration().stepBoundarySetting == nil)
        #expect(!ClaudeCodeBackend.Configuration().stepBoundaries)
    }

    @Test func thePlainResumeRunKeepsTheResumesFieldsAndExtensions() {
        var extensions = RunExtensions()
        extensions[ResumeMarker.self] = 7
        let resume = ResumeSpec(
            sessionID: session, backendSessionID: "native", worktree: "/w", model: "m",
            effort: "high", autoApprove: true, allowHostExec: true, appendSystemPrompt: "sys",
            extensions: extensions)
        let run = ClaudeHostData.plainResumeRun(resume)
        #expect(run.sessionID == session)
        #expect(run.worktree == "/w")
        #expect(run.prompt.parts.isEmpty)
        #expect(run.model == "m" && run.effort == "high")
        #expect(run.autoApprove && run.allowHostExec)
        #expect(run.appendSystemPrompt == "sys")
        #expect(run.extensions[ResumeMarker.self] == 7)
    }

    @Test func thePlainHostDataNamesNoHostTools() {
        let data = ClaudeHostData()
        let run = RunSpec(
            sessionID: session, worktree: "/w", prompt: AgentInput(parts: []), allowHostExec: true,
            extensions: RunExtensions())
        #expect(data.preAllowedHostTools(run).isEmpty)
        #expect(data.preAllowAliases.isEmpty)
        #expect(data.permissionPromptTool == nil)
        #expect(data.hostExecToolName == nil)
        #expect(data.skippableToolNames.isEmpty)
        #expect(data.contextWindowArguments(run).isEmpty)
        #expect(!data.prewarmEnabled())
        #expect(data.mcpConfigFilePrefix == "agent-mcp-")
        #expect(data.stepHookFilePrefix == "agent-step-hook-")
    }
}

private enum ResumeMarker: RunExtensionKey { static let defaultValue = 0 }
#endif
