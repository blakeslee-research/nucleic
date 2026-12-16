import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode
@testable import NucleicCore

/// OPT-0.2b: the environment each tool call runs in, as the app reports it on the agent
/// observation (`AppStore.hydrangeaTraceToolTarget`), and that the reference it reports is the one
/// the environment declared its coverage under, end to end through a real node trace.
///
/// The classification is an allow-list: only a name known to be a built-in tool of a backend, or
/// an app tool that only asks, is "the agent's own environment", which the app states EXPLICITLY
/// (the "own" value). Everything the build does not know is unresolved, which no coverage can
/// ever cover; a producer that states nothing gets unresolved from the node, never "own".
@Suite struct TraceToolTargetTests {
    typealias Ref = HydrangeaTraceEnvironmentRef
    typealias S = MCPApprovalServer
    private let session = SessionID(rawValue: "tool-target")

    private func target(_ name: String?) -> Ref {
        AppStore.hydrangeaTraceToolTarget(toolName: name, sessionID: session)
    }

    private func qualified(_ bare: String) -> String { "mcp__nucleic__" + bare }

    private var macVMRef: Ref { Ref(.macVM, id: "mac-vm:" + MacVMManager.vmName(for: session)) }
    private var linuxVMRef: Ref { Ref(.linuxVM, id: "linux-vm:" + MacVMManager.linuxVMName(for: session)) }
    private let hostRef = Ref(.host, id: "host")
    private let unresolved = Ref(kind: .unknown("unresolved"), id: "unresolved")
    /// The "own" value as the package defines it (`kind` "own", id "own"). The package's own
    /// constant is not visible from this package, so the end-to-end tests below prove, through a
    /// real node, that what the app builds is read as "own".
    private let own = Ref(kind: .unknown("own"), id: "own")

    // MARK: The mapping, one row per kind of tool call

    /// The backends' built-in tools, by the names the plugins report (Claude Code's, Codex's shell
    /// and edit items, the canonical names Grok and ACP map onto).
    @Test func theBuiltInToolsOfTheBackendsReportTheOwnEnvironment() {
        for name in [
            "Bash", "BashOutput", "KillShell", "KillBash", "Read", "Edit", "Write", "MultiEdit",
            "NotebookEdit", "NotebookRead", "Grep", "Glob", "LS", "TodoWrite", "Task", "Agent",
            "ExitPlanMode", "AskUserQuestion", "ToolSearch", "Think", "apply_patch",
            "commandExecution", "fileChange",
        ] {
            #expect(target(name) == own, "\(name)")
        }
    }

    /// The app tools that only ask: nothing outside the session changes and nothing is read from
    /// the host.
    @Test func theAppToolsThatOnlyAskReportTheOwnEnvironment() {
        let names = [
            S.qualifiedToolName, qualified(S.askUserToolName), qualified(S.planReviewToolName),
            qualified(S.orchestraAskSupervisorToolName),
        ]
        for name in names {
            #expect(target(name) == own, "\(name)")
        }
    }

    /// Every app tool that changes something outside the session container, or reads the host's
    /// own files (the knowledge graph, the Obsidian vault), acts on the host: the host never
    /// declares coverage, so the step reads `unknown`.
    @Test func theAppToolsThatActOnOrReadTheHostReportTheHost() {
        let names = [
            S.hostExecToolName, S.copyArtifactToolName,
            GitHubPublishGate.toolName, GitPublishGate.toolName,
            S.pullRequestReviewToolName, S.knowledgeAddToolName, S.knowledgeEditToolName,
            S.knowledgeSearchToolName, S.knowledgeGetToolName,
            S.obsidianStatusToolName, S.obsidianListToolName, S.obsidianReadToolName,
            S.obsidianSearchToolName, S.obsidianGraphToolName,
            S.meshSendMessageToolName, S.meshSubscribeTopicToolName, S.meshWaitForMessageToolName,
            S.orchestraWorkerToolName, S.legacyOrchestraWorkerToolName, S.orchestraPlanToolName,
            S.orchestraSuperviseToolName, S.orchestraReplyToWorkerToolName,
            S.orchestraArchiveSubsessionToolName, S.orchestraUpdateWorkerToolName,
            S.obsidianWatchToolName, S.obsidianWriteToolName, S.obsidianPatchToolName,
            S.obsidianMoveToolName, S.obsidianDeleteToolName, S.obsidianOpenToolName,
            S.obsidianCommandToolName, S.obsidianPluginsToolName,
        ].map(qualified)
        for name in names {
            #expect(target(name) == hostRef, "\(name)")
        }
    }

