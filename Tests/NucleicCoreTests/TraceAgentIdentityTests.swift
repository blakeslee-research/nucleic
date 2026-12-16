import Foundation
import HydrangeaCore
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode
@testable import NucleicCore

// MARK: - Test doubles

private struct IdentityHandle: ProcessHandle {
    let pid: Int32
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { pid }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

private actor IdentityProvider: WorkspaceExecProvider {
    var execs: [WorkspaceExec] = []
    var pid: Int32 = 4_321

    func setPID(_ pid: Int32) { self.pid = pid }

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        WorkspaceLease(
            workspace: WorkspaceID(name: spec.logicalName ?? "host", workspaceClass: spec.workspaceClass),
            physicalName: "phys-\(spec.logicalName ?? "host")", generation: 1, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind, acquiredAt: Date())
    }

    func release(_ lease: WorkspaceLease) async {}

    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        WorkspaceRunAttachment(id: "run-1")
    }

    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        execs.append(exec)
        return IdentityHandle(pid: pid)
    }

    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }
}

private struct IdentityLauncher: WorkspaceProcessLauncher {
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle { IdentityHandle(pid: 77) }
}

private final class IdentityEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentExecTap.Event] = []
    func add(_ event: AgentExecTap.Event) { lock.withLock { items.append(event) } }
    var started: [AgentExecTap.Launch] {
        lock.withLock { items.compactMap { if case .started(let l) = $0 { l } else { nil } } }
    }
    var ended: [AgentExecTap.Launch] {
        lock.withLock { items.compactMap { if case .ended(let l) = $0 { l } else { nil } } }
    }
}

private final class IdentityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: UInt64
    init(_ ms: UInt64) { self.ms = ms }
    var value: UInt64 { lock.withLock { ms } }
    func advance(_ by: UInt64) { lock.withLock { ms += by } }
}

/// OPT-TRACE-IDENTITY in the app: the port reports the agent CLI's start and end through the tap
/// (and does nothing without a listener); the feed turns that into the marker, the live-agent
/// identity the agent's shell is filed under, and the confirmed pid; the shell, kernel and
/// declaration producers agree on one id; and the whole run reads as designed through a real node.
@MainActor
@Suite(.serialized) struct TraceAgentIdentityTests {
    private let session = SessionID(rawValue: "identity-a")
    private let other = SessionID(rawValue: "identity-b")
    private let logical = "nucleic-ctr"
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    private func reset() {
        AgentExecTap.install(nil)
        HydrangeaGateTraceFeed.environments = [:]
        HydrangeaGateTraceFeed.liveAgents = [:]
        HydrangeaGateTraceFeed.endedLaunches = []
        HydrangeaGateTraceFeed.recentExecs = []
    }

    private func spec(_ name: String? = nil) -> ContainerSpec {
        ContainerSpec(
            name: name ?? logical, image: "img", mounts: [], workdir: "/wt", env: [:],
            idleTimeout: 60, agentHomeStaging: "/s", agentHomeWritable: "/h", runAsUID: 1000,
            runAsGID: 1000,
            relayedSockets: [
                ContainerSpec.RelayedSocket(
                    name: WorkspaceGuestContract.controlSocketName, hostPath: "/tmp/box.sock")
            ])
    }

    private func port(_ provider: IdentityProvider) -> NucleicWorkspaceExec {
        NucleicWorkspaceExec(
            adapter: WorkspaceExecAdapter(
                launcher: IdentityLauncher(),
                providers: WorkspaceExecAdapter.Providers(containers: provider)))
    }

    private func launch(
        pid: Int32 = 311, executable: String = "claude", matches: Bool = true,
        session: SessionID? = nil, container: String? = nil, at: Date? = nil, serial: UInt64 = 0
    ) -> AgentExecTap.Launch {
        AgentExecTap.Launch(
            session: session ?? self.session, container: container ?? logical, pid: pid,
            executable: executable, launchedAt: at ?? self.at, pidMatchesGate: matches,
            serial: serial)
    }

    private func exec(
        pid: UInt32, path: String = "/usr/local/bin/claude", comm: String = "claude",
        container: String? = nil, at: Date? = nil, seq: UInt64 = 1
    ) -> HydrangeaGateEvent {
        HydrangeaGateEvent(
            containerID: container ?? logical, sessionID: session, kind: .exec, target: path,
            verdict: .observed, timestamp: at ?? self.at.addingTimeInterval(1), seq: seq, pid: pid,
            command: comm, generationID: "g1")
    }

    // MARK: The port and the tap

    @Test func aContainerLaunchIsReportedWithTheSessionContainerAndPid() async throws {
        reset()
        defer { reset() }
        let events = IdentityEvents()
        AgentExecTap.install { events.add($0) }
        let provider = IdentityProvider()
        let port = port(provider)
        let workspace = try await port.prepare(.container(spec()), session: session, endpoint: nil)
        let handle = try await port.launch(
            ProcessSpec(executable: "/usr/local/bin/claude", args: ["-p"], cwd: "/wt"),
            in: workspace, as: nil)
        #expect(handle.processID == 4_321)
        let started = try #require(events.started.first)
        #expect(events.started.count == 1)
        #expect(started.session == session && started.container == logical)
        #expect(started.pid == 4_321 && started.executable == "claude")
        // A fake handle is not an engine whose pid the gate would report.
        #expect(!started.pidMatchesGate)
        #expect(started.launchedAt <= Date())
        #expect(events.ended.isEmpty)
        // The run's teardown: detach then release end it once.
        await port.detachRun(workspace, attachment: WorkspaceRunAttachment(id: "run-1"))
        await port.release(workspace, attachment: nil)
        #expect(events.ended == [started])
    }

