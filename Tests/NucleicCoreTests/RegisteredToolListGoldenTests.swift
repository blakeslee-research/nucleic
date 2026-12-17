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

    // MARK: Report routes

    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var kinds: [AgentEvent.Kind] = []
        func record(_ kind: AgentEvent.Kind) { lock.withLock { kinds.append(kind) } }
        var all: [AgentEvent.Kind] { lock.withLock { kinds } }
    }

    // MARK: Pinned

    static let golden: [String: [String]] = [
        "all-grants": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=dbe74f59fa440db0 entry=f8982c10abeefca7",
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
            "host_exec schema=dbe74f59fa440db0 entry=f8982c10abeefca7",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "host-exec": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=dbe74f59fa440db0 entry=f8982c10abeefca7",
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
            "host_exec schema=dbe74f59fa440db0 entry=f8982c10abeefca7",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "all-grants-container-manager-only": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=dbe74f59fa440db0 entry=f8982c10abeefca7",
            "linux_container schema=b519f989b1fd78f0 entry=c19e72622a0a6dde",
            "nucleic_ask_user schema=e2ae8821812032f8 entry=0496f0ff636545e2",
            "nucleic_monitor schema=efff7df48fd23524 entry=e624e3b6dc72dcf2",
            "nucleic_review_plan schema=a995e8c8dc17458a entry=d083828a2879f704",
        ],
        "all-grants-vm-manager-only": [
            "copy_artifact schema=a21880263c450d4d entry=1a628e772c580e77",
            "host_exec schema=dbe74f59fa440db0 entry=f8982c10abeefca7",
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
            "host_exec schema=dbe74f59fa440db0 entry=f8982c10abeefca7",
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
