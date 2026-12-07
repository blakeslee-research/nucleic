import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import HydrangeadControl
import HydrangeadCore
import Testing

@Suite struct HydrangeadConfigurationTests {
    static func decode(_ json: String) throws -> HydrangeadConfiguration {
        try JSONDecoder().decode(HydrangeadConfiguration.self, from: Data(json.utf8))
    }

    @Test("a file with only the version takes every default")
    func minimalFile() throws {
        let configuration = try Self.decode(#"{"version":1}"#)
        #expect(configuration.stateDirectory == "/var/lib/hydrangead")
        #expect(configuration.runtimeDirectory == "/run/hydrangead")
        #expect(configuration.workdir == "/var/lib/hydrangead/work")
        #expect(configuration.naming == .init())
        #expect(configuration.toolEndpoint.serverName == "hydrangea")
        #expect(configuration.toolEndpoint.tokenEnvVar == "HYDRANGEA_MCP_TOKEN")
        #expect(configuration.toolSocketPath == "/run/hydrangead/tools.sock")
        #expect(configuration.controlSocketPath == "/run/hydrangead/control.sock")
        #expect(configuration.node.kind == "headless")
        #expect(configuration.node.transports.isEmpty)
        #expect(configuration.policy.workspacePolicy == WorkspacePolicy(
            lifecycle: .init(defaultIdleTimeout: 900, doneReapGrace: 300, scratchRetention: 3600),
            capacity: .init(maxConcurrentVMs: 4, queueTimeout: 180),
            gate: WorkspaceGatePolicy(mode: .observe)))
    }

    @Test("every field reads from the file")
    func fullFile() throws {
        let configuration = try Self.decode(
            """
            {"version":1,"hostName":"build-01","hostID":"h-1","stateDirectory":"/srv/state",
             "runtimeDirectory":"/srv/run","workdir":"/srv/work",
             "naming":{"prefix":"lab","channelSuffix":"-beta","nonReleaseSuffixes":["-beta"]},
             "policy":{"gateMode":"enforce","defaultIdleTimeoutSeconds":60,"doneReapGraceSeconds":5,
                       "scratchRetentionSeconds":null,"maxConcurrentVMs":1,"queueTimeoutSeconds":9},
             "toolEndpoint":{"serverName":"lab","tokenEnvVar":"LAB_TOKEN","socketName":"t.sock"},
             "node":{"kind":"cloud","transports":["lan"],"inboundPairingPolicy":"autoApprove",
                     "traceEnabled":true}}
            """)
        #expect(configuration.hostName == "build-01")
        #expect(configuration.hostID == "h-1")
        #expect(configuration.workdir == "/srv/work")
        let naming = configuration.naming.workspaceNaming
        #expect(naming.sessionContainer(for: SessionID(rawValue: "ABCDEF0123")) == "lab-abcdef01-beta")
        let policy = configuration.policy.workspacePolicy
        #expect(policy.gate.mode == .enforce)
        #expect(policy.lifecycle.defaultIdleTimeout == 60)
        #expect(policy.lifecycle.scratchRetention == nil)
        #expect(policy.capacity.maxConcurrentVMs == 1)
        #expect(configuration.toolSocketPath == "/srv/run/t.sock")
        #expect(configuration.node.transports == [.lan])
        #expect(configuration.node.inboundPairingPolicy == .autoApprove)
        #expect(configuration.node.traceEnabled)
    }

    @Test("an unknown version and a bad prefix are refused")
    func refusals() {
        #expect(throws: HydrangeadConfigurationError.unsupportedVersion(2)) {
            _ = try Self.decode(#"{"version":2}"#)
        }
        #expect(throws: HydrangeadConfigurationError.invalid("naming.prefix", "Bad_Prefix")) {
            _ = try Self.decode(#"{"version":1,"naming":{"prefix":"Bad_Prefix"}}"#)
        }
        #expect(throws: HydrangeadConfigurationError.invalid("toolEndpoint.socketName", "a/b")) {
            _ = try Self.decode(#"{"version":1,"toolEndpoint":{"socketName":"a/b"}}"#)
        }
    }

    @Test("a configuration encodes and decodes back to itself")
    func roundTrip() throws {
        let configuration = HydrangeadConfiguration(
            hostName: "x", stateDirectory: "/s", runtimeDirectory: "/r",
            naming: .init(prefix: "lab"))
        let data = try JSONEncoder().encode(configuration)
        #expect(try JSONDecoder().decode(HydrangeadConfiguration.self, from: data) == configuration)
    }
}