    @Test func releaseAloneEndsTheRunOnceAndALaterReleaseReportsNothing() async throws {
        reset()
        defer { reset() }
        let events = IdentityEvents()
        AgentExecTap.install { events.add($0) }
        let port = port(IdentityProvider())
        let workspace = try await port.prepare(.container(spec()), session: session, endpoint: nil)
        _ = try await port.launch(ProcessSpec(executable: "codex", args: [], cwd: "/"), in: workspace, as: nil)
        await port.release(workspace, attachment: nil)
        await port.release(workspace, attachment: nil)
        #expect(events.ended.count == 1)
    }

    /// With no listener the port launches exactly as before and reports nothing: a listener that
    /// appears later hears no end for a launch it never heard.
    @Test func withNoTapTheLaunchIsUnchangedAndNothingIsRemembered() async throws {
        reset()
        defer { reset() }
        let provider = IdentityProvider()
        let port = port(provider)
        let workspace = try await port.prepare(.container(spec()), session: session, endpoint: nil)
        let handle = try await port.launch(
            ProcessSpec(executable: "claude", args: ["-p"], cwd: "/wt", env: ["K": "v"]),
            in: workspace, as: nil)
        #expect(handle.processID == 4_321)
        let execs = await provider.execs
        #expect(execs.count == 1 && execs[0].argv == ["claude", "-p"])
        #expect(execs[0].attribution == WorkspaceExecAttribution(sessionID: session))
        let events = IdentityEvents()
        AgentExecTap.install { events.add($0) }
        await port.release(workspace, attachment: nil)
        #expect(events.started.isEmpty && events.ended.isEmpty)
    }

    @Test func aHostRunIsNeverReported() async throws {
        reset()
        defer { reset() }
        let events = IdentityEvents()
        AgentExecTap.install { events.add($0) }
        let port = port(IdentityProvider())
        let workspace = try await port.prepare(.host, session: session, endpoint: nil)
        _ = try await port.launch(ProcessSpec(executable: "claude", args: [], cwd: "/"), in: workspace, as: nil)
        await port.release(workspace, attachment: nil)
        #expect(events.started.isEmpty && events.ended.isEmpty)
    }

    // MARK: The marker's life

