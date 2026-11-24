import Foundation
import HydrangeaTestSupport
import Testing

@testable import NucleicCore

/// Nucleic's runtime-port adapters against the SDK's shared contract (`RuntimePortContract`, the
/// same checks `FakeRuntimeHost` passes in `HydrangeaRuntimeTests`): every concern on its own, then
/// the composed `NucleicRuntimeHost`. Each concern also gets the checks that only the real service
/// can answer (a real process, a real HTTP request to the leased server, a real arbiter).
@Suite("Nucleic runtime-host contract")
struct NucleicRuntimeHostContractTests {
    private let session = SessionID(rawValue: "runtime-host-session")

    private static let containerSpec = ContainerSpec(
        name: "runtime-host-container", image: "image", mounts: [], workdir: "/w", env: [:],
        idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/writable",
        role: .sessionContainer)

    // MARK: Approvals

    @Test func approvalCoordinatorMeetsTheBrokerContract() async {
        #expect(await RuntimePortContract.checkApprovalBroker { ApprovalCoordinator() } == [])
    }

    /// The port's auto-approve rule, fed by the adapter, agrees with Nucleic's own rule call for
    /// call, including the content-gated publish and the explicit-decision tools.
    @Test func policyAdapterAgreesWithNucleicApprovalPolicy() {
        let adapter = NucleicApprovalPolicyAdapter()
        let calls: [(String, JSONValue)] = [
            ("Read", .object(["file_path": .string("/repo/a.swift")])),
            ("Bash", .object(["command": .string("ls -la")])),
            ("Bash", .object(["command": .string("git push origin main")])),
            ("Bash", .object(["command": .string("rm -rf /")])),
            (AskUserQuestion.toolName, .object([:])),
            ("SomeUnknownTool", .null),
        ]
        for (toolName, input) in calls {
            let risk = RiskClassifier.classify(toolName: toolName, input: input)
            #expect(adapter.risk(toolName: toolName, input: input) == risk)
            for autoApprove in [false, true] {
                let expected = NucleicApprovalPolicy.shouldAutoApprove(
                    autoApprove: autoApprove, risk: risk,
                    requiresExplicitUserDecision: NucleicApprovalPolicy.requiresExplicitUserDecision(
                        toolName: toolName, input: input))
                #expect(
                    adapter.shouldAutoApprove(autoApprove: autoApprove, toolName: toolName, input: input)
                        == expected, "\(toolName) \(input) auto=\(autoApprove)")
            }
        }
    }

    @Test func brokersAreCreatedPerSessionAndDiscardable() async {
        let brokers = NucleicApprovalBrokers()
        let a = SessionID(rawValue: "a")
        let b = SessionID(rawValue: "b")
        #expect(brokers.broker(for: a) === brokers.broker(for: a))
        #expect(brokers.broker(for: a) !== brokers.broker(for: b))
        #expect(brokers.sessionCount == 2)
        brokers.discard(a)
        #expect(brokers.sessionCount == 1)
    }

    // MARK: Credentials

    private func credentialPort(_ seed: CredentialContractSeed) -> NucleicCredentialPort {
        NucleicCredentialPort(
            sources: .init(
                claudeAccessToken: { seed.claudeToken }, codexPlan: { seed.codexPlan },
                hostAnthropicAPIKey: { nil }))
    }

    @Test func credentialPortMeetsTheContract() async {
        let failures = await RuntimePortContract.checkCredentials { credentialPort($0) }
        #expect(failures == [])
    }

    /// The env is exactly what `SessionController.preparedContainerSpec` and the Claude host launch
    /// merge: the access token under `CLAUDE_CODE_OAUTH_TOKEN`, nothing for an API-key run or a
    /// signed-out one, and nothing for a backend whose env the session controller still owns.
    @Test func credentialPortBuildsTheEnvironmentTheClaudeLaunchMerges() async throws {
        let spec = Self.containerSpec
        func port(
            host key: String? = nil, token: String? = "tok",
            prepared: ClaudeCredentialBroker.Preparation, proxied: Bool = false
        ) -> NucleicCredentialPort {
            NucleicCredentialPort(
                sources: .init(
                    claudeAccessToken: { token }, prepareClaudeContainer: { _ in prepared },
                    codexPlan: { nil }, hostAnthropicAPIKey: { key },
                    claudeContainerLoginProxied: { proxied }))
        }

        let host = try await port(prepared: .ready(accessToken: nil))
            .agentEnvironment(for: .claudeCode, placement: .host)
        #expect(host == ["CLAUDE_CODE_OAUTH_TOKEN": "tok"])
        let apiKey = try await port(host: "sk-ant", prepared: .ready(accessToken: nil))
            .agentEnvironment(for: .claudeCode, placement: .host)
        #expect(apiKey.isEmpty)
        let blankKey = try await port(host: "  ", prepared: .ready(accessToken: nil))
            .agentEnvironment(for: .claudeCode, placement: .host)
        #expect(blankKey == ["CLAUDE_CODE_OAUTH_TOKEN": "tok"])
        let signedOut = try await port(token: nil, prepared: .ready(accessToken: nil))
            .agentEnvironment(for: .claudeCode, placement: .host)
        #expect(signedOut.isEmpty)

        let cases: [(ClaudeCredentialBroker.Preparation, [String: String])] = [
            (.ready(accessToken: "ready"), ["CLAUDE_CODE_OAUTH_TOKEN": "ready"]),
            (.ready(accessToken: nil), [:]),
            (.refreshed(accessToken: "fresh"), ["CLAUDE_CODE_OAUTH_TOKEN": "fresh"]),
            (.loginRequired("sign in"), [:]),
            (.unavailable("no home"), [:]),
        ]
        // With the container login not proxied (the lever off) the port stages the token, as before
        // E1; with it proxied (E1's decided rule) a Claude container's environment carries no
        // Claude subscription credential, whatever the preparation handed out.
        for (preparation, expected) in cases {
            let env = try await port(prepared: preparation, proxied: false)
                .agentEnvironment(for: .claudeCode, placement: .container(spec))
            #expect(env == expected, "\(preparation)")
            let proxiedEnv = try await port(prepared: preparation, proxied: true)
                .agentEnvironment(for: .claudeCode, placement: .container(spec))
            #expect(proxiedEnv.isEmpty, "\(preparation)")
        }
        let codex = try await port(prepared: .ready(accessToken: "x"))
            .agentEnvironment(for: .codex, placement: .container(spec))
        #expect(codex.isEmpty)
    }

    // MARK: Workspace exec

    @Test func workspaceExecMeetsTheContractOnTheHost() async {
        let failures = await RuntimePortContract.checkWorkspaceExec(
            { NucleicWorkspaceExec(containerManager: nil, endpoint: nil) },
            runsRealProcesses: true)
        #expect(failures == [])
    }

    @Test func aContainerWithoutASandboxServiceFailsAsASpawnFailure() async {
        let port = NucleicWorkspaceExec(containerManager: nil, endpoint: nil)
        do {
            _ = try await port.prepare(
                .container(Self.containerSpec), session: session, endpoint: nil)
            Issue.record("prepare should have thrown")
        } catch let error as BackendError {
            guard case .spawnFailed = error else {
                Issue.record("expected spawnFailed, got \(error)")
                return
            }
        } catch {
            Issue.record("expected BackendError, got \(error)")
        }
    }

    // MARK: Tool endpoint

    @Test func toolEndpointMeetsTheContract() async {
        let failures = await RuntimePortContract.checkToolEndpoint {
            NucleicToolEndpoint(registry: ApprovalServerRegistry())
        }
        #expect(failures == [])
    }

    private func mcpPost(
        url: String, path: String? = nil, body: JSONValue, token: String
    ) async throws -> (status: Int, body: JSONValue?) {
        var request = URLRequest(url: URL(string: path.map { url.replacingOccurrences(of: "/mcp", with: $0) } ?? url)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try body.encodedData()
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, try? JSONValue(parsing: data))
    }

    private actor Seen {
        var shell: [ShellObservation] = []
        func add(_ observations: [ShellObservation]) { shell += observations }
    }

    /// The leased endpoint is a real `MCPApprovalServer`: the permission prompt, the pre-tool-use
    /// gate and the shell-event report each reach the callback registered at `lease`, the lease's
    /// advertised tools match what the server lists, and `release` retires the token.
    @Test func aHostLeaseServesTheBackendsCallbacksOverRealHTTP() async throws {
        let endpoint = NucleicToolEndpoint(registry: ApprovalServerRegistry())
        let seen = Seen()
        let lease = try await endpoint.lease(
            ToolEndpointRequest(
                sessionID: session, backend: .claudeCode, placement: .host,
                grants: PlatformToolGrants(), extensions: RunExtensions()),
            callbacks: ToolEndpointCallbacks(
                permissionPrompt: { call in
                    call.toolName == "Bash"
                        ? .deny(message: "no shell") : .allow(updatedInput: call.input)
                },
                preToolUse: { call in
                    call.toolName == "apply_patch" ? .deny(reason: "held") : .allow
                },
                shellObserved: { await seen.add($0) }))

        #expect(lease.url.hasPrefix("http://127.0.0.1:"))
        #expect(lease.url.hasSuffix("/mcp"))
        #expect(lease.mcpConfigJSON.contains(lease.token))
        #expect(lease.mcpConfigJSON.contains(lease.url))
        #expect(lease.tools.map(\.name) == ["approve"])
        #expect(lease.tools.map(\.qualifiedName) == [MCPApprovalServer.qualifiedToolName])

        let listed = try await mcpPost(
            url: lease.url, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            token: lease.token)
        let served = (listed.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(served == lease.tools.map(\.name))

        func approve(_ tool: String) async throws -> String? {
            let reply = try await mcpPost(
                url: lease.url,
                body: [
                    "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                    "params": [
                        "name": "approve",
                        "arguments": ["tool_name": .string(tool), "input": ["x": 1]],
                    ],
                ], token: lease.token)
            return reply.body?["result"]?["content"]?[0]?["text"]?.stringValue
        }
        #expect(try await approve("Read") == #"{"behavior":"allow","updatedInput":{"x":1}}"#)
        #expect(try await approve("Bash") == #"{"behavior":"deny","message":"no shell"}"#)

        let gate = try await mcpPost(
            url: lease.url, path: MCPApprovalServer.preToolUsePath,
            body: ["tool_name": "apply_patch", "tool_input": [:], "tool_use_id": "t1"],
            token: lease.token)
        #expect(gate.body?["decision"]?.stringValue == "deny")
        #expect(gate.body?["reason"]?.stringValue == "held")
        let open = try await mcpPost(
            url: lease.url, path: MCPApprovalServer.preToolUsePath,
            body: ["tool_name": "Bash", "tool_input": [:]], token: lease.token)
        #expect(open.body?["decision"]?.stringValue == "allow")

        let report = try await mcpPost(
            url: lease.url, path: MCPApprovalServer.shellEventPath,
            body: [
                "type": "shell-batch", "sessionId": "s1", "shellId": "sh1",
                "events": [["kind": "cd", "from": "/a", "to": "/b"]],
            ], token: lease.token)
        #expect(report.status == 202)
        var tries = 0
        while await seen.shell.isEmpty && tries < 200 {
            try await Task.sleep(for: .milliseconds(10))
            tries += 1
        }
        let observed = await seen.shell.compactMap { $0.shellReportCall() }
        #expect(observed.map(\.kind) == [.cd(from: "/a", to: "/b")])
        #expect(observed.first?.sessionID == "s1")

        await endpoint.release(lease)
        // A host lease owns its server, so release stops the listener: the request is refused at
        // connect. (On a shared registry server it would reach the server and be a 401.)
        let afterRelease = try? await mcpPost(
            url: lease.url, body: ["jsonrpc": "2.0", "id": 3, "method": "tools/list"],
            token: lease.token)
        #expect(afterRelease == nil || afterRelease?.status == 401)
        #expect(await endpoint.activeLeaseCount == 0)
    }

    private actor Latch {
        private var on = false
        func trip() { on = true }
        func isTripped() -> Bool { on }
    }

    /// Skipping through a lease abandons the wait on the leased server's stuck host exec, exactly as
    /// the backend's own `skipToolCall` does; a call that is not a host/VM exec is ignored.
    @Test func skipToolCallAbandonsAStuckHostExecThroughTheLease() async throws {
        let endpoint = NucleicToolEndpoint(registry: ApprovalServerRegistry())
        let lease = try await endpoint.lease(
            ToolEndpointRequest(
                sessionID: session, backend: .claudeCode, placement: .host,
                grants: PlatformToolGrants(), extensions: RunExtensions()),
            callbacks: ToolEndpointCallbacks(permissionPrompt: { _ in .deny(message: "n/a") }))
        let server = try #require(await endpoint.server(forToken: lease.token))
        let started = Latch()
        await server.registerHostExec(token: lease.token) { _ in
            await started.trip()
            try? await Task.sleep(for: .seconds(60))  // a stuck host command
            return .ran(exitCode: 0, stdout: "finished late", stderr: "")
        }
        let response = Task {
            try await mcpPost(
                url: lease.url,
                body: [
                    "jsonrpc": "2.0", "id": 9, "method": "tools/call",
                    "params": [
                        "name": "host_exec",
                        "arguments": ["command": "sleep 999", "reason": "needs the host toolchain"],
                    ],
                ], token: lease.token)
        }
        var tries = 0
        while !(await started.isTripped()) && tries < 500 {
            try await Task.sleep(for: .milliseconds(10))
            tries += 1
        }
        #expect(await started.isTripped())

        // Not a skippable tool: nothing happens, the call stays parked.
        await endpoint.skipToolCall(
            lease,
            call: ToolCall(
                toolCallID: "t0", name: "Read", input: .object(["command": .string("sleep 999")])))
        await endpoint.skipToolCall(
            lease,
            call: ToolCall(
                toolCallID: "t1", name: MCPApprovalServer.qualifiedHostExecToolName,
                input: .object(["command": .string("sleep 999")])))

        let call = try await response.value
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text?.contains("skipped this call") == true)
        #expect(text?.contains("finished late") != true)
        await endpoint.release(lease)
    }

    // MARK: Process supervision

    @Test func processSupervisionMeetsTheContract() async {
        let supervision = NucleicProcessSupervision()
        let failures = await RuntimePortContract.checkProcessSupervision(
            { supervision }, deliversSignals: true)
        #expect(failures == [])
        #expect(supervision.activeCount == 0)
    }

    // MARK: Edit gate

    @MainActor
    private final class ContractArbiter: ConflictArbiter {
        var held: Set<String>
        var outOfScope: Set<String>
        var forced: ArbitrationOutcome?
        private(set) var gitOps: [[String]] = []
        private(set) var ghOps: [[String]] = []
        private(set) var commands: [MCPApprovalServer.CommandReportCall] = []
        private(set) var shellCalls: [[MCPApprovalServer.ShellReportCall]] = []

        init(held: Set<String> = [], outOfScope: Set<String> = []) {
            self.held = held
            self.outOfScope = outOfScope
        }

        func arbitrate(
            sessionID: SessionID, task: String, files: [String], toolUseID: String?
        ) async -> ArbitrationOutcome {
            if let forced { return forced }
            return ArbitrationOutcome(files.contains(where: held.contains) ? .cancelled : .noConflict)
        }
        func projectMisrouteTarget(sessionID: SessionID, paths: [String]) async -> ProjectMisrouteMatch? {
            guard let path = paths.first(where: outOfScope.contains) else { return nil }
            return ProjectMisrouteMatch(
                targetProjectID: ProjectID(rawValue: "other"), targetProjectName: "Other",
                targetRoot: "/contract/other-project", evidencePath: path)
        }
        func observeGitOp(sessionID: SessionID, argv: [String], exitCode: Int) async {
            gitOps.append(argv)
        }
        func observeGhOp(sessionID: SessionID, argv: [String], exitCode: Int) async {
            ghOps.append(argv)
        }
        func observeCommand(sessionID: SessionID, call: MCPApprovalServer.CommandReportCall) async {
            commands.append(call)
        }
        func observeShellEvents(
            sessionID: SessionID, calls: [MCPApprovalServer.ShellReportCall]
        ) async {
            shellCalls.append(calls)
        }
        func beginHostCommand(sessionID: SessionID, command: String, override: Bool) async
            -> HostCommandClearance
        { .clear }
        func endHostCommand(sessionID: SessionID) async {}
        func enqueueHostCommandWait(sessionID: SessionID, command: String) async {}
        func claimQueuedHostCommand(sessionID: SessionID, command: String) async
            -> HostCommandClearance
        { .clear }
        func dequeueHostCommandWait(sessionID: SessionID) async {}
    }

    /// The coordinator holds its arbiter weakly, so the factory parks each one here.
    private final class ArbiterKeeper: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [AnyObject] = []
        func keep(_ object: AnyObject) { lock.withLock { kept.append(object) } }
    }

    @Test func conflictCoordinatorMeetsTheEditGateContract() async {
        let keeper = ArbiterKeeper()
        let failures = await RuntimePortContract.checkEditGate { scenario in
            let arbiter = await ContractArbiter(
                held: Set(scenario.heldFiles), outOfScope: Set(scenario.outOfScope))
            let coordinator = ConflictCoordinator()
            await coordinator.setArbiter(arbiter)
            keeper.keep(arbiter)
            return coordinator
        }
        #expect(failures == [])
    }

    /// With no arbiter attached the gate is open: nothing is held and nothing is out of scope.
    @Test func aCoordinatorWithoutAnArbiterFailsOpen() async {
        let gate: any HydrangeaEditGatePort = ConflictCoordinator()
        #expect(await gate.clearEdit(session: session, task: "t", files: ["/a"], toolCallID: nil) == .clear)
        #expect(await gate.clearShellWrites(session: session, command: "touch /a", workdir: "/", toolCallID: nil) == .clear)
        #expect(await gate.checkScope(session: session, paths: ["/a"]) == nil)
    }

    /// The generic clearance carries the agent-facing texts the backends' own edit gates give today.
    @MainActor
    @Test func clearanceMapsTheArbitrationOutcomesTheBackendsMap() async {
        let arbiter = ContractArbiter()
        let coordinator = ConflictCoordinator()
        await coordinator.setArbiter(arbiter)
        func clearance(_ outcome: ArbitrationOutcome) async -> EditClearance {
            arbiter.forced = outcome
            return await coordinator.clearEdit(
                session: session, task: "t", files: ["/f"], toolCallID: "c")
        }

        #expect(await clearance(ArbitrationOutcome(.noConflict)) == .clear)
        #expect(await clearance(ArbitrationOutcome(.proceed)) == .clear)
        #expect(
            await clearance(ArbitrationOutcome(.proceed, refreshNotice: "re-read first"))
                == .deny(reason: "re-read first"))
        #expect(
            await clearance(ArbitrationOutcome(.cancelled, denialNotice: "outside your scope"))
                == .deny(reason: "outside your scope"))
        #expect(
            await clearance(ArbitrationOutcome(.deferred, denialNotice: "outside your scope"))
                == .deny(reason: "outside your scope"))
        guard case .deny(let deferred) = await clearance(ArbitrationOutcome(.deferred)),
            case .deny(let cancelled) = await clearance(ArbitrationOutcome(.cancelled))
        else {
            Issue.record("a deferred or cancelled edit was cleared")
            return
        }
        #expect(deferred.contains("to-do list"))
        #expect(cancelled.contains("the user declined it"))
        #expect(deferred.hasPrefix("This edit was not applied"))
    }

    /// Observations reach the arbiter in the form it has always received them.
    @MainActor
    @Test func observationsReachTheArbiter() async {
        let arbiter = ContractArbiter()
        let coordinator = ConflictCoordinator()
        await coordinator.setArbiter(arbiter)

        await coordinator.observe(.gitOp(argv: ["merge", "x"], exitCode: 0), session: session)
        await coordinator.observe(.ghOp(argv: ["pr", "view"], exitCode: 1), session: session)
        await coordinator.observe(
            .command(argv: ["swift", "build"], cwd: "/repo", exitCode: 2), session: session)
        let call = MCPApprovalServer.ShellReportCall(
            kind: .exec(
                argv: ["ls"], cwd: "/repo", exitCode: 0, durationMs: 4,
                pipeline: HydrashellPipelineSlot(id: 1, index: 0, length: 2)),
            sessionID: session.rawValue, environment: .host, shellID: "sh", execToken: 7)
        await coordinator.observe(.shell([call.observation]), session: session)

        #expect(arbiter.gitOps == [["merge", "x"]])
        #expect(arbiter.ghOps == [["pr", "view"]])
        #expect(arbiter.commands.map(\.argv) == [["swift", "build"]])
        #expect(arbiter.commands.first?.cwd == "/repo")
        #expect(arbiter.commands.first?.exitCode == 2)
        #expect(arbiter.shellCalls == [[call]])
    }

    // MARK: Shell observation wire shape

    private func samples() -> [MCPApprovalServer.ShellReportCall] {
        let slot = HydrashellPipelineSlot(id: 3, index: 1, length: 4)
        let kinds: [MCPApprovalServer.ShellReportCall.Kind] = [
            .exec(argv: ["git", "status"], cwd: "/repo", exitCode: 0, durationMs: 12, pipeline: nil),
            .exec(argv: ["grep", "x"], cwd: "/repo", exitCode: 1, durationMs: nil, pipeline: slot),
            .execStart(argv: ["make"], cwd: "/repo", elapsedMs: 9_000, pipeline: nil),
            .cd(from: "/repo", to: "/repo/sub"),
            .export(op: "export", names: ["PATH", "HOME"]),
            .redirect(
                op: ">", fd: 1, target: "/tmp/out", bytes: 12, truncated: true, hash: "h",
                previewB64: "aGk="),
            .redirect(
                op: "<<", fd: 0, target: nil, bytes: 0, truncated: false, hash: "", previewB64: ""),
            .cmdsub(bytes: 5, truncated: false, hash: "h2", previewB64: "eA=="),
            .pipe(
                pipelineID: 3, fromIndex: 0, toIndex: 1, fromText: "curl x", toText: "sh",
                bytes: 99, truncated: false, hash: "h3", previewB64: "eQ=="),
            .fallback(reason: "unsupported", input: "coproc"),
            .policy(lever: "legacyShell", value: "1", action: "ignored", note: "env lever"),
            .dropped(count: 17),
        ]
        return kinds.enumerated().map { index, kind in
            MCPApprovalServer.ShellReportCall(
                kind: kind, sessionID: "s1", environment: index.isMultiple(of: 2) ? .agent : nil,
                shellID: "sh1", execToken: index.isMultiple(of: 3) ? index : nil)
        }
    }

    /// A call that crosses the port and comes back is the call that went in, for every kind the
    /// `/shell-event` route can produce.
    @Test func shellObservationsRoundTripEveryKind() {
        for call in samples() {
            #expect(call.observation.shellReportCall() == call, "\(call.kind)")
        }
    }

    @Test func aMalformedShellObservationIsDropped() {
        #expect(ShellObservation(event: .object(["kind": .string("mystery")])).shellReportCall() == nil)
        #expect(ShellObservation(event: .null).shellReportCall() == nil)
    }

    // MARK: Native-gate DTOs keep their wire encodings

    @Test func theSDKGateDTOsEncodeAsTheMCPServerAlwaysDid() {
        let input = JSONValue.object(["command": .string("ls")])
        #expect(
            MCPApprovalServer.Reply.allow(updatedInput: input).wireJSON()
                == #"{"behavior":"allow","updatedInput":{"command":"ls"}}"#)
        #expect(
            MCPApprovalServer.Reply.deny(message: "no").wireJSON()
                == #"{"behavior":"deny","message":"no"}"#)
        #expect(MCPApprovalServer.PreToolUseDecision.allow.wireJSON() == #"{"decision":"allow"}"#)
        #expect(
            MCPApprovalServer.PreToolUseDecision.deny(reason: "held").wireJSON()
                == #"{"decision":"deny","reason":"held"}"#)
        let prompt: MCPApprovalServer.ApprovalCall = PermissionPromptCall(
            toolName: "Bash", input: input, toolUseID: "t")
        #expect(prompt.toolUseID == "t")
    }

    // MARK: The composed host

    private func makeHost(
        conflictCoordinator: ConflictCoordinator? = ConflictCoordinator()
    ) -> NucleicRuntimeHost {
        NucleicRuntimeHost(
            containerManager: nil, credentials: credentialPort(CredentialContractSeed()),
            conflictCoordinator: conflictCoordinator)
    }

    @Test func composedHostMeetsTheContract() async {
        let host = makeHost()
        #expect(await RuntimePortContract.checkRuntimeHost(host) == [])
    }

    @Test func composedHostRunsEveryConcernContractThroughItsOwnPorts() async {
        let host = makeHost()
        #expect(
            await RuntimePortContract.checkCredentials { seed in
                NucleicRuntimeHost(
                    containerManager: nil, credentials: credentialPort(seed),
                    conflictCoordinator: nil
                ).credentials
            } == [])
        #expect(
            await RuntimePortContract.checkWorkspaceExec(
                { host.workspaces }, runsRealProcesses: true) == [])
        #expect(await RuntimePortContract.checkToolEndpoint { host.toolEndpoint } == [])
        #expect(
            await RuntimePortContract.checkProcessSupervision(
                { host.supervision }, deliversSignals: true) == [])
        let keeper = ArbiterKeeper()
        #expect(
            await RuntimePortContract.checkEditGate { scenario in
                let arbiter = await ContractArbiter(
                    held: Set(scenario.heldFiles), outOfScope: Set(scenario.outOfScope))
                let coordinator = ConflictCoordinator()
                await coordinator.setArbiter(arbiter)
                keeper.keep(arbiter)
                return NucleicRuntimeHost(
                    containerManager: nil, credentials: credentialPort(CredentialContractSeed()),
                    conflictCoordinator: coordinator
                ).editGate!
            } == [])
    }

    @Test func composedHostHandsOutTheAppsOwnServices() async {
        let coordinator = ConflictCoordinator()
        let host = makeHost(conflictCoordinator: coordinator)
        #expect((host.editGate as? ConflictCoordinator) === coordinator)
        #expect(makeHost(conflictCoordinator: nil).editGate == nil)
        #expect(
            (host.approvals(for: session) as? ApprovalCoordinator)
                === host.approvalBrokers.broker(for: session))
        #expect(host.approvalPolicy is NucleicApprovalPolicyAdapter)
        #expect(host.credentials is NucleicCredentialPort)
        #expect(host.workspaces is NucleicWorkspaceExec)
        #expect(host.toolEndpoint is NucleicToolEndpoint)
        #expect(host.supervision is NucleicProcessSupervision)
    }

    // MARK: VM placement (C1 D5)

    /// C1's VM placements are exec-only: the composed host's endpoint refuses to lease one (a guest
    /// cannot reach a host loopback listener), its credentials hand a guest nothing, and its
    /// workspace port, with no VM service wired yet, fails the prepare as a spawn failure.
    @Test func composedHostTreatsAVMPlacementAsExecOnly() async throws {
        let host = makeHost()
        let vm = VMSpec(
            name: "guest", guestOS: .linux, cpus: 2, memoryGiB: 4, idleTimeout: 60,
            guestUser: "agent")
        let request = ToolEndpointRequest(
            sessionID: session, backend: .claudeCode, placement: .vm(vm),
            grants: PlatformToolGrants(), extensions: RunExtensions())
        do {
            _ = try await host.toolEndpoint.lease(
                request,
                callbacks: ToolEndpointCallbacks(
                    permissionPrompt: { call in .allow(updatedInput: call.input) },
                    preToolUse: { _ in .allow }))
            Issue.record("a VM placement should get no tool endpoint")
        } catch let error as BackendError {
            guard case .spawnFailed = error else {
                Issue.record("expected spawnFailed, got \(error)")
                return
            }
        }
        #expect(await host.toolEndpointAdapter.activeLeaseCount == 0)
        let env = try await host.credentials.agentEnvironment(for: .claudeCode, placement: .vm(vm))
        #expect(env.isEmpty)
        do {
            _ = try await host.workspaces.prepare(.vm(vm), session: session, endpoint: nil)
            Issue.record("prepare should have thrown")
        } catch let error as BackendError {
            guard case .spawnFailed = error else {
                Issue.record("expected spawnFailed, got \(error)")
                return
            }
        }
        #expect(host.workspaceExecAdapter.adapter.heldLeaseCount == 0)
    }
}