@Suite struct HydrangeadWorkspaceHostTests {
    @Test("naming and policy come from the configuration; a reload replaces the policy")
    func hostFromConfiguration() {
        let configuration = HydrangeadConfiguration(naming: .init(prefix: "lab"))
        let host = HydrangeadWorkspaceHost(configuration: configuration, sessions: .init())
        #expect(host.naming.prefix == "lab")
        #expect(host.currentPolicy() == configuration.policy.workspacePolicy)
        #expect(host.provisioner == nil)
        #expect(host.spawnTimeouts == nil)
        #expect(host.guestContract.relayedSockets.isEmpty)
        var changed = configuration.policy
        changed.gateMode = .off
        host.replacePolicy(changed.workspacePolicy)
        #expect(host.policyProvider().gate.mode == .off)
    }

    @Test("the delegate gives up only finished sessions' workspaces, stalest first")
    func evictionRanking() async {
        let clock = Counter()
        let sessions = HydrangeadSessionTable(now: {
            Date(timeIntervalSinceReferenceDate: Double(clock.next()))
        })
        let a = SessionID(rawValue: "A")
        let b = SessionID(rawValue: "B")
        let c = SessionID(rawValue: "C")
        for id in [a, b, c] { await sessions.begin(id, backend: .codex) }
        await sessions.attach(workspace: "vm-a", to: a)
        await sessions.attach(workspace: "vm-b", to: b)
        await sessions.attach(workspace: "vm-c", to: c)
        await sessions.finish(b)
        await sessions.finish(a)
        let delegate = HydrangeadWorkspaceDelegate(sessions: sessions)
        #expect(delegate.ranksEvictableVMs)
        #expect(await delegate.rankEvictableVMs(["vm-a", "vm-b", "vm-c", "foreign"]) == ["vm-b", "vm-a"])
        #expect(await sessions.activeCount == 1)
    }
}

@Suite struct HydrangeadPluginRegistryTests {
    @Test("manifests linked without constructors serve all ten ids once and build nothing")
    func manifestsLinkedNothingRunnable() {
        let registry = HydrangeadPluginRegistry()
        #expect(registry.plugins.map(\.name) == ["claude", "codex", "grok", "acp"])
        #expect(registry.plugins.map { $0.backends.map(\.rawValue) } == [
            ["claudeCode"], ["codex", "codexExec"], ["grok"],
            ["opencode", "openclaw", "hermes", "cursorAgent", "antigravity", "acp"],
        ])
        #expect(registry.plugins.allSatisfy { !$0.runnable })
        #expect(
            Set(registry.plugins.flatMap(\.backends)) == Set(HydrangeadPluginRegistry.allBackends))
        // Pending manifests claim nothing: the SDK registry sees no installed id.
        #expect(registry.claims.isEmpty)
        #expect(registry.installed.isEmpty)
        #expect(registry.report.count == 10)
        for (id, availability) in registry.report {
            #expect(availability == .notInstalled(reason: "\(id.rawValue) is not installed on this host"))
        }
    }

    @Test("an unlinked registry reports the same text")
    func unlinked() {
        let registry = HydrangeadPluginRegistry.unlinked()
        #expect(registry.plugins.isEmpty)
        #expect(registry.report.allSatisfy {
            $0.1 == .notInstalled(reason: HydrangeadPluginRegistry.notInstalledReason($0.0))
        })
    }

    @Test("making an absent backend throws the SDK's text, and the lookup form logs and answers nil")
    func makeAbsent() throws {
        let registry = HydrangeadPluginRegistry()
        do {
            _ = try registry.makeBackend(.grok)
            Issue.record("a backend was built")
        } catch {
            #expect("\(error)" == "grok is not installed on this host")
            #expect(error.localizedDescription == "grok is not installed on this host")
        }
        #expect(registry.backend(.codexExec) == nil)
    }

    @Test("a session start for every id the registry cannot build answers notInstalled with the SDK text and that id")
    func startPathPerBackend() async throws {
        let daemon = HydrangeadDaemon(
            configuration: HydrangeadConfiguration(), plugins: HydrangeadPluginRegistry())
        for id in HydrangeadPluginRegistry.allBackends {
            let session = SessionID(rawValue: "S-\(id.rawValue)")
            do {
                _ = try await daemon.sessionController.start(
                    ControlSessionStart(sessionID: session, backend: id))
                Issue.record("\(id.rawValue) started")
            } catch let error as ControlError {
                #expect(error.code == .notInstalled)
                #expect(error.message == "\(id.rawValue) is not installed on this host")
                #expect(error.backend == id)
                #expect(error.sessionID == session)
            }
        }
        #expect(await daemon.sessionController.list().allSatisfy { $0.state == .unavailable })
    }

    @Test("the control answer carries the SDK text, the id and the session")
    func controlAnswer() {
        let error = HydrangeadPluginRegistry.notInstalledError(
            .acp, session: SessionID(rawValue: "S-1"))
        #expect(error.code == .notInstalled)
        #expect(error.message == "acp is not installed on this host")
        #expect(error.backend == .acp)
        #expect(error == ControlError.notInstalled(.acp, session: SessionID(rawValue: "S-1")))
    }
}