    @Test func aStartDeclaresTheSentinelAndAGateChangeCarriesItUntilTheEnd() {
        reset()
        defer { reset() }
        let declared = HydrangeaGateTraceFeed.start(launch())
        #expect(declared.count == 1)
        #expect(declared[0].agentPid == HydrangeaGateTraceFeed.unconfirmedAgentPid)
        #expect(HydrangeaGateTraceFeed.liveAgents[session]?.container == logical)
        // A gate change in the middle of the run re-declares with the live mark.
        let key = HydrangeaGateTraceFeed.Key(container: logical, session: session)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == HydrangeaGateTraceFeed.unconfirmedAgentPid)
        HydrangeaGateTraceFeed.end(launch())
        #expect(HydrangeaGateTraceFeed.liveAgents[session] == nil)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == nil)
        // Idempotent.
        HydrangeaGateTraceFeed.end(launch())
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == nil)
    }

    @Test func theLateEndOfAReplacedProcessChangesNothing() {
        reset()
        defer { reset() }
        let first = launch(pid: 311)
        let second = launch(pid: 412, at: at.addingTimeInterval(5))
        _ = HydrangeaGateTraceFeed.start(first)
        _ = HydrangeaGateTraceFeed.start(second)
        HydrangeaGateTraceFeed.end(first)
        #expect(HydrangeaGateTraceFeed.liveAgents[session]?.launch == second)
        let key = HydrangeaGateTraceFeed.Key(container: logical, session: session)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == HydrangeaGateTraceFeed.unconfirmedAgentPid)
    }

    @Test func twoSessionsInOneContainerKeepTheirOwnAgents() {
        reset()
        defer { reset() }
        let a = launch(pid: 311)
        let b = launch(pid: 412, session: other)
        _ = HydrangeaGateTraceFeed.start(a)
        _ = HydrangeaGateTraceFeed.start(b)
        HydrangeaGateTraceFeed.end(a)
        #expect(HydrangeaGateTraceFeed.liveAgents[session] == nil)
        #expect(HydrangeaGateTraceFeed.liveAgents[other]?.launch == b)
    }

    // MARK: The pid is declared only after the gate's own exec record

    @Test func theRealPidFollowsAMatchingExecRecordOnce() {
        reset()
        defer { reset() }
        let l = launch()
        _ = HydrangeaGateTraceFeed.start(l)
        #expect(HydrangeaGateTraceFeed.noteExecs([exec(pid: 311)], now: at.addingTimeInterval(2)) == [l])
        let confirmed = HydrangeaGateTraceFeed.confirm(l)
        #expect(confirmed?.agentPid == 311)
        // At most once.
        #expect(HydrangeaGateTraceFeed.confirm(l) == nil)
        #expect(HydrangeaGateTraceFeed.noteExecs([exec(pid: 311, seq: 2)], now: at.addingTimeInterval(3)).isEmpty)
    }

    @Test func anExecRecordThatArrivedBeforeTheLaunchReturnedConfirmsAtStart() {
        reset()
        defer { reset() }
        _ = HydrangeaGateTraceFeed.noteExecs([exec(pid: 311)], now: at.addingTimeInterval(1))
        let declared = HydrangeaGateTraceFeed.start(launch())
        #expect(declared.map(\.agentPid) == [HydrangeaGateTraceFeed.unconfirmedAgentPid, 311])
    }

    @Test func aMismatchLeavesTheSentinel() {
        reset()
        defer { reset() }
        let l = launch()
        _ = HydrangeaGateTraceFeed.start(l)
        // Another process of the container (a tool the agent started) with the same pid space.
        #expect(HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 900, path: "/usr/bin/curl", comm: "curl")], now: at.addingTimeInterval(2)).isEmpty)
        // The right pid, the wrong executable (a reused pid of some other program).
        #expect(HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 311, path: "/usr/bin/curl", comm: "curl", seq: 2)], now: at.addingTimeInterval(2)).isEmpty)
        // The right pid and name, in another container.
        #expect(HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 311, container: "other-ctr", seq: 3)], now: at.addingTimeInterval(2)).isEmpty)
        // The right record, older than the launch (a reused pid from an earlier run).
        #expect(HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 311, at: at.addingTimeInterval(-5), seq: 4)], now: at.addingTimeInterval(2)).isEmpty)
        // An engine whose pid is not the gate's never confirms.
        reset()
        let unproven = launch(matches: false)
        _ = HydrangeaGateTraceFeed.start(unproven)
        #expect(HydrangeaGateTraceFeed.noteExecs([exec(pid: 311)], now: at.addingTimeInterval(2)).isEmpty)
        #expect(HydrangeaGateTraceFeed.confirm(unproven) == nil)
        let key = HydrangeaGateTraceFeed.Key(container: logical, session: session)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == HydrangeaGateTraceFeed.unconfirmedAgentPid)
    }

    /// A wrapper or interpreter that execs the real CLI keeps the pid: the match is on the launch's
    /// own exec (the executable the port launched), and a later exec of the same pid is not looked
    /// at. A launch whose own exec has another name than the one launched confirms nothing.
    @Test func theMatchIsOnTheLaunchesOwnExec() {
        reset()
        defer { reset() }
        let wrapper = launch(executable: "run-agent.sh")
        _ = HydrangeaGateTraceFeed.start(wrapper)
        #expect(HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 311, path: "/opt/bin/run-agent.sh", comm: "run-agent.sh")],
            now: at.addingTimeInterval(2)) == [wrapper])
        reset()
        let renamed = launch(executable: "claude")
        _ = HydrangeaGateTraceFeed.start(renamed)
        #expect(HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 311, path: "/usr/bin/env", comm: "env")], now: at.addingTimeInterval(2)).isEmpty)
    }

    @Test func aLongExecutableNameMatchesByTheKernelsTruncatedComm() {
        reset()
        defer { reset() }
        let l = launch(executable: "a-very-long-agent-binary")
        _ = HydrangeaGateTraceFeed.start(l)
        #expect(HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 311, path: "/x/something-else", comm: "a-very-long-age")],
            now: at.addingTimeInterval(2)) == [l])
    }

    @Test func aLateMatchingExecAfterTheEndUpgradesNothing() {
        reset()
        defer { reset() }
        let l = launch()
        _ = HydrangeaGateTraceFeed.start(l)
        HydrangeaGateTraceFeed.end(l)
        #expect(HydrangeaGateTraceFeed.noteExecs([exec(pid: 311)], now: at.addingTimeInterval(2)).isEmpty)
        #expect(HydrangeaGateTraceFeed.confirm(l) == nil)
    }

    @Test func theRingIsBoundedInCountAndAgeAndHoldsNoArguments() {
        reset()
        defer { reset() }
        let many = (0..<300).map { exec(pid: UInt32(1_000 + $0), seq: UInt64($0)) }
        _ = HydrangeaGateTraceFeed.noteExecs(many, now: at.addingTimeInterval(2))
        #expect(HydrangeaGateTraceFeed.recentExecs.count == HydrangeaGateTraceFeed.recentExecLimit)
        #expect(HydrangeaGateTraceFeed.recentExecs.last?.pid == 1_299)
        // Old ones go with the next batch.
        _ = HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 5, at: at.addingTimeInterval(500), seq: 9_999)], now: at.addingTimeInterval(500))
        #expect(HydrangeaGateTraceFeed.recentExecs.map(\.pid) == [5])
        HydrangeaGateTraceFeed.forgetExecs(of: logical)
        #expect(HydrangeaGateTraceFeed.recentExecs.isEmpty)
        // A record keeps a pid, a container, a file name, a comm and a time: nothing else.
        let record = HydrangeaGateTraceFeed.SeenExec(
            container: "c", pid: 1, executable: "x", comm: "x", at: at)
        #expect(Mirror(reflecting: record).children.count == 5)
    }

    // MARK: The shell's identity

    private func shellCall(_ environment: HydrashellEnvironment? = nil) -> MCPApprovalServer.ShellReportCall {
        let call = MCPApprovalServer.ShellReportCall(
            kind: .exec(argv: ["echo", "hi"], cwd: "/wt", exitCode: 0, durationMs: 1, pipeline: nil),
            sessionID: session.rawValue, shellID: "sh-1")
        return environment.map { call.attributed(to: $0) } ?? call
    }

    private func fields(_ observation: HydrangeaTraceObservation?) -> (
        reference: HydrangeaTraceEnvironmentRef, kind: JSONValue?, id: JSONValue?
    )? {
        guard case .shell(_, let reference, let events, _)? = observation,
            case .object(let fields)? = events.first
        else { return nil }
        return (reference, fields["environmentKind"], fields["environmentId"])
    }

    @Test func theAgentsShellIsFiledUnderTheContainerWhileItsAgentLives() throws {
        for call in [shellCall(), shellCall(.agent)] {
            let live = fields(AppStore.hydrangeaTraceShellObservation(
                sessionID: session, calls: [call], environment: nil, at: at, agentContainer: logical))
            #expect(live?.reference == HydrangeaTraceEnvironmentRef(.container, id: logical))
            #expect(live?.id == .string(logical))
            let none = fields(AppStore.hydrangeaTraceShellObservation(
                sessionID: session, calls: [call], environment: nil, at: at, agentContainer: nil))
            #expect(none?.reference == HydrangeaTraceEnvironmentRef(.container, id: "agent"))
            #expect(none?.id == .string("agent"))
        }
    }

    @Test func otherEnvironmentsAreNeverRemapped() throws {
        for environment in [
            HydrashellEnvironment.container(name: "scratch-1"), .host, .macVM(name: "m"),
            .linuxVM(name: "l"),
        ] {
            let result = fields(AppStore.hydrangeaTraceShellObservation(
                sessionID: session, calls: [shellCall(environment)], environment: nil, at: at,
                agentContainer: logical))
            #expect(result?.id == .string(environment.id), "\(environment.id)")
        }
    }

    // MARK: The viewer's restore tells the two id shapes apart

    private func restored(
        _ environment: HydrashellEnvironment, agentContainer: String?
    ) async throws -> HydrashellEnvironment? {
        let clock = IdentityClock(1_790_000_000_000)
        let (trace, base) = try makeTrace(clock: clock)
        defer { try? FileManager.default.removeItem(at: base) }
        let observation = try #require(AppStore.hydrangeaTraceShellObservation(
            sessionID: session, calls: [shellCall(environment)], environment: nil, at: at,
            agentContainer: agentContainer))
        await trace.process([.agent(sessionID: session, signal: .turnStarted(turnIndex: 0), atMs: clock.value), observation])
        let events = try await trace.storedEvents(sessionID: session)
        let command = try #require(events.first { $0.body.type == "shellCommand" })
        return HydrangeaTraceHydration.record(from: command)?.environment
    }

    @Test func theAgentsShellRowFiledUnderTheContainerNameComesBackAsTheAgent() async throws {
        #expect(try await restored(.agent, agentContainer: logical) == .agent)
    }

    @Test func aScratchBoxsRowComesBackUnderItsContainer() async throws {
        #expect(try await restored(.container(name: "scratch-1"), agentContainer: logical)
            == .container(name: "scratch-1"))
    }

    @Test func anOldTracesRowFiledUnderAgentStillComesBackAsTheAgent() async throws {
        #expect(try await restored(.agent, agentContainer: nil) == .agent)
    }

    // MARK: The declared coverage

    @Test func theGateDeclaresNoNetworkFacet() {
        let change = HydrangeaGateEnvironmentChange(
            logicalName: logical, status: .active(mode: "enforce", subjects: 1), mode: "enforce",
            isScratch: false, roots: ["/wt"], droppedRoots: [], credentialRules: 1,
            members: [HydrangeaGateSessionInfo(
                sessionID: session, lockIdentity: session, worktree: "/wt", gitDir: nil, domain: nil)])
        let declared = AppStore.hydrangeaTraceEnvironment(change, member: change.members[0], agentPid: nil)
        #expect(!declared.coverage.has(.network))
        #expect(declared.coverage.has(.processExec) && declared.coverage.has(.fileWrites))
        #expect(declared.coverage.has(.shellCommands) && declared.coverage.has(.credentialReads))
        #expect(declared.coverage.level == .partial)
        // The advertised engine constant is not what the app declares (owner question).
        #expect(HydrangeaTraceCoverage.containerWithShell.has(.network))
        var scratch = change
        scratch = HydrangeaGateEnvironmentChange(
            logicalName: logical, status: .active(mode: "enforce", subjects: 1), mode: "enforce",
            isScratch: true, roots: [], droppedRoots: [], credentialRules: 0, members: change.members)
        #expect(!AppStore.hydrangeaTraceEnvironment(scratch, member: change.members[0], agentPid: nil)
            .coverage.has(.network))
    }

    // MARK: The whole run, through a real node, with the app's own producers

    private func makeTrace(clock: IdentityClock) throws -> (HydrangeaNodeTrace, URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-agent-identity-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("hydrangea", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 7, count: 32))
        let project = UUID()
        let sessionID = session
        let trace = HydrangeaNodeTrace(
            configuration: .init(enabled: true, durabilityStoreRoot: root),
            store: HydrangeaTraceStore(shardStoreRoot: root, keyProvider: { _ in key }),
            keyring: HydrangeaTraceKeyring(provider: { _ in key }),
            dependencies: .init(
                resolveSession: { id in
                    id == sessionID
                        ? .init(sessionID: id, projectUUID: project, generation: 1, worktree: "/wt")
                        : nil
                },
                ownerDeviceID: { "this-mac" }, nowMs: { clock.value },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
        return (trace, base)
    }

    /// A containerized Claude run as the app emits it: turn start, the gate's declaration (the app's
    /// own function), the launch through the feed, a warm-up `Read`, then a `Bash` whose shell batch
    /// (the app's own observation builder, asked for the live agent's container) and gate records
    /// belong to it. Returns the `Bash` step's summary.
    private func bashStep(
        agentLives: Bool, remapShell: Bool = true
    ) async throws -> HydrangeaTraceStepSummary {
        reset()
        defer { reset() }
        let clock = IdentityClock(1_790_000_000_000)
        let (trace, base) = try makeTrace(clock: clock)
        defer { try? FileManager.default.removeItem(at: base) }
        let t0 = clock.value
        let change = HydrangeaGateEnvironmentChange(
            logicalName: logical, status: .active(mode: "enforce", subjects: 1), mode: "enforce",
            isScratch: false, roots: ["/wt"], droppedRoots: [], credentialRules: 1,
            members: [HydrangeaGateSessionInfo(
                sessionID: session, lockIdentity: session, worktree: "/wt", gitDir: nil, domain: nil)])
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64, name: String? = nil
        ) -> HydrangeaTraceObservation {
            .agent(
                sessionID: session, signal: signal, atMs: t0 + offset,
                environment: name.map { AppStore.hydrangeaTraceToolTarget(toolName: $0, sessionID: session) })
        }
        func started(_ i: Int, _ name: String) -> HydrangeaTraceAgentSignal {
            .stepStarted(StepStarted(stepIndex: i, toolCallID: "c\(i)", toolName: name))
        }
        func completed(_ i: Int, _ name: String) -> HydrangeaTraceAgentSignal {
            .stepCompleted(StepCompleted(
                stepIndex: i, toolCallID: "c\(i)", toolName: name,
                durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil)))
        }
        // The gate's declaration, remembered the way `feedHydrangeaTrace(environmentChange:)` does,
        // so the exec feed that follows borrows its coverage and roots.
        let gateDeclaration = AppStore.hydrangeaTraceEnvironment(
            change, member: change.members[0], agentPid: nil)
        HydrangeaGateTraceFeed.environments[
            HydrangeaGateTraceFeed.Key(container: logical, session: session)] = gateDeclaration
        var batch: [HydrangeaTraceObservation] = [
            agent(.turnStarted(turnIndex: 0), 0),
            .environment(sessionID: session, environment: gateDeclaration, atMs: t0 + 1),
        ]
        if agentLives {
            for declaration in HydrangeaGateTraceFeed.start(launch()) {
                batch.append(.environment(sessionID: session, environment: declaration, atMs: t0 + 2))
            }
        }
        let shell = try #require(AppStore.hydrangeaTraceShellObservation(
            sessionID: session, calls: [shellCall(.agent)], environment: nil,
            at: Date(timeIntervalSince1970: Double(t0 + 13) / 1_000),
            agentContainer: remapShell ? HydrangeaGateTraceFeed.liveAgents[session]?.container : nil))
        let write = HydrangeaGateEvent(
            containerID: logical, sessionID: session, kind: .write, target: "/wt/out.txt",
            verdict: .observed, timestamp: Date(timeIntervalSince1970: Double(t0 + 14) / 1_000),
            seq: 1, pid: 900, command: "sh", writeOperation: .create, subjectID: 7, cgroupID: 70,
            generationID: "g1")
        batch += [
            agent(.toolCallStarted(toolCallID: "c0", toolName: "Read"), 8, name: "Read"),
            agent(started(0, "Read"), 9),
            agent(.toolCallStarted(toolCallID: "c1", toolName: "Bash"), 10, name: "Bash"),
            agent(completed(0, "Read"), 11),
            agent(started(1, "Bash"), 12),
            shell,
        ]
        batch += AppStore.hydrangeaTraceKernelObservations([write], fallbackNow: at)
        batch += [
            agent(.toolResult(toolCallID: "c1", isError: false), 15),
            agent(completed(1, "Bash"), 30),
            agent(.turnCompleted, 31),
        ]
        await trace.process(batch)
        clock.advance(20_000)
        return try await trace.stepSummary(sessionID: session, turn: 0, step: 1)
    }

    private func missing(_ evidence: HydrangeaTraceEvidence) -> [String] {
        guard case .unknown(let reasons) = evidence else { return [] }
        return reasons.compactMap {
            if case .facetMissing(let id) = $0 { return id }
            return nil
        }
    }

    @Test func aContainerizedBashStepReadsUnknownOnlyForTheNetwork() async throws {
        let summary = try await bashStep(agentLives: true)
        #expect(summary.networkReach == .unknown([.facetMissing(environment: logical)]))
        #expect(summary.outsideWorktreeWrite == .notObserved)
        #expect(summary.gitDirWrite == .notObserved)
        #expect(summary.credentialRead == .notObserved)
    }

    /// Proof rows: each fix reverted alone reads unknown again.
    @Test func withoutTheMarkTheSameStepCountsTheHost() async throws {
        let summary = try await bashStep(agentLives: false)
        #expect(missing(summary.outsideWorktreeWrite).contains("host"))
    }

    @Test func withTheShellFiledUnderAgentTheSameStepCountsAnUndeclaredEnvironment() async throws {
        let summary = try await bashStep(agentLives: true, remapShell: false)
        #expect(missing(summary.outsideWorktreeWrite) == ["agent"])
    }
}

