#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HydrangeaPluginCodex
import HydrangeaTestSupport
import Testing

@testable import NucleicCore

/// Pins the tool list the Nucleic MCP server serves for a run, per grant combination (platform plan A2,
/// slice P3). The platform tools moved out of `ClaudeCodeBackend` into `NucleicPlatformTools`; the
/// move is only a refactor if every agent still sees the same tools with the same schemas, so each
/// scenario below records the served names, a hash of each tool's `inputSchema`, and a hash of the
/// whole `tools/list` entry (name + description + schema + annotations). The values were captured
/// from the pre-move code and must never change for a move.
///
/// A deliberate tool or schema change updates the pinned lines here in the same commit, which makes
/// it visible in review. Run with `NUCLEIC_PRINT_TOOL_GOLDEN=1` to print the current values.
@Suite struct RegisteredToolListGoldenTests {
    // MARK: Scenarios

    struct Scenario: Sendable {
        let label: String
        var hostExec = false
        var macVMExec = false
        var macVMComputer = false
        var linuxVMExec = false
        var linuxVMComputer = false
        var agentContainers = false
        var containerManager = true
        var macVMManager = true
        var monitor = true
        var worker = false

        func runSpec() -> RunSpec {
            var askSupervisor: OrchestraAskSupervisorHandler?
            if worker { askSupervisor = { _ in .answered("continue") } }
            var monitorSink: MonitorEventSink?
            if monitor { monitorSink = { _, _ in } }
            return RunSpec(
                sessionID: SessionID(rawValue: "golden-\(label)"), worktree: "/repo",
                prompt: AgentInput(parts: []), allowHostExec: hostExec, allowMacVMExec: macVMExec,
                allowMacVMComputer: macVMComputer, allowLinuxVMExec: linuxVMExec,
                allowLinuxVMComputer: linuxVMComputer, allowAgentContainers: agentContainers,
                orchestraAskSupervisorHandler: askSupervisor, monitorEventSink: monitorSink)
        }
    }

    static let scenarios: [Scenario] = [
        Scenario(
            label: "all-grants", hostExec: true, macVMExec: true, macVMComputer: true,
            linuxVMExec: true, linuxVMComputer: true, agentContainers: true),
        Scenario(label: "no-grants"),
        Scenario(label: "no-monitor-sink", hostExec: true, monitor: false),
        Scenario(label: "host-exec", hostExec: true),
        Scenario(label: "mac-exec", macVMExec: true),
        Scenario(label: "mac-computer", macVMComputer: true),
        Scenario(label: "linux-exec", linuxVMExec: true),
        Scenario(label: "linux-computer", linuxVMComputer: true),
        Scenario(label: "agent-containers", agentContainers: true),
        Scenario(
            label: "all-grants-no-managers", hostExec: true, macVMExec: true, macVMComputer: true,
            linuxVMExec: true, linuxVMComputer: true, agentContainers: true,
            containerManager: false, macVMManager: false),
        Scenario(
            label: "all-grants-container-manager-only", hostExec: true, macVMExec: true,
            macVMComputer: true, linuxVMExec: true, linuxVMComputer: true, agentContainers: true,
            macVMManager: false),
        Scenario(
            label: "all-grants-vm-manager-only", hostExec: true, macVMExec: true,
            macVMComputer: true, linuxVMExec: true, linuxVMComputer: true, agentContainers: true,
            containerManager: false),
        Scenario(
            label: "worker-all-grants", hostExec: true, macVMExec: true, macVMComputer: true,
            linuxVMExec: true, linuxVMComputer: true, agentContainers: true, worker: true),
    ]

    // MARK: Capture

    /// One served tool: its name and the two hashes.
    struct Served: Equatable, CustomStringConvertible {
        let name: String
        let schema: String
        let entry: String
        var description: String { "\(name) schema=\(schema) entry=\(entry)" }
    }