@Suite struct HydrangeadCheckTests {
    @Test("with no engines the ladder is shell-only and the profile offers the host alone")
    func shellOnly() async {
        let report = await HydrangeadCheckReport.probe(
            configuration: HydrangeadConfiguration(), path: "/etc/hydrangead/config.json")
        #expect(report.ladder.chosen == "shellOnly")
        #expect(report.profile.offers.map(\.workspaceClass) == [.host])
        let host = report.profile.offers[0]
        #expect(host.coverage == .shellOnly)
        #expect(host.kernelGate == .notApplicable)
        for workspaceClass in WorkspaceClass.allCases where workspaceClass != .host {
            #expect(report.profile.unavailable[workspaceClass] != nil)
        }
        let text = report.rendered()
        #expect(text.contains("rung 3 shellOnly: CHOSEN"))
        #expect(text.contains("offer host: engine"))
        #expect(text.contains("claudeCode: claudeCode is not installed on this host"))
        #expect(text.contains(
            "linked claude: serves [claudeCode], not available: linked without a backend constructor"))
        #expect(text.contains("linked codex: serves [codex, codexExec], not available"))
        #expect(text.contains("linked grok: serves [grok], not available"))
        #expect(text.contains(
            "linked acp: serves [opencode, openclaw, hermes, cursorAgent, antigravity, acp], not available"))
        #expect(text.contains("SDK tools: approve"))
        #if os(Linux)
        #expect(report.ladder.rungs.map(\.name) == ["microVM", "hostKernel", "shellOnly"])
        #expect(report.ladder.rungs[0].skipped != nil)
        #expect(report.ladder.rungs[1].skipped != nil)
        #endif
    }
}

@Suite(.serialized) struct HydrangeadDaemonTests {
    static func temporaryConfiguration() -> (HydrangeadConfiguration, String) {
        let root = "/tmp/hyd-\(UUID().uuidString.prefix(8).lowercased())"
        let configuration = HydrangeadConfiguration(
            hostName: "test-host", stateDirectory: root + "/state", runtimeDirectory: root + "/run",
            naming: .init(prefix: "hydtest"))
        return (configuration, root)
    }