// MARK: - Delivery order and launch identity (review finding F2)

/// What the store's consumer sees, applied the way the feed applies it (`start`, `end`).
@MainActor
private final class AppliedNotices {
    private(set) var events: [AgentExecTap.Event] = []

    func apply(_ event: AgentExecTap.Event) {
        events.append(event)
        switch event {
        case .started(let launch): _ = HydrangeaGateTraceFeed.start(launch)
        case .ended(let launch): HydrangeaGateTraceFeed.end(launch)
        }
    }

    /// Waits (by yielding, never by sleeping) until `count` notices have been applied.
    func waitFor(_ count: Int) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while events.count < count, ContinuousClock.now < deadline { await Task.yield() }
    }

    /// "started:<serial>" / "ended:<serial>", in the order applied.
    var order: [String] {
        events.map {
            switch $0 {
            case .started(let l): "started:\(l.serial)"
            case .ended(let l): "ended:\(l.serial)"
            }
        }
    }
}

/// A delivery that holds every notice back, then applies them in any order the test chooses: the
/// interleaving the real delivery never produces.
private final class HeldDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [AgentExecTap.Event] = []
    private var consume: AgentExecTap.Consumer?

    var delivery: AgentExecTap.Delivery {
        { [self] consume in
            lock.withLock { self.consume = consume }
            return AgentExecTap.Channel(
                post: { [self] event in lock.withLock { held.append(event) } }, close: {})
        }
    }

    var count: Int { lock.withLock { held.count } }

    @MainActor func release(order: [Int]) {
        let (events, consume) = lock.withLock { (held, self.consume) }
        for index in order { consume?(events[index]) }
    }
}

