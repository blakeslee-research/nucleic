import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import Testing

/// A2 P11b: what a plugin's backend is built from. A host built from a `BackendHostFactory` resolves
/// every port to the factory's; a hostless embedder's fallbacks stand in only where no runtime host
/// supplies one; `leaseRun` lets the host adopt first and carries the host's run scope.
@Suite struct AgentBackendHostTests {
    private let session = SessionID(rawValue: "host-session")

    /// A `FakeRuntimeHost` as a `BackendHostFactory`.
    struct Factory: BackendHostFactory {
        let base = FakeRuntimeHost(gate: FakeEditGate())
        let processHost = AgentProcessHost()
        func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
            base.approvals(for: session)
        }
        var approvalPolicy: any HydrangeaApprovalPolicy { base.approvalPolicy }
        var credentials: any HydrangeaCredentialPort { base.credentials }
        var workspaces: any HydrangeaWorkspaceExecPort { base.workspaces }
        var toolEndpoint: any HydrangeaToolEndpointPort { base.toolEndpoint }
        var supervision: any HydrangeaProcessSupervisionPort { base.supervision }
        var editGate: (any HydrangeaEditGatePort)? { base.editGate }
        func makeProcessHost() -> AgentProcessHost { processHost }
    }

    /// Counts how often the embedder's fallbacks are built.
    final class Builds: @unchecked Sendable {
        private let lock = NSLock()
        private var endpoints = 0
        private var workspaces = 0
        func endpoint() { lock.withLock { endpoints += 1 } }
        func workspace() { lock.withLock { workspaces += 1 } }
        var endpointBuilds: Int { lock.withLock { endpoints } }
        var workspaceBuilds: Int { lock.withLock { workspaces } }
    }

    private func hostless(
        builds: Builds, endpoint: FakeToolEndpoint, gate: FakeEditGate? = nil,
        policy: FakeApprovalPolicy = FakeApprovalPolicy(), adoption: (any AgentLeaseAdoption)? = nil,
        hostPolicy: AgentHostPolicy = AgentHostPolicy()
    ) -> AgentBackendHost {
        let workspace = FakeWorkspaceExec()
        return AgentBackendHost(
            runtime: nil, hostRuns: AgentProcessHost(), approvals: FakeApprovalBroker(),
            adoption: adoption, policy: hostPolicy,
            toolEndpoint: {
                builds.endpoint()
                return endpoint
            },
            workspaces: { _ in
                builds.workspace()
                return workspace
            },
            editGate: gate, approvalPolicy: policy)
    }

    private func run(_ extensions: RunExtensions = RunExtensions(), hostExec: Bool = false) -> RunSpec {
        RunSpec(
            sessionID: session, worktree: "/tmp/w", prompt: AgentInput(parts: []),
            allowHostExec: hostExec, extensions: extensions)
    }

    // MARK: Resolution

    @Test func aFactoryHostResolvesEveryPortToTheFactory() async throws {
        let factory = Factory()
        let broker = factory.approvals(for: session)
        let host = AgentBackendHost(factory: factory, approvals: broker)
        #expect(host.runtime != nil)
        #expect(host.toolEndpoint() as? FakeToolEndpoint === factory.base.endpoint)
        #expect(host.workspaces(endpoint: host.toolEndpoint()) as? FakeWorkspaceExec
            === factory.base.workspaceExec)
        #expect(host.editGate as? FakeEditGate === factory.base.gate)
        #expect(host.approvalPolicy is FakeApprovalPolicy)
        #expect(host.credentials is FakeCredentialPort)
        #expect(host.approvals as? FakeApprovalBroker === broker as? FakeApprovalBroker)
        // The factory's process host launches the backend's host runs.
        #expect(host.hostRuns as? AgentProcessHost === factory.processHost)
        // The defaults: no adoption seam, the plain product policy.
        #expect(host.adoption == nil)
        #expect(host.policy.gatedServerName == "host")
    }

    @Test func aHostlessEmbedderGetsItsOwnPortsAndNoCredentials() async {
        let builds = Builds()
        let endpoint = FakeToolEndpoint()
        let gate = FakeEditGate()
        let host = hostless(
            builds: builds, endpoint: endpoint, gate: gate,
            policy: FakeApprovalPolicy(explicit: ["Bash"]))
        // Nothing is built before a backend asks.
        #expect(builds.endpointBuilds == 0 && builds.workspaceBuilds == 0)
        #expect(host.toolEndpoint() as? FakeToolEndpoint === endpoint)
        #expect(host.workspaces(endpoint: endpoint) is FakeWorkspaceExec)
        #expect(builds.endpointBuilds == 1 && builds.workspaceBuilds == 1)
        #expect(host.editGate as? FakeEditGate === gate)
        #expect(host.approvalPolicy.requiresExplicitUserDecision(toolName: "Bash", input: .null))
        #expect(host.credentials == nil)
    }

    @Test func aRuntimeHostWithoutAGateFallsBackToTheEmbeddersGate() {
        let gate = FakeEditGate()
        let runtime = FakeRuntimeHost()  // no gate
        let host = AgentBackendHost(
            runtime: runtime, hostRuns: AgentProcessHost(), approvals: FakeApprovalBroker(),
            toolEndpoint: { FakeToolEndpoint() }, workspaces: { _ in FakeWorkspaceExec() },
            editGate: gate, approvalPolicy: FakeApprovalPolicy(explicit: ["x"]))
        #expect(host.editGate as? FakeEditGate === gate)
        // The runtime's policy and endpoint win over the embedder's.
        #expect(!host.approvalPolicy.requiresExplicitUserDecision(toolName: "x", input: .null))
        #expect(host.toolEndpoint() as? FakeToolEndpoint === runtime.endpoint)
    }

    // MARK: Leasing

    actor Adopted: AgentLeaseAdoption {
        private(set) var sessions: [SessionID] = []
        func adopt(session: SessionID, on endpoint: any HydrangeaToolEndpointPort) async {
            // The lease has not been taken yet when the host adopts.
            if let fake = endpoint as? FakeToolEndpoint { #expect(await fake.active.isEmpty) }
            sessions.append(session)
        }
    }

    enum ScopeKey: RunExtensionKey { static let defaultValue = "" }

    @Test func leaseRunAdoptsFirstAndCarriesTheHostsRunScope() async throws {
        let builds = Builds()
        let endpoint = FakeToolEndpoint()
        let adopted = Adopted()
        let host = hostless(
            builds: builds, endpoint: endpoint, adoption: adopted,
            hostPolicy: AgentHostPolicy(leaseExtensions: { run in
                var scoped = run.extensions
                scoped[ScopeKey.self] = "scoped:" + run.extensions[ScopeKey.self]
                return scoped
            }))
        var extensions = RunExtensions()
        extensions[ScopeKey.self] = "own"
        let lease = try await endpoint.leaseRun(
            run(extensions, hostExec: true), backend: .claudeCode, placement: .host, host: host,
            callbacks: ToolEndpointCallbacks())
        #expect(await adopted.sessions == [session])
        let request = try #require(await endpoint.active[lease.token])
        #expect(request.sessionID == session)
        #expect(request.backend == .claudeCode)
        #expect(request.grants == PlatformToolGrants(hostExec: true))
        #expect(request.extensions[ScopeKey.self] == "scoped:own")
    }

    @Test func withoutASeamOrScopeTheRunsOwnExtensionsTravel() async throws {
        let endpoint = FakeToolEndpoint()
        let host = hostless(builds: Builds(), endpoint: endpoint)
        var extensions = RunExtensions()
        extensions[ScopeKey.self] = "own"
        let lease = try await endpoint.leaseRun(
            run(extensions), backend: .codex, placement: .host, host: host,
            callbacks: ToolEndpointCallbacks())
        let request = try #require(await endpoint.active[lease.token])
        #expect(request.extensions[ScopeKey.self] == "own")
        #expect(request.grants == PlatformToolGrants())
    }

    // MARK: Small kit values

    @Test func anEditClearanceRefusesEverythingButClear() {
        #expect(EditClearance.clear.agentRefusal == nil)
        #expect(EditClearance.wait(note: "held by w2").agentRefusal == "held by w2")
        #expect(EditClearance.deny(reason: "outside the project").agentRefusal == "outside the project")
    }

    @Test func theRelayedControlSocketIsTheGuestContractsControlSocket() {
        func spec(_ sockets: [ContainerSpec.RelayedSocket]) -> ContainerSpec {
            ContainerSpec(
                name: "box", image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
                agentHomeStaging: "/s", agentHomeWritable: "/h", relayedSockets: sockets)
        }
        #expect(spec([]).relayedControlSocketPath == nil)
        #expect(spec([.init(name: "proxy", hostPath: "/p.sock")]).relayedControlSocketPath == nil)
        #expect(spec([
            .init(name: "proxy", hostPath: "/p.sock"),
            .init(name: WorkspaceGuestContract.controlSocketName, hostPath: "/c.sock"),
        ]).relayedControlSocketPath == "/c.sock")
    }

    // MARK: The host's product policy

    @Test func thePlainPolicyIsAHostWithNoProductPolicy() async {
        let policy = AgentHostPolicy()
        #expect(policy.scopeDenial == nil)
        #expect(policy.arbitrateEdit == nil)
        #expect(policy.requiresExplicitUserDecision == nil)
        #expect(policy.shellWriteDenialWithoutGate("rm -rf /") == nil)
        #expect(!policy.allowsExternalMCP("any-model"))
        #expect(policy.hostRunEnvironment().environment.isEmpty)
        #expect(policy.nativeRolesWithoutLease(run(), .claudeCode).isEmpty)
        #expect(policy.debugStderrKey == nil)
        #expect(policy.gatedServerName == "host")
        #expect(policy.clientName == "hydrangea")
        #expect(policy.instructionsLabel == "Environment instructions")
        #expect(policy.endedSessionEditDenial == "This session has ended; stop editing.")
        #expect(!policy.stepBoundaries)
        #expect(policy.abnormalExitMessage("agent", 2, "  boom\n", false)
            == "agent exited with status 2: boom")
    }

    @Test func explicitDecisionsAreTheHostsRuleElseTheBackendsPolicy() {
        let fallback = FakeApprovalPolicy(explicit: ["Bash"])
        let plain = AgentHostPolicy()
        #expect(plain.requiresExplicitUserDecision(toolName: "Bash", input: .null, fallback: fallback))
        #expect(!plain.requiresExplicitUserDecision(toolName: "Read", input: .null, fallback: fallback))
        let ruled = AgentHostPolicy(requiresExplicitUserDecision: { name, _ in name == "Read" })
        #expect(!ruled.requiresExplicitUserDecision(toolName: "Bash", input: .null, fallback: fallback))
        #expect(ruled.requiresExplicitUserDecision(toolName: "Read", input: .null, fallback: fallback))
    }

    @Test func autoModeAnswersEverythingButExplicitDecisions() {
        #expect(AgentHostPolicy.shouldAutoApprove(autoApprove: true, risk: .readOnly))
        #expect(AgentHostPolicy.shouldAutoApprove(autoApprove: true, risk: .write))
        #expect(!AgentHostPolicy.shouldAutoApprove(autoApprove: false, risk: .readOnly))
        #expect(AgentHostPolicy.shouldAutoApprove(autoApprove: true, risk: .destructive))
        #expect(AgentHostPolicy.shouldAutoApprove(autoApprove: true, risk: .unknown))
        #expect(!AgentHostPolicy.shouldAutoApprove(autoApprove: false, risk: .destructive))
        #expect(!AgentHostPolicy.shouldAutoApprove(
            autoApprove: true, risk: .readOnly, requiresExplicitUserDecision: true))
    }

    @Test func sigkillIsEither137OrMinusNine() {
        #expect(AgentHostPolicy.isSIGKILL(137))
        #expect(AgentHostPolicy.isSIGKILL(-9))
        #expect(!AgentHostPolicy.isSIGKILL(9))
        #expect(!AgentHostPolicy.isSIGKILL(1))
        #expect(AgentHostPolicy.plainAbnormalExitMessage(
            tool: "codex", exitCode: 137, stderrTail: "", containerized: true)
            == "codex was killed (SIGKILL)")
        let up = WorkspaceExitDiagnosis(running: true, oomKills: nil, sample: nil)
        let down = WorkspaceExitDiagnosis(running: false, oomKills: 1, sample: nil)
        #expect(AgentHostPolicy.plainContainerKillMessage(tool: "grok", diagnosis: up, stderrTail: "")
            == "grok was killed (SIGKILL); the workspace is still running.")
        #expect(AgentHostPolicy.plainContainerKillMessage(tool: "grok", diagnosis: down, stderrTail: "x")
            == "grok was killed (SIGKILL); the workspace is down: x")
    }

    // MARK: The step-boundary switch

    private func scratchDefaults() -> UserDefaults {
        let name = "AgentBackendHostTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func theStepSwitchIsTriStateWithTheEnvironmentFirst() {
        let toggle = StepBoundarySwitch(environmentKey: "HOST_STEPS", defaultsKey: "host.steps")
        let defaults = scratchDefaults()
        #expect(toggle.explicitSetting(environment: [:], defaults: defaults) == nil)
        #expect(!toggle.resolve(environment: [:], defaults: defaults))
        for word in ["on", "1", "true", "yes", "ON"] {
            #expect(toggle.resolve(environment: ["HOST_STEPS": word], defaults: defaults))
        }
        for word in ["off", "0", "false", "no"] {
            #expect(toggle.explicitSetting(environment: ["HOST_STEPS": word], defaults: defaults) == false)
        }
        defaults.set("on", forKey: "host.steps")
        #expect(toggle.resolve(environment: [:], defaults: defaults))
        #expect(!toggle.resolve(environment: ["HOST_STEPS": "off"], defaults: defaults))
        // An unrecognized word keeps the compiled default.
        let onByDefault = StepBoundarySwitch(
            environmentKey: "HOST_STEPS", defaultsKey: "host.steps", compiledDefault: true)
        #expect(onByDefault.explicitSetting(environment: ["HOST_STEPS": "perhaps"], defaults: defaults) == nil)
        #expect(onByDefault.resolve(environment: ["HOST_STEPS": "perhaps"], defaults: defaults))
    }

    // MARK: The event port

    @Test func theEventPortKeepsOrderAndStampsTheCurrentSession() async throws {
        func text(_ value: String) -> AgentEvent.Kind {
            .assistantText(TextChunk(messageID: "m", text: value, isPartial: false))
        }
        let port = AgentEventPort(backend: .grok)
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        port.emit(text("dropped"), nativeType: nil, at: at)  // no stream yet
        let (stream, continuation) = AsyncThrowingStream<AgentEvent, Error>.makeStream()
        port.setContinuation(continuation)
        port.setSessionID(session)
        port.emit(text("one"), nativeType: "a", at: at)
        port.emit(text("two"), nativeType: "b", at: at)
        port.setContinuation(nil)
        port.emit(text("after"), nativeType: nil, at: at)  // the stream ended
        continuation.finish()
        var events: [AgentEvent] = []
        for try await event in stream { events.append(event) }
        #expect(events.map(\.kind) == [text("one"), text("two")])
        #expect(events.count == 2 && events[0].seq < events[1].seq)
        #expect(events.allSatisfy { $0.sessionID == session && $0.backend == .grok })
        #expect(events.map(\.nativeType) == ["a", "b"])
    }
}