    static func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test("with legacyV0, a client leases over the v0 socket and round-trips an approval over the tool socket")
    func endToEnd() async throws {
        var (configuration, root) = Self.temporaryConfiguration()
        configuration.control.legacyV0 = true
        defer { try? FileManager.default.removeItem(atPath: root) }
        let daemon = HydrangeadDaemon(configuration: configuration)
        try await daemon.start()
        #expect(daemon.startedNode != nil)
        let attributes = try FileManager.default.attributesOfItem(atPath: configuration.runtimeDirectory)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let control = TestHTTPClient(target: .unix(configuration.legacyControlSocketPath))
        let tools = TestHTTPClient(target: .unix(configuration.toolSocketPath))

        let status = try await control.get("/v0/status")
        #expect(status.json?["api"] as? String == "hydrangead-control/v0")
        #expect(status.json?["rung"] as? String == "shellOnly")

        let leased = try await control.post(
            "/v0/leases", json: #"{"sessionID":"S-1","backend":"claudeCode"}"#)
        #expect(leased.status == 200)
        let leaseJSON = try #require(leased.json?["lease"] as? [String: Any])
        #expect(leased.json?["socketPath"] as? String == configuration.toolSocketPath)
        let lease = try ToolEndpointLeaseCoding.decode(
            JSONValue(parsing: JSONSerialization.data(withJSONObject: leaseJSON)))
        #expect(lease.serverName == "hydrangea")
        #expect(lease.tools.map(\.qualifiedName) == ["mcp__hydrangea__approve"])
        #expect(await daemon.sessions.activeCount == 1)

        let call = Task {
            try await tools.post(
                "/mcp",
                json: #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"approve","arguments":{"tool_name":"Bash","input":{"command":"ls"}}}}"#,
                bearer: lease.token)
        }
        var pendingID: String?
        #expect(
            await Self.eventually {
                let listed = try? await control.get("/v0/approvals")
                return ((listed?.json?["approvals"] as? [[String: Any]]) ?? []).count == 1
            })
        let listed = try await control.get("/v0/approvals")
        let approval = try #require((listed.json?["approvals"] as? [[String: Any]])?.first)
        #expect(approval["toolName"] as? String == "Bash")
        #expect(approval["sessionID"] as? String == "S-1")
        pendingID = approval["id"] as? String
        let resolved = try await control.post(
            "/v0/approvals/resolve", json: #"{"id":"\#(try #require(pendingID))","decision":"allow"}"#)
        #expect(resolved.json?["outcome"] as? String == "resolved")
        let reply = try await call.value
        let result = try #require(reply.json?["result"] as? [String: Any])
        let text = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(text == #"{"behavior":"allow","updatedInput":{"command":"ls"}}"#)

        let released = try await control.post("/v0/leases/release", json: #"{"token":"\#(lease.token)"}"#)
        #expect(released.json?["released"] as? Bool == true)
        #expect(try await tools.post("/mcp", json: "{}", bearer: lease.token).status == 401)
        #expect(await daemon.sessions.activeCount == 0)

        await daemon.stop()
        #expect(!FileManager.default.fileExists(atPath: configuration.toolSocketPath))
        #expect(!FileManager.default.fileExists(atPath: configuration.controlSocketPath))
        #expect(!FileManager.default.fileExists(atPath: configuration.legacyControlSocketPath))
    }

    @Test("the host id is created once and kept")
    func hostIDPersists() async throws {
        let (configuration, root) = Self.temporaryConfiguration()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let first = HydrangeadDaemon(configuration: configuration)
        try await first.start()
        await first.stop()
        let id = try String(contentsOfFile: configuration.stateDirectory + "/host-id", encoding: .utf8)
        let second = HydrangeadDaemon(configuration: configuration)
        try await second.start()
        await second.stop()
        #expect(
            try String(contentsOfFile: configuration.stateDirectory + "/host-id", encoding: .utf8) == id)
    }

    @Test("the workspace adapter prepares a host workspace and launches through the host launcher")
    func hostLaunch() async throws {
        let (configuration, root) = Self.temporaryConfiguration()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: configuration.workdir, withIntermediateDirectories: true)
        let daemon = HydrangeadDaemon(configuration: configuration)
        let lease = try await daemon.leaseForClient(session: SessionID(rawValue: "S-2"), backend: .codex)
        let workspace = try await daemon.runtimeHost.workspaces.prepare(
            .host, session: SessionID(rawValue: "S-2"), endpoint: lease)
        #expect(workspace.workdir == configuration.workdir)
        let handle = try await daemon.runtimeHost.workspaces.launch(
            ProcessSpec(
                executable: "/bin/sh", args: ["-c", "pwd; echo \"$GREETING\"; printf tail"],
                cwd: workspace.workdir, env: ["GREETING": "hello"], stdinMode: .closed),
            in: workspace, as: nil)
        var lines: [String] = []
        for try await line in handle.stdoutLines { lines.append(String(decoding: line, as: UTF8.self)) }
        #expect(await handle.wait() == 0)
        // `resolvingSymlinksInPath` strips Darwin's `/private` prefix (`/tmp/x` stays `/tmp/x`),
        // while `pwd` prints the physical `/private/tmp/x`; `realpath(3)` is the physical spelling.
        var physical = [CChar](repeating: 0, count: Int(PATH_MAX))
        let realWorkdir = realpath(configuration.workdir, &physical) != nil
            ? String(cString: physical)
            : URL(fileURLWithPath: configuration.workdir).resolvingSymlinksInPath().path
        #expect(lines.count == 3)
        #expect(lines.first.map { $0 == configuration.workdir || $0 == realWorkdir } == true)
        #expect(Array(lines.dropFirst()) == ["hello", "tail"])
        #expect(await daemon.runtimeHost.workspaces.attachRun(workspace, onLost: {}) == nil)
        await daemon.toolServer.stop()
    }

    @Test("supervision escalates to SIGKILL when SIGTERM is ignored")
    func escalation() async throws {
        let launcher = HydrangeadHostLauncher()
        // The shell itself blocks (on its open stdin), so no child outlives it holding the pipes.
        let handle = try await launcher.launch(
            ProcessSpec(
                executable: "/bin/sh", args: ["-c", "trap '' TERM; echo ready; read line"], cwd: "",
                stdinMode: .pipe))
        var iterator = handle.stdoutLines.makeAsyncIterator()
        _ = try await iterator.next()
        let started = ContinuousClock.now
        await HydrangeadProcessSupervision().terminate(handle, tree: false, graceNanos: 200_000_000)
        let status = await handle.wait()
        #expect(status == 9)
        #expect(ContinuousClock.now - started < .seconds(5))
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}