private final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var value: [String] { lock.withLock { items } }
}

extension TraceAgentIdentityTests {
    private var key: HydrangeaGateTraceFeed.Key {
        HydrangeaGateTraceFeed.Key(container: logical, session: session)
    }

    private func declareThrough(_ applied: AppliedNotices) {
        AgentExecTap.installDelivered { event in applied.apply(event) }
    }

    private func nothingLives(_ id: SessionID? = nil) {
        let sessionID = id ?? session
        #expect(HydrangeaGateTraceFeed.liveAgents[sessionID] == nil)
        // The next declaration of the container (a gate change) carries this stored pid.
        let stored = HydrangeaGateTraceFeed.environments[
            HydrangeaGateTraceFeed.Key(container: logical, session: sessionID)]
        #expect(stored?.agentPid == nil)
    }

    /// A launch that is cancelled at once: the port reports the start and, immediately, the end.
    @Test func aLaunchCancelledAtOnceLeavesNoLiveAgentAndNoMarker() async throws {
        reset()
        defer { reset() }
        let applied = AppliedNotices()
        declareThrough(applied)
        let port = port(IdentityProvider())
        let workspace = try await port.prepare(.container(spec()), session: session, endpoint: nil)
        _ = try await port.launch(ProcessSpec(executable: "claude", args: [], cwd: "/"), in: workspace, as: nil)
        await port.release(workspace, attachment: nil)
        await applied.waitFor(2)
        #expect(applied.order.count == 2)
        #expect(applied.order.first?.hasPrefix("started:") == true)
        #expect(applied.order.last?.hasPrefix("ended:") == true)
        nothingLives()
    }