    /// Serve `scenario`'s run through a lease on the host's tool endpoint and list the tools one token
    /// sees. This is the only function that names the registration entry point. The tool list is the
    /// same for every backend that leases, so `backend` only labels who asked.
    static func servedTools(_ scenario: Scenario, backend: BackendID = .claudeCode) async throws -> [Served] {
        let run = scenario.runSpec()
        let endpoint = NucleicToolEndpoint(
            registry: ApprovalServerRegistry(),
            platform: NucleicToolEndpoint.PlatformServices(
                processHost: ProcessHost(),
                containerManager: scenario.containerManager ? ContainerManager() : nil,
                macVMManager: scenario.macVMManager ? MacVMManager() : nil,
                conflictCoordinator: nil, brokers: NucleicApprovalBrokers()))
        let lease = try await endpoint.lease(
            ToolEndpointRequest(
                sessionID: run.sessionID, backend: backend, placement: .host,
                grants: PlatformToolGrants(run),
                extensions: run.extensions.withPlatformToolRunScope(PlatformToolRunScope(run))),
            callbacks: ToolEndpointCallbacks())
        let port = try #require(URL(string: lease.url)?.port.flatMap { UInt16(exactly: $0) })
        let served = try await listTools(port: port, token: lease.token)
        await endpoint.release(lease)
        await endpoint.endSession(run.sessionID)
        return served
    }

