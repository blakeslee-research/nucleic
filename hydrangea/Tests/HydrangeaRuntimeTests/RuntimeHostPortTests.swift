import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import Testing

/// The port semantics every runtime host owes a backend, exercised against `FakeRuntimeHost`.
@Suite struct RuntimeHostPortTests {
    private let session = SessionID(rawValue: "port-session")

    private func request(_ id: String, at seconds: TimeInterval) -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(rawValue: id), sessionID: session, toolCallID: nil, toolName: "Bash",
            input: .object(["command": .string("ls")]), title: "Run ls", risk: .execute,
            createdAt: Date(timeIntervalSince1970: seconds))
    }

    /// Wait until the broker has `count` requests parked (the waiters suspend asynchronously).
    private func awaitOutstanding(_ broker: any HydrangeaApprovalBroker, count: Int) async {
        for _ in 0..<2_000 {
            if await broker.outstandingRequests().count == count { return }
            await Task.yield()
        }
        Issue.record("broker never reached \(count) outstanding requests")
    }

    // MARK: Approvals

    @Test func approvalFirstResponderWins() async {
        let host = FakeRuntimeHost()
        let broker = host.approvals(for: session)
        let req = request("a1", at: 1)
        let waiter = Task { await broker.waitForDecision(req) }
        await awaitOutstanding(broker, count: 1)

        #expect(await broker.resolve(req.id, .allow(), by: "phone") == .resolved)
        #expect(await broker.resolve(req.id, .deny(reason: "late"), by: "mac") == .alreadyResolved)
        #expect(await broker.resolve(ApprovalID(rawValue: "nope"), .allow(), by: "mac") == .unknownID)

        let resolved = await waiter.value
        #expect(resolved.decidedBy == "phone")
        #expect(resolved.decision == .allow())
        #expect(await broker.outstandingRequests().isEmpty)
    }

    @Test func cancelOutstandingResumesEveryWaiterWithADeny() async {
        let host = FakeRuntimeHost()
        let broker = host.approvals(for: session)
        let first = Task { await broker.waitForDecision(request("c1", at: 1)) }
        let second = Task { await broker.waitForDecision(request("c2", at: 2)) }
        await awaitOutstanding(broker, count: 2)

        await broker.cancelOutstanding(reason: "session ended")
        for waiter in [first, second] {
            let resolved = await waiter.value
            #expect(resolved.decision == .deny(reason: "session ended"))
            #expect(resolved.decidedBy == "system")
        }
        #expect(await broker.outstandingRequests().isEmpty)
    }

    @Test func outstandingRequestsAreOldestFirst() async {
        let host = FakeRuntimeHost()
        let broker = host.approvals(for: session)
        let later = Task { await broker.waitForDecision(request("o2", at: 20)) }
        await awaitOutstanding(broker, count: 1)
        let earlier = Task { await broker.waitForDecision(request("o1", at: 10)) }
        await awaitOutstanding(broker, count: 2)

        #expect(await broker.outstandingRequests().map(\.id.rawValue) == ["o1", "o2"])
        await broker.cancelOutstanding(reason: "done")
        _ = await (later.value, earlier.value)
    }

    @Test func fakeBrokerMeetsTheSharedContract() async {
        #expect(await RuntimePortContract.checkApprovalBroker { FakeApprovalBroker() } == [])
    }

    @Test func brokersArePerSession() {
        let host = FakeRuntimeHost()
        let a = host.approvals(for: SessionID(rawValue: "a")) as? FakeApprovalBroker
        let a2 = host.approvals(for: SessionID(rawValue: "a")) as? FakeApprovalBroker
        let b = host.approvals(for: SessionID(rawValue: "b")) as? FakeApprovalBroker
        #expect(a != nil && a === a2)
        #expect(a !== b)
    }

    @Test func autoApprovalRespectsRiskAndExplicitDecisions() {
        let policy = FakeApprovalPolicy(
            risks: ["Read": .readOnly, "Bash": .execute, "rm": .destructive],
            explicit: ["AskUserQuestion"])
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "Read", input: .null))
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "Bash", input: .null))
        #expect(!policy.shouldAutoApprove(autoApprove: false, toolName: "Read", input: .null))
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "rm", input: .null))
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "Mystery", input: .null))
        #expect(!policy.shouldAutoApprove(autoApprove: false, toolName: "rm", input: .null))
        #expect(!policy.shouldAutoApprove(autoApprove: true, toolName: "AskUserQuestion", input: .null))
    }

    // MARK: Tool endpoint

    @Test func leaseAndReleaseBookkeeping() async throws {
        let host = FakeRuntimeHost()
        let endpoint = host.endpoint
        await endpoint.advertise([
            AdvertisedTool(name: "host_exec", qualifiedName: "mcp__host__host_exec", approvalGated: true)
        ])
        let request = ToolEndpointRequest(
            sessionID: session, backend: .claudeCode, placement: .host,
            grants: PlatformToolGrants(hostExec: true), extensions: RunExtensions())
        let lease = try await host.toolEndpoint.lease(
            request,
            callbacks: ToolEndpointCallbacks(preToolUse: { call in
                call.toolName == "Bash" ? .deny(reason: "no shell") : .allow
            }))
        #expect(lease.tools.map(\.name) == ["host_exec"])
        #expect(await endpoint.active.count == 1)

        let gate = await endpoint.callbacks(for: lease.token)?.preToolUse
        #expect(await gate?(PreToolUseCall(toolName: "Bash", input: .null, toolUseID: nil, cwd: nil))
            == .deny(reason: "no shell"))

        let call = ToolCall(toolCallID: "t", name: "host_exec", input: .null)
        await host.toolEndpoint.skipToolCall(lease, call: call)
        #expect(await endpoint.skipped == [call])

        await host.toolEndpoint.release(lease)
        #expect(await endpoint.active.isEmpty)
        #expect(await endpoint.callbacks(for: lease.token) == nil)
        await host.toolEndpoint.skipToolCall(lease, call: call)
        #expect(await endpoint.skipped.count == 1)
    }

    /// A host that holds nothing per session (the fake) takes the port's defaults for the A2 control
    /// requirements: no server handle, nothing armed, nothing to stop, and the calls are harmless.
    @Test func sessionControlsDefaultToNothingHeld() async throws {
        let host = FakeRuntimeHost()
        let port = host.toolEndpoint
        let lease = try await port.lease(
            ToolEndpointRequest(
                sessionID: session, backend: .codex, placement: .host, grants: PlatformToolGrants(),
                extensions: RunExtensions()),
            callbacks: ToolEndpointCallbacks())
        #expect(await port.leasedServer(lease) == nil)
        await port.noteHostShellSocket(lease, path: "/tmp/shell.sock")
        await port.noteStopRequested(session: session)
        await port.interruptProcesses(session: session)
        await port.resolveProcessStall(session: session, stallID: "s", kill: true)
        #expect(await port.stopArmedMonitors(session: session).isEmpty)
        #expect(await !port.hasArmedMonitors(session: session))
        #expect(await !port.hasMonitorSink(session: session))
        await port.endSession(session)
        // The lease is untouched by the session calls; only `release` ends it.
        #expect(await host.endpoint.active.count == 1)
        await port.release(lease)
    }

    @Test func grantsMirrorTheSpec() {
        let run = RunSpec(
            sessionID: session, worktree: "/wt", prompt: AgentInput(text: "x"),
            allowHostExec: true, allowLinuxVMComputer: true, vmShareRoots: ["/repo"],
            extensions: RunExtensions())
        #expect(PlatformToolGrants(run)
            == PlatformToolGrants(hostExec: true, linuxVMComputer: true, vmShareRoots: ["/repo"]))
    }

    // MARK: Supervision

    @Test func supervisionEndStopsReports() async {
        let host = FakeRuntimeHost()
        let reports = ReportBox()
        let token = await host.supervision.supervise(
            FakeProcessHandle(), session: session, label: "make", config: .default,
            onStall: { await reports.append($0) })
        #expect(await host.supervisor.reportStall(token, idleNanos: 5))
        await host.supervision.end(token)
        #expect(await !host.supervisor.reportStall(token, idleNanos: 6))
        #expect(await reports.all == [ProcessStallReport(stallID: token.id, label: "make", idleNanos: 5)])
        #expect(await host.supervisor.activeCount == 0)
    }

    // MARK: Workspaces, credentials, edit gate

    @Test func workspaceLossSettlesAttachedRunsUntilReleased() async throws {
        let host = FakeRuntimeHost()
        let spec = ContainerSpec(
            name: "c", image: "i", mounts: [], workdir: "/wt", env: [:], idleTimeout: 1,
            agentHomeStaging: "/s", agentHomeWritable: "/w")
        let workspace = try await host.workspaces.prepare(.container(spec), session: session, endpoint: nil)
        #expect(workspace.containerName == "c")
        let lost = ReportBox()
        let attachment = await host.workspaces.attachRun(workspace) {
            await lost.append(ProcessStallReport(stallID: "lost", label: "", idleNanos: 0))
        }
        #expect(attachment != nil)
        await host.workspaceExec.loseWorkspace()
        #expect(await lost.all.count == 1)

        let hostWorkspace = try await host.workspaces.prepare(.host, session: session, endpoint: nil)
        let hostAttachment = await host.workspaces.attachRun(hostWorkspace, onLost: {})
        #expect(hostAttachment == nil)
        let handle = try await host.workspaces.launch(
            ProcessSpec(executable: "/bin/true", args: [], cwd: "/"), in: hostWorkspace, as: nil)
        #expect(await handle.wait() == 0)
        await host.workspaces.release(workspace, attachment: attachment)
        #expect(await host.workspaceExec.released == [attachment])
    }

    @Test func vmPlacementIsAdditiveAndPreparesWithoutAContainerName() async throws {
        let host = FakeRuntimeHost()
        let vm = VMSpec(
            name: "guest", guestOS: .linux, cpus: 2, memoryGiB: 4, workdir: "/home/agent",
            idleTimeout: 60, guestUser: "agent")
        #expect(WorkspacePlacement.vm(vm) == .vm(vm))
        #expect(WorkspacePlacement.vm(vm) != .host)
        let workspace = try await host.workspaces.prepare(.vm(vm), session: session, endpoint: nil)
        #expect(workspace.placement == .vm(vm))
        #expect(workspace.workdir == "/home/agent")
        #expect(workspace.containerName == nil)
        #expect(await host.workspaceExec.prepared.last?.1 == .vm(vm))
    }

    @Test func leaseIDsDefaultToNilAndTakePartInEquality() {
        let id = UUID()
        let bare = PreparedWorkspace(placement: .host, workdir: "/")
        #expect(bare.leaseID == nil)
        let leased = PreparedWorkspace(placement: .host, workdir: "/", leaseID: id)
        #expect(leased.leaseID == id)
        #expect(leased != bare)

        let attachment = WorkspaceRunAttachment(id: "a")
        #expect(attachment.leaseID == nil)
        let correlated = WorkspaceRunAttachment(id: "a", leaseID: id)
        #expect(correlated.leaseID == id)
        #expect(correlated != attachment)
        #expect(Set([attachment, correlated]).count == 2)
    }

    @Test func credentialsAreKeyedByTheSDKVocabulary() async throws {
        let host = FakeRuntimeHost(
            credentials: FakeCredentialPort(
                tokens: [.claudeOAuth: "tok"], environment: [.codex: ["CODEX_HOME": "/h"]],
                plans: [.codexAuth: "pro"]))
        #expect(await host.credentials.freshAccessToken(.claudeOAuth) == "tok")
        #expect(await host.credentials.freshAccessToken(.anthropicAPIKey) == nil)
        #expect(try await host.credentials.agentEnvironment(for: .codex, placement: .host)
            == ["CODEX_HOME": "/h"])
        #expect(await host.credentials.subscriptionPlan(.codexAuth) == "pro")
    }

    @Test func editGateIsOptionalAndArbitrates() async throws {
        #expect(FakeRuntimeHost().editGate == nil)
        let host = FakeRuntimeHost(gate: FakeEditGate(contendedFiles: ["a.swift"], outOfScope: ["/x"]))
        let gate = try #require(host.editGate)
        #expect(await gate.clearEdit(session: session, task: "t", files: ["b.swift"], toolCallID: nil) == .clear)
        #expect(await gate.clearEdit(session: session, task: "t", files: ["a.swift"], toolCallID: nil)
            == .wait(note: "held: a.swift"))
        #expect(await gate.checkScope(session: session, paths: ["/x", "/y"])?.paths == ["/x"])
        await gate.observe(.gitOp(argv: ["git", "status"], exitCode: 0), session: session)
        #expect(await host.gate?.observations == [.gitOp(argv: ["git", "status"], exitCode: 0)])
    }

    /// A2 P6: a host whose workspace port has only the D5 requirements still serves the run
    /// supervision a backend now calls through `host.workspaces`: the loss callback over `onLost`
    /// with the generic message and the attachment `attachRun` returned, a no-op activity note, and
    /// a detach that leaves the attachment for `release`.
    @Test func runSupervisionDefaultsThroughTheHostsWorkspacePort() async throws {
        let host = FakeRuntimeHost()
        let spec = ContainerSpec(
            name: "box", image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
        let workspace = try await host.workspaces.prepare(
            .container(spec), session: session, endpoint: nil)
        let seen = LossBox()
        let attachment = try #require(
            await host.workspaces.attachRun(workspace) { loss in
                await seen.append(loss.attachment, loss.message, loss.isCurrent())
            })
        host.workspaces.noteRunActivity(
            attachment, .modelStreamOpen, atUptimeNanos: 1, expectsActivity: true)
        await host.workspaceExec.loseWorkspace()
        #expect(await seen.all.count == 1)
        #expect(await seen.all.first?.0 == attachment)
        #expect(await seen.all.first?.1 == WorkspaceRunLoss.genericMessage)
        #expect(await seen.all.first?.2 == true)
        await host.workspaces.detachRun(workspace, attachment: attachment)
        await host.workspaces.release(workspace, attachment: attachment)
        #expect(await host.workspaceExec.released == [attachment])
        // A host workspace has nothing to attach.
        let local = try await host.workspaces.prepare(.host, session: session, endpoint: nil)
        #expect(await host.workspaces.attachRun(local) { _ in } == nil)
    }

    /// A2 P9 prerequisites: a port with only the earlier requirements claims no containers (so a
    /// plugin keeps its run on the host), launches an observed spawn as a plain launch with no
    /// phase reported, has no control-plane verdict, and ignores a recovery request.
    @Test func capabilityObservationAndRecoveryDefaults() async throws {
        let host = FakeRuntimeHost()
        #expect(!host.workspaces.servesContainers)
        let spec = ContainerSpec(
            name: "box", image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
        let workspace = try await host.workspaces.prepare(
            .container(spec), session: session, endpoint: nil)
        let phases = PhaseBox()
        let launched = ProcessSpec(executable: "agent", args: ["-x"], cwd: "/w", env: ["K": "v"])
        let handle = try await host.workspaces.launch(
            launched, in: workspace, as: nil,
            observing: WorkspaceSpawnObservation(attemptID: "attempt-1") { report in
                Task { await phases.append(report) }
            })
        #expect(await handle.wait() == 0)
        #expect(await host.workspaceExec.launched.map(\.executable) == ["agent"])
        #expect(await host.workspaceExec.launched.first?.env == ["K": "v"])
        #expect(await phases.all.isEmpty)
        #expect(await host.workspaces.probeControlPlane(workspace) == nil)
        await host.workspaces.requestRecovery(workspace, .controlPlane)
        await host.workspaces.requestRecovery(workspace, .network(hostname: "example.com"))
        #expect(WorkspaceRecovery.network(hostname: "a") != .network(hostname: "b"))
        await host.workspaces.release(workspace, attachment: nil)
    }
}

private actor PhaseBox {
    private(set) var all: [WorkspaceExecPhaseReport] = []
    func append(_ report: WorkspaceExecPhaseReport) { all.append(report) }
}

private actor LossBox {
    private(set) var all: [(WorkspaceRunAttachment, String, Bool)] = []
    func append(_ attachment: WorkspaceRunAttachment, _ message: String, _ current: Bool) {
        all.append((attachment, message, current))
    }
}

private actor ReportBox {
    private(set) var all: [ProcessStallReport] = []
    func append(_ report: ProcessStallReport) { all.append(report) }
}