    /// Many launches in quick succession for one session, each ended at once, the last left running.
    @Test func manyLaunchesInQuickSuccessionEndUpAsTheLastOneLive() async throws {
        reset()
        defer { reset() }
        let applied = AppliedNotices()
        declareThrough(applied)
        let port = port(IdentityProvider())
        for _ in 0..<40 {
            let workspace = try await port.prepare(.container(spec()), session: session, endpoint: nil)
            _ = try await port.launch(ProcessSpec(executable: "claude", args: [], cwd: "/"), in: workspace, as: nil)
            await port.release(workspace, attachment: nil)
        }
        let last = try await port.prepare(.container(spec()), session: session, endpoint: nil)
        _ = try await port.launch(ProcessSpec(executable: "claude", args: [], cwd: "/"), in: last, as: nil)
        await applied.waitFor(81)
        let live = try #require(HydrangeaGateTraceFeed.liveAgents[session])
        let lastSerial = applied.events.compactMap { event -> UInt64? in
            if case .started(let l) = event { l.serial } else { nil }
        }.max()
        #expect(live.launch.serial == lastSerial)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid
            == HydrangeaGateTraceFeed.unconfirmedAgentPid)
        // Every end follows its own start, and a start never follows a later one.
        var seen: Set<UInt64> = []
        var newestStart: UInt64 = 0
        for event in applied.events {
            switch event {
            case .started(let l):
                #expect(l.serial > newestStart)
                newestStart = l.serial
                seen.insert(l.serial)
            case .ended(let l):
                #expect(seen.contains(l.serial))
            }
        }
        // Ending the last one clears it all.
        await port.release(last, attachment: nil)
        await applied.waitFor(82)
        nothingLives()
    }

    /// Sessions launching and releasing at the same time through the one ledger: each session ends
    /// as its own last notice says.
    @Test func sessionsLaunchingTogetherEachEndAsTheirOwnLastNoticeSays() async throws {
        reset()
        defer { reset() }
        let applied = AppliedNotices()
        declareThrough(applied)
        let port = port(IdentityProvider())
        let sessions = (0..<8).map { SessionID(rawValue: "many-\($0)") }
        let container = spec()
        // Even sessions end with a release, odd ones stay live.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, id) in sessions.enumerated() {
                group.addTask {
                    for round in 0..<15 {
                        let workspace = try await port.prepare(.container(container), session: id, endpoint: nil)
                        _ = try await port.launch(
                            ProcessSpec(executable: "claude", args: [], cwd: "/"), in: workspace, as: nil)
                        if round < 14 || index % 2 == 0 {
                            await port.release(workspace, attachment: nil)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        // 8 sessions x 15 launches, minus the 4 odd sessions' last release.
        await applied.waitFor(8 * 15 * 2 - 4)
        for (index, id) in sessions.enumerated() {
            if index % 2 == 0 {
                nothingLives(id)
            } else {
                #expect(HydrangeaGateTraceFeed.liveAgents[id] != nil, "\(id.rawValue)")
            }
        }
        // For every launch, the start was applied before the end.
        var started: Set<UInt64> = []
        for event in applied.events {
            switch event {
            case .started(let l): started.insert(l.serial)
            case .ended(let l): #expect(started.contains(l.serial))
            }
        }
    }

    @Test func anEndedLaunchEndedAgainChangesNothing() {
        reset()
        defer { reset() }
        let first = launch(pid: 311, serial: 1)
        let second = launch(pid: 412, at: at.addingTimeInterval(5), serial: 2)
        _ = HydrangeaGateTraceFeed.start(first)
        HydrangeaGateTraceFeed.end(first)
        HydrangeaGateTraceFeed.end(first)
        nothingLives()
        _ = HydrangeaGateTraceFeed.start(second)
        // The earlier launch's end again, after the new one lives: nothing.
        HydrangeaGateTraceFeed.end(first)
        #expect(HydrangeaGateTraceFeed.liveAgents[session]?.launch == second)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid
            == HydrangeaGateTraceFeed.unconfirmedAgentPid)
    }

    /// A start that arrives after its launch ended (a release that overtook it, a duplicate, a
    /// notice delivered late) does not bring the launch back.
    @Test func aStartAfterTheReleaseDoesNotResurrectTheLaunch() {
        reset()
        defer { reset() }
        let l = launch(serial: 7)
        _ = HydrangeaGateTraceFeed.start(l)
        HydrangeaGateTraceFeed.end(l)
        #expect(HydrangeaGateTraceFeed.start(l).isEmpty)
        nothingLives()
        // The end reached the feed BEFORE the start ever did.
        reset()
        HydrangeaGateTraceFeed.end(l)
        #expect(HydrangeaGateTraceFeed.start(l).isEmpty)
        nothingLives()
        // A newer launch is not undone by the older one's late start.
        reset()
        let newer = launch(pid: 412, serial: 9)
        _ = HydrangeaGateTraceFeed.start(newer)
        #expect(HydrangeaGateTraceFeed.start(launch(pid: 200, serial: 8)).isEmpty)
        #expect(HydrangeaGateTraceFeed.liveAgents[session]?.launch == newer)
    }

    /// The bad interleaving, forced: the delivery holds both notices and applies the end FIRST. The
    /// launch's identity keeps the late start from standing.
    @Test func aDeliveryThatAppliesTheEndBeforeTheStartLeavesNothingLive() async throws {
        reset()
        defer { reset() }
        let held = HeldDelivery()
        let applied = AppliedNotices()
        AgentExecTap.installDelivered(delivery: held.delivery) { event in applied.apply(event) }
        let port = port(IdentityProvider())
        let workspace = try await port.prepare(.container(spec()), session: session, endpoint: nil)
        _ = try await port.launch(ProcessSpec(executable: "claude", args: [], cwd: "/"), in: workspace, as: nil)
        await port.release(workspace, attachment: nil)
        #expect(held.count == 2)
        held.release(order: [1, 0])  // the end, then the start
        #expect(applied.order.map { $0.split(separator: ":")[0] } == ["ended", "started"])
        nothingLives()
        // The next run, host-run, after the container's gate changes: the stored declaration it
        // would carry has no marker.
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == nil)
    }

    /// The ledger issues in the order its lock admits, and hands each notice over inside the lock:
    /// an `ended` that races a `started` waits for it. (The start's handler is held for as long as a
    /// concurrent end could overtake it, on dedicated threads.)
    @Test func theLedgerHandsOverInTheOrderItsLockAdmits() async {
        reset()
        defer { reset() }
        let log = OrderLog()
        let entered = DispatchSemaphore(value: 0)
        installHoldingHandler(log: log, entered: entered)
        await raceStartAndEnd(ledger: AgentExecLedger(), lease: UUID(), launch: launch(), entered: entered)
        #expect(log.value == ["started", "ended"])
    }

    /// A restart on the same lease ends the launch it replaces before it reports the new one, with
    /// identities that tell them apart.
    @Test func aRestartOnTheSameLeaseEndsTheEarlierLaunchFirst() {
        reset()
        defer { reset() }
        let log = OrderLog()
        AgentExecTap.install { event in
            switch event {
            case .started(let l): log.add("started:\(l.serial)")
            case .ended(let l): log.add("ended:\(l.serial)")
            }
        }
        let ledger = AgentExecLedger()
        let lease = UUID()
        ledger.started(launch(pid: 1), lease: lease)
        ledger.started(launch(pid: 2), lease: lease)
        ledger.ended(lease: lease)
        ledger.ended(lease: lease)
        let order = log.value
        // started 1, ended 1 (the replaced one), started 2, ended 2; the second end reports nothing.
        #expect(order.count == 4)
        let kinds = order.map { String($0.split(separator: ":")[0]) }
        let serials = order.compactMap { $0.split(separator: ":").last.flatMap { UInt64($0) } }
        #expect(kinds == ["started", "ended", "started", "ended"])
        #expect(serials.count == 4 && serials[0] == serials[1] && serials[2] == serials[3]
            && serials[0] < serials[2])
    }

    /// The real delivery applies the ledger's notices in the order it issued them.
    @Test func theRealDeliveryAppliesNoticesInIssueOrder() async {
        reset()
        defer { reset() }
        let applied = AppliedNotices()
        declareThrough(applied)
        let ledger = AgentExecLedger()
        var leases: [UUID] = []
        for index in 0..<60 {
            let lease = UUID()
            leases.append(lease)
            ledger.started(launch(pid: Int32(100 + index)), lease: lease)
            if index % 3 == 0 { ledger.ended(lease: lease) }
        }
        for lease in leases { ledger.ended(lease: lease) }
        // 60 starts and 60 ends.
        await applied.waitFor(120)
        let order = applied.order
        #expect(order.count == 120)
        var startedSerials: [UInt64] = []
        for entry in order {
            let parts = entry.split(separator: ":")
            let serial = UInt64(parts[1])!
            if parts[0] == "started" {
                #expect(startedSerials.last.map { $0 < serial } ?? true)
                startedSerials.append(serial)
            } else {
                #expect(startedSerials.contains(serial))
            }
        }
        nothingLives()
    }

    // MARK: A gate that leaves, and an agent that ends (review finding F4)

    @Test func aGateThatLeavesActiveTurnsARealPidIntoTheSentinelAndFreezesTheLaunch() {
        reset()
        defer { reset() }
        let l = launch()
        _ = HydrangeaGateTraceFeed.start(l)
        _ = HydrangeaGateTraceFeed.noteExecs([exec(pid: 311)], now: at.addingTimeInterval(2))
        #expect(HydrangeaGateTraceFeed.confirm(l)?.agentPid == 311)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == 311)
        let otherKey = HydrangeaGateTraceFeed.Key(container: "other-ctr", session: session)
        _ = HydrangeaGateTraceFeed.declareAgent(session, container: "other-ctr", markerPid: 555)
        HydrangeaGateTraceFeed.gateLeft(container: logical)
        // The agent still lives: the marker stays, without the pid.
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid
            == HydrangeaGateTraceFeed.unconfirmedAgentPid)
        #expect(HydrangeaGateTraceFeed.liveAgents[session]?.launch == l)
        // Another container's declaration is not touched.
        #expect(HydrangeaGateTraceFeed.environments[otherKey]?.agentPid == 555)
        // A process of the next generation with that pid and name confirms nothing.
        #expect(HydrangeaGateTraceFeed.noteExecs([exec(pid: 311, seq: 2)], now: at.addingTimeInterval(3)).isEmpty)
        #expect(HydrangeaGateTraceFeed.confirm(l) == nil)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid
            == HydrangeaGateTraceFeed.unconfirmedAgentPid)
    }

    @Test func aGateThatLeavesDropsARealPidNoLiveAgentOwns() {
        reset()
        defer { reset() }
        _ = HydrangeaGateTraceFeed.declareAgent(session, container: logical, markerPid: 311)
        HydrangeaGateTraceFeed.gateLeft(container: logical)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == nil)
    }

    @Test func theEndOfARunDropsAConfirmedRealPid() {
        reset()
        defer { reset() }
        let l = launch()
        _ = HydrangeaGateTraceFeed.start(l)
        _ = HydrangeaGateTraceFeed.noteExecs([exec(pid: 311)], now: at.addingTimeInterval(2))
        _ = HydrangeaGateTraceFeed.confirm(l)
        #expect(HydrangeaGateTraceFeed.environments[key]?.agentPid == 311)
        HydrangeaGateTraceFeed.end(l)
        nothingLives()
    }

    // MARK: The executable name is compared in bytes (review finding F5)

    /// "agént-long-binary": the kernel's 15-byte comm is "agént-long-bin" (14 characters); 15
    /// characters would be 16 bytes, which no comm can be.
    @Test func aNonASCIIExecutableNameMatchesTheKernelsFifteenByteComm() {
        reset()
        defer { reset() }
        let name = "agént-long-binary"
        let l = launch(executable: name)
        _ = HydrangeaGateTraceFeed.start(l)
        let comm = String(decoding: Array(name.utf8.prefix(15)), as: UTF8.self)
        #expect(comm.utf8.count == 15)
        #expect(HydrangeaGateTraceFeed.noteExecs(
            [exec(pid: 311, path: "/x/something-else", comm: comm)],
            now: at.addingTimeInterval(2)) == [l])
    }

    /// A cut inside a multi-byte character is not text: nothing matches it, the sentinel stays.
    @Test func aCutInsideACharacterMatchesNoComm() {
        reset()
        defer { reset() }
        let name = "abcdefghijklmnéxyz"  // byte 15 is the first byte of "é"
        let l = launch(executable: name)
        _ = HydrangeaGateTraceFeed.start(l)
        for comm in ["abcdefghijklmn", "abcdefghijklmn\u{FFFD}", "abcdefghijklmné"] {
            #expect(HydrangeaGateTraceFeed.noteExecs(
                [exec(pid: 311, path: "/x/something-else", comm: comm)],
                now: at.addingTimeInterval(2)).isEmpty, "\(comm)")
        }
    }

    // MARK: A dropped batch's row restores under the agent (review finding F3)

    @Test func aDroppedShellBatchFiledUnderTheContainerNameComesBackAsTheAgent() async throws {
        func dropped(_ environment: HydrashellEnvironment) -> MCPApprovalServer.ShellReportCall {
            MCPApprovalServer.ShellReportCall(
                kind: .dropped(count: 3), sessionID: session.rawValue, shellID: "sh-1")
                .attributed(to: environment)
        }
        let cases: [(HydrashellEnvironment, String?, HydrashellEnvironment)] = [
            (.agent, logical, .agent),
            (.agent, nil, .agent),
            (.container(name: "scratch-1"), logical, .container(name: "scratch-1")),
        ]
        for (environment, agentContainer, expected) in cases {
            let clock = IdentityClock(1_790_000_000_000)
            let (trace, base) = try makeTrace(clock: clock)
            defer { try? FileManager.default.removeItem(at: base) }
            let observation = try #require(AppStore.hydrangeaTraceShellObservation(
                sessionID: session, calls: [dropped(environment)], environment: nil, at: at,
                agentContainer: agentContainer))
            await trace.process([
                .agent(sessionID: session, signal: .turnStarted(turnIndex: 0), atMs: clock.value), observation,
            ])
            let events = try await trace.storedEvents(sessionID: session)
            let gap = try #require(events.first { if case .gap = $0.body { true } else { false } })
            #expect(AppStore.hydrashellEmitter(of: gap) == expected)
            #expect(HydrangeaTraceHydration.record(from: gap)?.environment == expected)
        }
    }
}