    static func listTools(port: UInt16, token: String) async throws -> [Served] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list"),
        ]).encodedData()
        let (data, _) = try await URLSession.shared.data(for: request)
        let body = try JSONValue(parsing: data)
        let tools = body["result"]?["tools"]?.arrayValue ?? []
        return tools.compactMap { tool -> Served? in
            guard let name = tool["name"]?.stringValue else { return nil }
            return Served(
                name: name, schema: hash(tool["inputSchema"] ?? .null), entry: hash(tool))
        }
        .sorted { $0.name < $1.name }
    }

    /// A stable rendering (sorted keys, no whitespace), so a hash survives dictionary ordering.
    static func canonical(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n):
            return n == n.rounded() && abs(n) < 1e15 ? String(Int64(n)) : String(n)
        case .string(let s): return "\"" + s.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        case .array(let items): return "[" + items.map(canonical).joined(separator: ",") + "]"
        case .object(let fields):
            return "{"
                + fields.keys.sorted().map { "\"\($0)\":" + canonical(fields[$0]!) }.joined(separator: ",")
                + "}"
        }
    }

    static func hash(_ value: JSONValue) -> String {
        let digest = SHA256.hash(data: Data(canonical(value).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Tests

    @Test func printCurrentValuesWhenAsked() async throws {
        guard ProcessInfo.processInfo.environment["NUCLEIC_PRINT_TOOL_GOLDEN"] != nil else { return }
        for scenario in Self.scenarios {
            let served = try await Self.servedTools(scenario)
            print("GOLDEN-BEGIN \(scenario.label)")
            for tool in served { print("            \"\(tool)\",") }
            print("GOLDEN-END \(scenario.label)")
        }
    }

    @Test func everyScenarioServesThePinnedToolList() async throws {
        for scenario in Self.scenarios {
            let pinned = try #require(
                Self.golden[scenario.label], "no pinned list for \(scenario.label)")
            let served = try await Self.servedTools(scenario).map(\.description)
            #expect(
                served == pinned,
                "tool list changed for scenario \(scenario.label): \(Set(served).symmetricDifference(Set(pinned)).sorted())"
            )
        }
    }

    /// Codex exec, Codex app-server, Grok build and every ACP agent lease the host's endpoint (platform
    /// plan A2 P6) instead of nesting a Claude backend, so the list they see is the pinned list: the
    /// tools are the host's, not the backend's.
    @Test func everyLeasedBackendServesThePinnedToolList() async throws {
        let backends: [BackendID] = [
            .claudeCode, .codex, .codexExec, .grok, .opencode, .hermes, .cursorAgent, .openclaw, .acp,
            .antigravity,
        ]
        let labels = ["all-grants", "no-grants", "worker-all-grants"]
        for backend in backends {
            for label in labels {
                let scenario = try #require(Self.scenarios.first { $0.label == label })
                let pinned = try #require(Self.golden[label])
                let served = try await Self.servedTools(scenario, backend: backend).map(\.description)
                #expect(served == pinned, "tool list for \(backend) in scenario \(label)")
            }
        }
    }

    @Test func allGrantsListNamesTheWholePlatformSurface() async throws {
        let served = try await Self.servedTools(Self.scenarios[0]).map(\.name)
        #expect(Set(served).isSuperset(of: [
            "copy_artifact", "host_exec", "mac_vm_exec", "mac_vm_computer", "mac_vm_computer_batch",
            "mac_vm_request_operator", "mac_vm_clear_notifications", "mac_vm_control",
            "linux_vm_exec", "linux_vm_computer", "linux_vm_computer_batch", "linux_vm_control",
            "linux_container", "nucleic_monitor",
        ]))
    }

    /// The endpoint's lease registers the platform tools, the product tools and the report routes through
    /// the same registrars the Claude backend uses, so for every grant combination it serves exactly the
    /// golden list, with identical schemas and entries, and its `tools` advertise what the server
    /// actually serves.
    @Test func leaseServesThePinnedToolListAndAdvertisesIt() async throws {
        for scenario in Self.scenarios {
            let run = scenario.runSpec()
            let endpoint = NucleicToolEndpoint(
                registry: ApprovalServerRegistry(),
                platform: NucleicToolEndpoint.PlatformServices(
                    processHost: ProcessHost(),
                    containerManager: scenario.containerManager ? ContainerManager() : nil,
                    macVMManager: scenario.macVMManager ? MacVMManager() : nil,
                    conflictCoordinator: nil, brokers: NucleicApprovalBrokers()))
            let request = ToolEndpointRequest(
                sessionID: run.sessionID, backend: .claudeCode, placement: .host,
                grants: PlatformToolGrants(run),
                extensions: run.extensions.withPlatformToolRunScope(PlatformToolRunScope(run)))
            let lease = try await endpoint.lease(request, callbacks: ToolEndpointCallbacks())
            let port = try #require(
                URL(string: lease.url)?.port.flatMap { UInt16(exactly: $0) })
            let served = try await Self.listTools(port: port, token: lease.token)

            let pinned = try #require(Self.golden[scenario.label])
            #expect(
                served.map(\.description) == pinned,
                "lease tool list differs from the pinned list for \(scenario.label)")
            #expect(
                Set(lease.tools.map(\.name)) == Set(served.map(\.name)),
                "lease.tools does not match the served tools for \(scenario.label)")
            #expect(lease.tools.allSatisfy { $0.qualifiedName == "mcp__nucleic__\($0.name)" })
            #expect(lease.serverName == "nucleic")
            #expect(lease.tokenEnvVar == CodexGateOwnership.tokenEnvVar)
            await endpoint.release(lease)
            await endpoint.endSession(run.sessionID)
        }
    }

    // MARK: Product tools through the lease

    /// An Orchestra supervisor with every product capability wired.
    static func supervisorRun(label: String) -> RunSpec {
        RunSpec(
            sessionID: SessionID(rawValue: "product-\(label)"), worktree: "/repo",
            prompt: AgentInput(parts: []),
            orchestraActive: true,
            orchestraWorkerSpawner: { _ in .denied(message: "spawner") },
            orchestraPlanHandler: { _ in .denied(message: "plan") },
            orchestraSuperviseHandler: { batch in
                OrchestraSuperviseResult(events: [], remainingRunning: 0, awaitedBatch: batch)
            },
            orchestraReplyToWorkerHandler: { _ in .unknown(message: "reply") },
            orchestraArchiveSubsessionHandler: { _ in .denied(message: "archive") },
            orchestraUpdateWorkerHandler: { _ in .denied(message: "update") },
            meshMessaging: RunSpecCompatTests.mesh, knowledge: RunSpecCompatTests.knowledge,
            obsidian: RunSpecCompatTests.obsidian, obsidianEvents: { _, _ in },
            pullRequestReview: PullRequestReviewHandlers { _ in "pr" },
            monitorEventSink: { _, _ in })
    }

    /// A machine-spawned worker that also has the knowledge graph.
    static func workerRun(label: String) -> RunSpec {
        RunSpec(
            sessionID: SessionID(rawValue: "product-\(label)"), worktree: "/repo",
            prompt: AgentInput(parts: []),
            blockingWorkerSpawner: { _ in .denied(message: "blocking") },
            orchestraAskSupervisorHandler: { _ in .answered("continue") },
            knowledge: RunSpecCompatTests.knowledge)
    }

    static func leaseEndpoint() -> NucleicToolEndpoint {
        NucleicToolEndpoint(
            registry: ApprovalServerRegistry(),
            platform: NucleicToolEndpoint.PlatformServices(
                processHost: ProcessHost(), containerManager: nil, macVMManager: nil,
                conflictCoordinator: nil, brokers: NucleicApprovalBrokers()))
    }

    static func hostRequest(_ run: RunSpec) -> ToolEndpointRequest {
        ToolEndpointRequest(
            sessionID: run.sessionID, backend: .claudeCode, placement: .host,
            grants: PlatformToolGrants(run),
            extensions: run.extensions.withPlatformToolRunScope(PlatformToolRunScope(run)))
    }

    /// For a run that wires every product capability, the lease serves the same entries (name,
    /// description, schema, annotations) the backend's own registration serves, and `lease.tools`
    /// advertises exactly those names.
    @Test func leaseServesTheWholeProductSurfaceTheBackendServes() async throws {
        for run in [Self.supervisorRun(label: "supervisor"), Self.workerRun(label: "worker")] {
            let backendServer = MCPApprovalServer()
            let backendPort = try await backendServer.start()
            let backend = ToolRuntimeHarness()
            await backend.registerNucleicTools(on: backendServer, token: "backend", run: run)
            let viaBackend = try await Self.listTools(port: backendPort, token: "backend")
            await backendServer.stop()

            let endpoint = Self.leaseEndpoint()
            let lease = try await endpoint.lease(
                Self.hostRequest(run), callbacks: ToolEndpointCallbacks())
            let port = try #require(URL(string: lease.url)?.port.flatMap { UInt16(exactly: $0) })
            let viaLease = try await Self.listTools(port: port, token: lease.token)

            #expect(viaLease.count > 5, "the run should serve a product surface")
            #expect(viaLease.map(\.description) == viaBackend.map(\.description))
            #expect(Set(lease.tools.map(\.name)) == Set(viaLease.map(\.name)))
            await endpoint.release(lease)
            await endpoint.endSession(run.sessionID)
        }
    }

    /// The native roles the product tools supersede are lease data, so a plugin can block the native
    /// equivalents without naming a product tool.
    @Test func productToolsAdvertiseTheNativeRolesTheySupersede() async throws {
        let endpoint = Self.leaseEndpoint()
        let supervisor = Self.supervisorRun(label: "roles")
        let lease = try await endpoint.lease(
            Self.hostRequest(supervisor), callbacks: ToolEndpointCallbacks())
        func tool(_ name: String) -> AdvertisedTool? { lease.tools.first { $0.name == name } }
        #expect(tool(MCPApprovalServer.orchestraWorkerToolName)?.replacesNative == [.subagentSpawn])
        #expect(tool(MCPApprovalServer.askUserToolName)?.replacesNative == [.askUser])
        #expect(tool(MCPApprovalServer.askUserToolName)?.approvalGated == true)
        #expect(tool(MCPApprovalServer.planReviewToolName)?.replacesNative == [.planExit])
        #expect(tool(MCPApprovalServer.planReviewToolName)?.approvalGated == true)
        #expect(tool(MCPApprovalServer.monitorToolName)?.replacesNative == [.monitor])
        #expect(tool(MCPApprovalServer.knowledgeSearchToolName)?.replacesNative == [])
        await endpoint.release(lease)

        // A worker gets the blocking shape of `nucleic_worker`, no `nucleic_ask_user`, and can still
        // review a plan.
        let worker = Self.workerRun(label: "roles-worker")
        let workerLease = try await endpoint.lease(
            Self.hostRequest(worker), callbacks: ToolEndpointCallbacks())
        let names = Set(workerLease.tools.map(\.name))
        #expect(names.contains(MCPApprovalServer.orchestraWorkerToolName))
        #expect(names.contains(MCPApprovalServer.orchestraAskSupervisorToolName))
        #expect(names.contains(MCPApprovalServer.planReviewToolName))
        #expect(!names.contains(MCPApprovalServer.askUserToolName))
        await endpoint.release(workerLease)
        await endpoint.endSession(supervisor.sessionID)
        await endpoint.endSession(worker.sessionID)
    }

    final class WatchLog: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [ObsidianWatchRequest] = []
        func record(_ request: ObsidianWatchRequest) { lock.withLock { requests.append(request) } }
        var all: [ObsidianWatchRequest] { lock.withLock { requests } }
    }

    /// An Obsidian watch armed through the leased tool is unsubscribed when the session ends, and the
    /// lease alone (a turn boundary) does not drop it.
    @Test func obsidianWatchesUnsubscribeWhenTheSessionEnds() async throws {
        let log = WatchLog()
        let obsidian = ObsidianToolHandlers(
            status: { _ in .denied(message: "n/a") }, list: { _ in .result(.array([])) },
            read: { _ in .result(.object([:])) }, search: { _ in .result(.array([])) },
            graph: { _ in .result(.object([:])) },
            watch: { request in
                log.record(request)
                return .result(.object(["subscription_id": .string("sub-1")]))
            },
            write: { _ in .ran(.object([:])) }, patch: { _ in .ran(.object([:])) },
            move: { _ in .ran(.object([:])) }, delete: { _ in .ran(.object([:])) },
            open: { _ in .ran(.object([:])) }, command: { _ in .ran(.object([:])) },
            plugins: { _ in .ran(.object([:])) })
        let run = RunSpec(
            sessionID: SessionID(rawValue: "product-watch"), worktree: "/repo",
            prompt: AgentInput(parts: []), obsidian: obsidian, obsidianEvents: { _, _ in })
        let endpoint = Self.leaseEndpoint()
        let lease = try await endpoint.lease(Self.hostRequest(run), callbacks: ToolEndpointCallbacks())

        var http = URLRequest(url: URL(string: lease.url)!)
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.setValue("Bearer \(lease.token)", forHTTPHeaderField: "Authorization")
        http.httpBody = try JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .number(3), "method": .string("tools/call"),
            "params": .object([
                "name": .string(MCPApprovalServer.obsidianWatchToolName),
                "arguments": .object(["action": .string("subscribe")]),
            ]),
        ]).encodedData()
        _ = try await URLSession.shared.data(for: http)
        let product = try #require(await endpoint.productTools(for: run.sessionID))
        #expect(await product.armedObsidianWatches == ["sub-1"])

        await endpoint.release(lease)
        #expect(await product.armedObsidianWatches == ["sub-1"], "a turn's lease ending keeps the watch")
        await endpoint.endSession(run.sessionID)
        #expect(await product.armedObsidianWatches.isEmpty)
        let unsubscribes = log.all.filter { $0.action == .unsubscribe }
        #expect(unsubscribes.map(\.subscriptionID) == ["sub-1"])
        #expect(await endpoint.productTools(for: run.sessionID) == nil)
    }

    // MARK: Report routes

    /// The report routes register on a server and answer the way the backends' own did: a report is
    /// accepted with 202 and reaches the lock system, a gate allows what is not a publish and denies once
    /// the owning session is gone, and the shell route can be redirected.
    @Test func reportRoutesRegisterOnTheirSurfaceAndServeTheGates() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        let alive = AliveFlag()
        let routes = NucleicReportRoutes(
            editGate: nil, conflictCoordinator: nil, approvals: ApprovalCoordinator(),
            sessionID: { SessionID(rawValue: "routes") }, now: { Date() }, emit: { _, _ in },
            isAlive: { alive.value })

        await routes.register(on: server, token: "full", surface: .interceptors)
        await routes.register(on: server, token: "shell", surface: .shellOnly)

        func post(_ path: String, token: String, body: JSONValue) async throws -> (Int, JSONValue?) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = try body.encodedData()
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, try? JSONValue(parsing: data))
        }
        let gitEvent = JSONValue.object([
            "argv": .array([.string("status")]), "cwd": .string("/repo"), "exitCode": .number(0),
            "subcommand": .string("status"), "sessionId": .string("s1"),
        ])
        // The full surface serves the git report; the shell-only surface does not register it.
        #expect(try await post(MCPApprovalServer.gitEventPath, token: "full", body: gitEvent).0 == 202)
        #expect(try await post(MCPApprovalServer.gitEventPath, token: "shell", body: gitEvent).0 != 202)

        // A gate allows a read-only op without asking.
        let gate = JSONValue.object([
            "argv": .array([.string("status")]), "cwd": .string("/repo"),
            "subcommand": .string("status"), "sessionId": .string("s1"),
        ])
        let allowed = try await post(MCPApprovalServer.gitGatePath, token: "full", body: gate)
        #expect(allowed.0 == 200)
        #expect(allowed.1?["decision"]?.stringValue == "allow")

        // Once the owning session has ended, the gate refuses outright.
        alive.value = false
        let denied = try await post(MCPApprovalServer.gitGatePath, token: "full", body: gate)
        #expect(denied.1?["decision"]?.stringValue == "deny")
    }

    final class AliveFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = true
        var value: Bool {
            get { lock.withLock { flag } }
            set { lock.withLock { flag = newValue } }
        }
    }

    /// Which routes a placement installs.
    @Test func reportRouteSurfaceFollowsThePlacement() {
        func spec(interceptor: Bool) -> ContainerSpec {
            ContainerSpec(
                name: "c", image: "test", mounts: [], workdir: "/work", env: [:],
                idleTimeout: 3_600, agentHomeStaging: "/staging", agentHomeWritable: "/home",
                installGitInterceptor: interceptor)
        }
        #expect(NucleicReportRoutes.surface(forContainer: spec(interceptor: false)) == .shellOnly)
        #expect(NucleicReportRoutes.surface(forContainer: spec(interceptor: true)) == .interceptors)
    }

    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var kinds: [AgentEvent.Kind] = []
        func record(_ kind: AgentEvent.Kind) { lock.withLock { kinds.append(kind) } }
        var all: [AgentEvent.Kind] { lock.withLock { kinds } }
    }

    /// A host tool's events reach the plugin through the callback the lease was taken with, in order,
    /// and the user's decision comes back through the session's own approval broker.
    @Test func leasedToolEmitsItsApprovalCardThroughTheCallbackAndHonoursTheDecision() async throws {
        let brokers = NucleicApprovalBrokers()
        let endpoint = NucleicToolEndpoint(
            registry: ApprovalServerRegistry(),
            platform: NucleicToolEndpoint.PlatformServices(
                processHost: ProcessHost(), containerManager: nil, macVMManager: nil,
                conflictCoordinator: nil, brokers: brokers))
        let session = SessionID(rawValue: "lease-emit")
        let log = EventLog()
        // Round 6i (class T): the copy is now prepared (the worktree walked, the source opened) BEFORE the
        // card, so the card needs a real worktree and a real source; both are scratch files, never a system
        // path.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-6ik1-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        let worktreeFolder = scratch.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let sourceFile = scratch.appendingPathComponent("hosts")
        try Data("127.0.0.1 localhost\n".utf8).write(to: sourceFile)
        let request = ToolEndpointRequest(
            sessionID: session, backend: .claudeCode, placement: .host,
            grants: PlatformToolGrants(),
            extensions: RunExtensions().withPlatformToolRunScope(
                PlatformToolRunScope(worktree: worktreeFolder.path, autoApprove: false)))
        let lease = try await endpoint.lease(
            request, callbacks: ToolEndpointCallbacks(emit: { kind, _ in log.record(kind) }))
        var http = URLRequest(url: URL(string: lease.url)!)
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.setValue("Bearer \(lease.token)", forHTTPHeaderField: "Authorization")
        http.httpBody = try JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .number(7), "method": .string("tools/call"),
            "params": .object([
                "name": .string("copy_artifact"),
                "arguments": .object([
                    "source": .string(sourceFile.path), "destination": .string("artifacts/hosts"),
                ]),
            ]),
        ]).encodedData()
        let call = Task { try await URLSession.shared.data(for: http) }

        var requested: ApprovalRequest?
        for _ in 0..<400 {
            if case .approvalRequested(let r)? = log.all.first { requested = r; break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let card = try #require(requested, "the tool never emitted its approval card")
        #expect(card.toolName == MCPApprovalServer.qualifiedCopyArtifactToolName)
        #expect(card.sessionID == session)

        _ = await brokers.broker(for: session).resolve(
            card.id, .deny(reason: "declined by test"), by: "test-device")
        let (data, _) = try await call.value
        let text = try JSONValue(parsing: data)["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text?.contains("declined by test") == true)
        #expect(log.all.count == 2)
        guard case .approvalResolved = log.all[1] else {
            Issue.record("the resolution must follow the request")
            return
        }
        await endpoint.release(lease)
        await endpoint.endSession(session)
        #expect(await endpoint.platformTools(for: session) == nil)
    }

    @Test func nativeToolRolesRoundTripAsPlainStrings() throws {
        let tool = AdvertisedTool(
            name: "nucleic_monitor", qualifiedName: "mcp__nucleic__nucleic_monitor",
            approvalGated: false, replacesNative: [.monitor, .subagentSpawn], longRunning: true)
        let data = try JSONEncoder().encode(tool.replacesNative)
        #expect(String(decoding: data, as: UTF8.self) == #"["monitor","subagent-spawn"]"#)
        #expect(try JSONDecoder().decode([NativeToolRole].self, from: data) == tool.replacesNative)
        #expect(NativeToolRole(rawValue: "a-role-a-newer-host-adds").rawValue == "a-role-a-newer-host-adds")
    }

    // MARK: Pinned

    static let golden: [String: [String]] = [
        "all-grants": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=d5db3d672aa6fd0e entry=d8d2f454a95aeec3",
            "linux_container schema=b519f989b1fd78f0 entry=c19e72622a0a6dde",
            "linux_vm_computer schema=836370b070be17c9 entry=673664c6fac1181a",
            "linux_vm_computer_batch schema=a27394d176fe2cb1 entry=5d7c199fd2e2e9af",
            "linux_vm_control schema=4d5fd8423250daea entry=c3e120f30a454e07",
            "linux_vm_exec schema=07119eb811500ee2 entry=25aac7d0a072fd48",
            "mac_vm_clear_notifications schema=efddc7bd8bbcef73 entry=6fb5273fe5d1ada0",
            "mac_vm_computer schema=5b019c8d2edaf6d5 entry=ad70ccae8f532d76",
            "mac_vm_computer_batch schema=32a96e0257f426b4 entry=5301f942f4ab15cc",
            "mac_vm_control schema=4d5fd8423250daea entry=ab4dc96a4c1f797b",
            "mac_vm_exec schema=6fb3ef4eb4c2e01b entry=ee258248c462c203",
            "mac_vm_request_operator schema=2782e26cc862a49c entry=41ce520652ef3889",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "no-grants": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "no-monitor-sink": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=d5db3d672aa6fd0e entry=d8d2f454a95aeec3",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "host-exec": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=d5db3d672aa6fd0e entry=d8d2f454a95aeec3",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "mac-exec": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "mac_vm_control schema=4d5fd8423250daea entry=ab4dc96a4c1f797b",
            "mac_vm_exec schema=6fb3ef4eb4c2e01b entry=ee258248c462c203",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "mac-computer": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "mac_vm_clear_notifications schema=efddc7bd8bbcef73 entry=6fb5273fe5d1ada0",
            "mac_vm_computer schema=5b019c8d2edaf6d5 entry=ad70ccae8f532d76",
            "mac_vm_computer_batch schema=32a96e0257f426b4 entry=5301f942f4ab15cc",
            "mac_vm_control schema=4d5fd8423250daea entry=ab4dc96a4c1f797b",
            "mac_vm_request_operator schema=2782e26cc862a49c entry=41ce520652ef3889",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "linux-exec": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "linux_vm_control schema=4d5fd8423250daea entry=c3e120f30a454e07",
            "linux_vm_exec schema=07119eb811500ee2 entry=25aac7d0a072fd48",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "linux-computer": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "linux_vm_computer schema=836370b070be17c9 entry=673664c6fac1181a",
            "linux_vm_computer_batch schema=a27394d176fe2cb1 entry=5d7c199fd2e2e9af",
            "linux_vm_control schema=4d5fd8423250daea entry=c3e120f30a454e07",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "agent-containers": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "linux_container schema=b519f989b1fd78f0 entry=c19e72622a0a6dde",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "all-grants-no-managers": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=d5db3d672aa6fd0e entry=d8d2f454a95aeec3",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "all-grants-container-manager-only": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=d5db3d672aa6fd0e entry=d8d2f454a95aeec3",
            "linux_container schema=b519f989b1fd78f0 entry=c19e72622a0a6dde",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "all-grants-vm-manager-only": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=d5db3d672aa6fd0e entry=d8d2f454a95aeec3",
            "linux_vm_computer schema=836370b070be17c9 entry=673664c6fac1181a",
            "linux_vm_computer_batch schema=a27394d176fe2cb1 entry=5d7c199fd2e2e9af",
            "linux_vm_control schema=4d5fd8423250daea entry=c3e120f30a454e07",
            "linux_vm_exec schema=07119eb811500ee2 entry=25aac7d0a072fd48",
            "mac_vm_clear_notifications schema=efddc7bd8bbcef73 entry=6fb5273fe5d1ada0",
            "mac_vm_computer schema=5b019c8d2edaf6d5 entry=ad70ccae8f532d76",
            "mac_vm_computer_batch schema=32a96e0257f426b4 entry=5301f942f4ab15cc",
            "mac_vm_control schema=4d5fd8423250daea entry=ab4dc96a4c1f797b",
            "mac_vm_exec schema=6fb3ef4eb4c2e01b entry=ee258248c462c203",
            "mac_vm_request_operator schema=2782e26cc862a49c entry=41ce520652ef3889",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "worker-all-grants": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=d5db3d672aa6fd0e entry=d8d2f454a95aeec3",
            "linux_container schema=b519f989b1fd78f0 entry=c19e72622a0a6dde",
            "linux_vm_computer schema=836370b070be17c9 entry=673664c6fac1181a",
            "linux_vm_computer_batch schema=a27394d176fe2cb1 entry=5d7c199fd2e2e9af",
            "linux_vm_control schema=4d5fd8423250daea entry=c3e120f30a454e07",
            "linux_vm_exec schema=07119eb811500ee2 entry=25aac7d0a072fd48",
            "mac_vm_clear_notifications schema=efddc7bd8bbcef73 entry=6fb5273fe5d1ada0",
            "mac_vm_computer schema=5b019c8d2edaf6d5 entry=ad70ccae8f532d76",
            "mac_vm_computer_batch schema=32a96e0257f426b4 entry=5301f942f4ab15cc",
            "mac_vm_control schema=4d5fd8423250daea entry=ab4dc96a4c1f797b",
            "mac_vm_exec schema=6fb3ef4eb4c2e01b entry=ee258248c462c203",
            "mac_vm_request_operator schema=2782e26cc862a49c entry=41ce520652ef3889",
            "nucleic_ask_supervisor schema=a117fd958579aa9d entry=e1b715d0f8e66aa0",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
    ]
}