    @Test func theMacVMToolsReportThisSessionsMacVM() {
        for name in [
            S.macVMExecToolName, S.macVMComputerToolName, S.macVMComputerBatchToolName,
            S.macVMOperatorToolName, S.macVMClearNotificationsToolName, S.macVMControlToolName,
        ].map(qualified) {
            #expect(target(name) == macVMRef, "\(name)")
        }
    }

    @Test func theLinuxVMToolsReportThisSessionsLinuxVM() {
        for name in [
            S.linuxVMExecToolName, S.linuxVMComputerToolName, S.linuxVMComputerBatchToolName,
            S.linuxVMControlToolName,
        ].map(qualified) {
            #expect(target(name) == linuxVMRef, "\(name)")
        }
    }

    /// Everything the build does not classify is unresolved, including the names that look like
    /// ours but are not on a list: a bare name, a misspelled prefix, Grok's and ACP's `Tool` for a
    /// tool of unknown kind, and the built-ins that reach the network (they act outside every
    /// environment).
    @Test func aToolThatLeavesTheAgentsEnvironmentToAnUnnamedPlaceIsUnresolved() {
        let names: [String?] = [
            qualified(S.linuxContainerToolName), qualified(S.monitorToolName),
            "mcp__github__create_issue", "mcp__fs__write_file",
            "mcp__nucleic__a_tool_this_build_does_not_classify",
            "Tool", "nucleic__host_exec", "git_publish", "host_exec", "mac_vm_computer",
            "nucleic_monitor", "linux_container", "use_tool", "WebFetch", "WebSearch", "bash",
            "", nil,
        ]
        for name in names {
            #expect(target(name) == unresolved, "\(name ?? "nil")")
        }
    }

    /// Every `mcp__nucleic__*` tool name this build declares is on exactly one list, and only the
    /// two tools that take their target from an argument are unresolved. A new constant that nobody
    /// classified is not in this table: add it here when it is added to the server.
    @Test func everyDeclaredNucleicToolIsClassified() {
        let ownTools: [String] = [
            S.qualifiedToolName, qualified(S.askUserToolName), qualified(S.planReviewToolName),
            qualified(S.orchestraAskSupervisorToolName),
        ]
        let host: [String] = [
            S.hostExecToolName, S.copyArtifactToolName, GitHubPublishGate.toolName,
            GitPublishGate.toolName, S.pullRequestReviewToolName, S.knowledgeAddToolName,
            S.knowledgeEditToolName, S.knowledgeSearchToolName, S.knowledgeGetToolName,
            S.obsidianStatusToolName, S.obsidianListToolName, S.obsidianReadToolName,
            S.obsidianSearchToolName, S.obsidianGraphToolName,
            S.meshSendMessageToolName, S.meshSubscribeTopicToolName,
            S.meshWaitForMessageToolName, S.orchestraWorkerToolName, S.legacyOrchestraWorkerToolName,
            S.orchestraPlanToolName, S.orchestraSuperviseToolName, S.orchestraReplyToWorkerToolName,
            S.orchestraArchiveSubsessionToolName, S.orchestraUpdateWorkerToolName,
            S.obsidianWatchToolName, S.obsidianWriteToolName, S.obsidianPatchToolName,
            S.obsidianMoveToolName, S.obsidianDeleteToolName, S.obsidianOpenToolName,
            S.obsidianCommandToolName, S.obsidianPluginsToolName,
        ].map(qualified)
        let vm: [String] = [
            S.macVMExecToolName, S.macVMComputerToolName, S.macVMComputerBatchToolName,
            S.macVMOperatorToolName, S.macVMClearNotificationsToolName, S.macVMControlToolName,
            S.linuxVMExecToolName, S.linuxVMComputerToolName, S.linuxVMComputerBatchToolName,
            S.linuxVMControlToolName,
        ].map(qualified)
        let argument: [String] = [S.linuxContainerToolName, S.monitorToolName].map(qualified)
        let all = ownTools + host + vm + argument
        #expect(Set(all).count == all.count, "a name is on two lists")
        #expect(ownTools.allSatisfy { target($0) == own })
        #expect(host.allSatisfy { target($0) == hostRef })
        #expect(vm.allSatisfy { target($0) != own && target($0) != hostRef && target($0) != unresolved })
        #expect(argument.allSatisfy { target($0) == unresolved })
    }