// MARK: Racing the ledger on dedicated threads (outside any actor)

/// The start's handler is held for as long as a concurrent end could overtake it (it signals
/// `entered`, then waits for an end to be handed over, for at most half a second); an end hands
/// itself over at once. A ledger that hands notices over outside its lock lets the end through
/// while the start is held.
private func installHoldingHandler(log: OrderLog, entered: DispatchSemaphore) {
    let overtook = DispatchSemaphore(value: 0)
    AgentExecTap.install { event in
        switch event {
        case .started:
            entered.signal()
            _ = overtook.wait(timeout: .now() + 0.5)
            log.add("started")
        case .ended:
            log.add("ended")
            overtook.signal()
        }
    }
}

/// `started` on one thread, `ended` on another that begins once the start's handler is running; the
/// call returns when both are done. Dedicated threads, never the cooperative pool.
private func raceStartAndEnd(
    ledger: AgentExecLedger, lease: UUID, launch: AgentExecTap.Launch, entered: DispatchSemaphore
) async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        let group = DispatchGroup()
        group.enter()
        group.enter()
        let starter = Thread {
            ledger.started(launch, lease: lease)
            group.leave()
        }
        let ender = Thread {
            entered.wait()
            ledger.ended(lease: lease)
            group.leave()
        }
        starter.start()
        ender.start()
        group.notify(queue: .global()) { done.resume() }
    }
}