/// The host `AppStore` installs at init, which the headless entry point gets by building the same
/// store.
@MainActor
@Suite("AppStore runtime host", .serialized, .isolatedContainerSettings)
struct AppStoreRuntimeHostTests {
    private func makeStore(coordinator: ConflictCoordinator?) throws -> AppStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("runtime-host-\(UUID().uuidString)")
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        return AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: now),
            transcriptsDir: dir.appendingPathComponent("transcripts"),
            conflictCoordinator: coordinator,
            codexSubscriptionPlanProvider: { "pro" }, now: now
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
    }

    @Test func theStoreInstallsAHostOverItsOwnServices() async throws {
        let coordinator = ConflictCoordinator()
        let store = try makeStore(coordinator: coordinator)
        #expect((store.runtimeHost.editGate as? ConflictCoordinator) === coordinator)
        // The plan provider the store was built with is the one the credential port reads.
        #expect(await store.runtimeHost.credentials.subscriptionPlan(.codexAuth) == "pro")
        #expect(await store.runtimeHost.credentials.freshAccessToken(.claudeOAuth) == nil)
        let session = SessionID(rawValue: "store-session")
        #expect(await store.runtimeHost.approvals(for: session).outstandingRequests().isEmpty)
    }

    @Test func aStoreWithoutACoordinatorHasNoEditGate() throws {
        #expect(try makeStore(coordinator: nil).runtimeHost.editGate == nil)
    }
}