    @Test func eachSessionGetsItsOwnVMReference() {
        let other = SessionID(rawValue: "another-session")
        let tool = qualified(S.macVMExecToolName)
        let mine = AppStore.hydrangeaTraceToolTarget(toolName: tool, sessionID: session)
        let theirs = AppStore.hydrangeaTraceToolTarget(toolName: tool, sessionID: other)
        #expect(mine != theirs)
    }

    // MARK: The reference equals the one the environment declared (end to end)

    private func makeTrace(clock: TraceToolTargetClock) throws -> (HydrangeaNodeTrace, URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-tool-target-\(UUID().uuidString)", isDirectory: true)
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

    /// One turn of two steps in the order the adapters emit: step 0 a `Read`; step 1 a call to
    /// `toolName` that leaves no captured event, announced while step 0 is still open and carrying
    /// the target the app reports (or, with `omitTarget`, no target at all, as a producer that
    /// does not say where its calls ran would send it). The session's container is declared the
    /// way the app declares it (unless `containerDeclared` is false, a host-run session), with the
    /// agent's pid when `marked` (what `feedHydrangeaTrace(agentExec:)` adds once something calls
    /// it), and its macOS VM by the real mapper under the session's VM name. The step 1 summary,
    /// the declared container's coverage, and the VM's reference.
    private func summarize(
        toolName: String?, containerDeclared: Bool = true, marked: Bool = true,
        omitTarget: Bool = false
    ) async throws -> (
        summary: HydrangeaTraceStepSummary, container: HydrangeaTraceCoverage, vm: Ref
    ) {
        let clock = TraceToolTargetClock(1_790_000_000_000)
        let (trace, base) = try makeTrace(clock: clock)
        defer { try? FileManager.default.removeItem(at: base) }
        let t0 = clock.value

        let change = HydrangeaGateEnvironmentChange(
            logicalName: ContainerManager.containerName(for: session),
            status: .active(mode: "enforce", subjects: 1), mode: "enforce", isScratch: false,
            roots: ["/wt"], droppedRoots: [], credentialRules: 1,
            members: [HydrangeaGateSessionInfo(
                sessionID: session, lockIdentity: session, worktree: "/wt", gitDir: nil, domain: nil)])
        let container = AppStore.hydrangeaTraceEnvironment(
            change, member: change.members[0], agentPid: marked ? 4242 : nil)

        var mapper = VMGuestEndpointSecurityMapper(
            vm: MacVMManager.vmName(for: session),
            capability: VMGuestEndpointSecurityCapability(expectedExtensionID: "com.example.guest.es"))
        var batch: [HydrangeaTraceObservation] = [
            .agent(sessionID: session, signal: .runStarted, atMs: t0),
        ]
        if containerDeclared {
            batch.append(.environment(sessionID: session, environment: container, atMs: t0 + 1))
        }
        batch += mapper.addMember(session, roots: [], atMs: t0 + 2)
        batch += mapper.apply(status: nil, atMs: t0 + 2)
        func call(_ id: String, _ name: String?, at offset: UInt64) -> HydrangeaTraceObservation {
            let target: Ref? = omitTarget
                ? nil : AppStore.hydrangeaTraceToolTarget(toolName: name, sessionID: session)
            return .agent(
                sessionID: session, signal: .toolCallStarted(toolCallID: id, toolName: name),
                atMs: t0 + offset, environment: target)
        }
        func started(_ index: Int, _ name: String?, at offset: UInt64) -> HydrangeaTraceObservation {
            .agent(
                sessionID: session,
                signal: .stepStarted(StepStarted(
                    stepIndex: index, toolCallID: "c\(index)", toolName: name)),
                atMs: t0 + offset)
        }
        func completed(_ index: Int, _ name: String?, at offset: UInt64) -> HydrangeaTraceObservation {
            .agent(
                sessionID: session,
                signal: .stepCompleted(StepCompleted(
                    stepIndex: index, toolCallID: "c\(index)", toolName: name,
                    durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))),
                atMs: t0 + offset)
        }
        batch += [
            call("c0", "Read", at: 10), started(0, "Read", at: 11),
            call("c1", toolName, at: 20), completed(0, "Read", at: 21), started(1, toolName, at: 22),
            completed(1, toolName, at: 30),
            .agent(sessionID: session, signal: .turnCompleted, atMs: t0 + 31),
        ]
        await trace.process(batch)
        clock.advance(20_000)
        let summary = try await trace.stepSummary(sessionID: session, turn: 0, step: 1)
        return (summary, container.coverage, mapper.environmentRef)
    }

    private func reasons(_ evidence: HydrangeaTraceEvidence) -> [HydrangeaTraceUnknownReason] {
        if case .unknown(let reasons) = evidence { return reasons }
        return []
    }

    /// The environments that cannot vouch for the step, by the file-writes facet: the gate no longer
    /// declares the network facet (it sees `connect` only), so `networkReach` names the container in
    /// every gate-active step (pinned below), and would hide which environment the test is about.
    private func missing(_ summary: HydrangeaTraceStepSummary) -> [String] {
        reasons(summary.outsideWorktreeWrite).compactMap {
            if case .facetMissing(let id) = $0 { return id }
            return nil
        }
    }

    /// The main container: a built-in tool reports the explicit "own" value, the declared container
    /// that runs the agent answers, and the VM that was attached earlier does not taint the step.
    /// This is the end-to-end proof that the value the app builds is the one the package reads as
    /// "own": any other spelling would be an undeclared environment (`unknown`). (A step that ran
    /// `Bash` with a captured shell command reads `unknown` for another reason, finding C; this
    /// step has none.)
    @Test func aBuiltInToolInTheMainContainerIsAnsweredByTheDeclaredContainer() async throws {
        let result = try await summarize(toolName: "Bash")
        // The gate declares no network facet (it sees `connect` only): the container answers for
        // everything else, and the network reach is unknown, naming the container.
        #expect(result.summary.networkReach == .unknown([
            .facetMissing(environment: ContainerManager.containerName(for: session))
        ]))
        #expect(result.summary.outsideWorktreeWrite == .notObserved)
        #expect(result.summary.credentialRead == .notObserved)
        #expect(result.summary.coverage == result.container)
    }

    /// A host-run session declares no container: its built-in tool acted on the host, which
    /// nothing observes, so the same step reads `unknown`.
    @Test func aBuiltInToolInAHostRunSessionReadsUnknown() async throws {
        let result = try await summarize(toolName: "Bash", containerDeclared: false)
        #expect(missing(result.summary) == ["host"])
    }

    /// The session container declared without the agent's pid (what the app writes today, until
    /// `feedHydrangeaTrace(agentExec:)` has a caller): the built-in tool reads `unknown`.
    @Test func aBuiltInToolInAContainerDeclaredWithoutTheAgentMarkReadsUnknown() async throws {
        let result = try await summarize(toolName: "Bash", marked: false)
        #expect(missing(result.summary) == ["host"])
    }

    /// The host's own files: reading the vault or the knowledge graph reads `unknown` for the
    /// host, though a re-run only repeats a read.
    @Test func aReadOfTheHostsFilesReadsUnknown() async throws {
        for name in [qualified(S.obsidianReadToolName), qualified(S.knowledgeSearchToolName)] {
            let result = try await summarize(toolName: name)
            #expect(missing(result.summary) == ["host"], "\(name)")
        }
    }

    /// A producer that passes no target for a call (a future one that simply omits the argument)
    /// is read as unresolved: `unknown`, never "own", although the container is declared and
    /// carries the mark.
    @Test func aToolCallWithNoReportedTargetReadsUnknown() async throws {
        let result = try await summarize(toolName: "Bash", omitTarget: true)
        #expect(missing(result.summary) == ["unresolved"])
    }

    /// The VM: the reference the app reports for `mac_vm_computer` is the one the mapper declared
    /// the VM under. The proof is the coverage: it is the VM's declared (shell-only) coverage, not
    /// the unknown coverage of an environment nothing declared.
    @Test func theMacVMReferenceTheAppReportsIsTheOneTheVMDeclared() async throws {
        let result = try await summarize(toolName: qualified(S.macVMComputerToolName))
        #expect(result.vm == macVMRef)
        #expect(missing(result.summary) == [result.vm.id])
        #expect(result.summary.coverage == HydrangeaTraceCoverage.shellOnly.intersection(result.container))
        #expect(result.summary.coverage != .unknown)
    }

    @Test func aHostToolCallReadsUnknownBecauseNothingObservesTheHost() async throws {
        let result = try await summarize(toolName: qualified(S.hostExecToolName))
        #expect(missing(result.summary) == ["host"])
    }

    /// A publish to GitHub is a host effect: the step reads `unknown` even though the container
    /// is fully covered. (The tool name is the gate's; the gate is not callable by the agent, but
    /// the same row covers the review draft and the other app tools of the host list.)
    @Test func aGitHubPublishReadsUnknown() async throws {
        let result = try await summarize(toolName: GitHubPublishGate.qualifiedToolName)
        #expect(missing(result.summary) == ["host"])
    }

    /// A Linux VM's reference is not the id its guest is declared under (finding in the report):
    /// the step still reads unknown, never `notObserved`.
    @Test func aLinuxVMToolCallReadsUnknown() async throws {
        let result = try await summarize(toolName: qualified(S.linuxVMExecToolName))
        #expect(missing(result.summary) == [linuxVMRef.id])
    }

    /// The unresolved value the app builds is the one the package recognises: the step reads
    /// `unknown` for the never-covered "unresolved" environment, whatever else is declared. A
    /// different spelling would be an undeclared environment of another name.
    @Test func theUnresolvedValueTheAppBuildsIsTheOneThePackageReads() async throws {
        let result = try await summarize(toolName: qualified(S.linuxContainerToolName))
        #expect(missing(result.summary) == ["unresolved"])
    }

    /// A tool of a backend that names everything `Tool` (Grok, ACP) reads `unknown`.
    @Test func aToolNamedToolReadsUnknown() async throws {
        let result = try await summarize(toolName: "Tool")
        #expect(missing(result.summary) == ["unresolved"])
    }
}

/// Virtual time for the node under test.
private final class TraceToolTargetClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: UInt64
    init(_ start: UInt64) { ms = start }
    var value: UInt64 { lock.withLock { ms } }
    func advance(_ by: UInt64) { lock.withLock { ms += by } }
}
