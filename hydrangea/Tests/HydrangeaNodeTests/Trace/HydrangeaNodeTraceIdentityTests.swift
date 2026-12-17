import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// OPT-TRACE-IDENTITY over a real node trace: a containerized Claude run of three steps (a `Read`,
/// a `Bash` with a shell command that writes in the worktree, an `Edit`), in the order the real
/// producers emit them:
///
///  1. `turnStarted` (the host, before the backend starts),
///  2. the gate's declaration of the container (no marker, no network facet),
///  3. the exec feed's marked declaration (the sentinel pid first, the real pid once the gate's exec
///     record confirms it),
///  4. each tool call announced "own" BEFORE the previous step completes and its own step starts,
///     with the agent's shell batch and the gate's records inside the step, then the result.
///
/// What each identity fix buys is proved by reverting it alone: the same run with the shell events
/// filed under `agent`, with no marker, or with the network facet declared. (Step 0 is a warm-up:
/// the first step of a clock is announced before any step marker and so reads `basisNotA4`, which
/// is a different question.)
@Suite("Hydrangea node trace identity", .serialized)
struct HydrangeaNodeTraceIdentityTests {
    static let session = HydrangeaNodeTraceTests.session
    static let other = HydrangeaNodeTraceTests.other
    static let containerID = "nucleic-ctr"
    static let container = HydrangeaTraceEnvironmentRef(.container, id: containerID)
    static let own = HydrangeaTraceEnvironmentRef(kind: .unknown("own"), id: "own")
    /// The sentinel the app declares before the gate confirms the agent's real pid.
    static let sentinel = UInt32.max

    /// What the app declares for a gate-active container: no network facet.
    static let declared = HydrangeaTraceCoverage(
        [.shellCommands, .processExec, .fileWrites, .credentialReads])
    /// What the app declared before: the same with the network facet.
    static let withNetwork = HydrangeaTraceCoverage(
        [.shellCommands, .processExec, .fileWrites, .credentialReads, .network])

    static func environment(
        coverage: HydrangeaTraceCoverage, agentPid: UInt32?
    ) -> HydrangeaTraceEnvironment {
        HydrangeaTraceEnvironment(
            environment: container, coverage: coverage, gate: "gate: observe",
            roots: [.init(path: "/wt", scope: .known(.worktree))], agentPid: agentPid)
    }

    static func record(
        _ seq: UInt64, _ type: HydrangeaTraceKernelRecord.RecordType, pid: UInt32, comm: String,
        path: String, sessions: [SessionID] = [session]
    ) -> HydrangeaTraceKernelRecord {
        HydrangeaTraceKernelRecord(
            seq: seq, subjectID: 7, cgroupID: 70, dropped: 0, pid: pid, type: .known(type),
            action: "observed", aux: 0, comm: comm, path: path, sessions: sessions)
    }

    static func completed(_ index: Int, _ name: String) -> HydrangeaTraceAgentSignal {
        .stepCompleted(StepCompleted(
            stepIndex: index, toolCallID: "c\(index)", toolName: name,
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil)))
    }

    static func started(_ index: Int, _ name: String) -> HydrangeaTraceAgentSignal {
        .stepStarted(StepStarted(stepIndex: index, toolCallID: "c\(index)", toolName: name))
    }

    /// An agent shell command as the container's hydrashell reports it, filed under `environmentID`
    /// (the container's logical name after the fix, `agent` before it).
    static func shellBatch(
        under environmentID: String, session: SessionID = session, at atMs: UInt64
    ) -> HydrangeaTraceObservation {
        let event: [String: JSONValue] = [
            "kind": .string("exec"), "argv": .array([.string("sh"), .string("-c"), .string("echo hi")]),
            "cwd": .string("/wt"), "exitCode": .number(0), "shellId": .string("sh-1"),
            "environmentKind": .string(environmentID == "agent" ? "agent" : "container"),
            "environmentId": .string(environmentID), "environmentLabel": .string("Agent"),
        ]
        return .shell(
            sessionID: session, environment: .init(.container, id: environmentID),
            events: [.object(event)], atMs: atMs)
    }

    struct Run {
        var shellUnder = HydrangeaNodeTraceIdentityTests.containerID
        /// The marker the exec feed declares (nil: the feed never ran).
        var marker: UInt32? = HydrangeaNodeTraceIdentityTests.sentinel
        /// A second, confirmed marker declared after the first (the real pid).
        var confirmedPid: UInt32?
        var coverage = HydrangeaNodeTraceIdentityTests.declared
        /// The gate's records of the shell step (in addition to the write its command made).
        var shellStepRecords: [HydrangeaTraceKernelRecord] = []
    }

    struct Result {
        var shellStep: HydrangeaTraceStepSummary
        var editStep: HydrangeaTraceStepSummary
        var events: [HydrangeaTraceEvent]
    }

    static func perform(_ run: Run) async throws -> Result {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        var batch: [HydrangeaTraceObservation] = [
            agent(.turnStarted(turnIndex: 0), 0),
            .environment(
                sessionID: session, environment: environment(coverage: run.coverage, agentPid: nil),
                atMs: t0 + 1),
        ]
        if let marker = run.marker {
            batch.append(.environment(
                sessionID: session, environment: environment(coverage: run.coverage, agentPid: marker),
                atMs: t0 + 2))
        }
        if let confirmed = run.confirmedPid {
            batch.append(.environment(
                sessionID: session,
                environment: environment(coverage: run.coverage, agentPid: confirmed), atMs: t0 + 3))
        }
        batch += [
            // Step 0: a `Read`, the warm-up.
            agent(.toolCallStarted(toolCallID: "c0", toolName: "Read"), 8, environment: own),
            agent(started(0, "Read"), 9),
            // Step 1: Bash with a shell command that writes in the worktree.
            agent(.toolCallStarted(toolCallID: "c1", toolName: "Bash"), 10, environment: own),
            agent(completed(0, "Read"), 11),
            agent(started(1, "Bash"), 12),
            shellBatch(under: run.shellUnder, at: t0 + 13),
            .kernel(
                container: containerID, generation: "g1",
                records: [record(1, .write, pid: 900, comm: "sh", path: "/wt/out.txt")]
                    + run.shellStepRecords,
                atMs: t0 + 14),
            agent(.toolResult(toolCallID: "c1", isError: false), 15),
            // Step 2: Edit, announced while step 1 is still open.
            agent(.toolCallStarted(toolCallID: "c2", toolName: "Edit"), 20, environment: own),
            agent(completed(1, "Bash"), 21),
            agent(started(2, "Edit"), 22),
            agent(.toolResult(toolCallID: "c2", isError: false), 25),
            agent(completed(2, "Edit"), 30),
            agent(.turnCompleted, 31),
        ]
        await trace.process(batch)
        rig.advance(20_000)
        return Result(
            shellStep: try await trace.stepSummary(sessionID: session, turn: 0, step: 1),
            editStep: try await trace.stepSummary(sessionID: session, turn: 0, step: 2),
            events: try await HydrangeaNodeTraceTests.stored(trace))
    }

    static func missing(_ evidence: HydrangeaTraceEvidence) -> [String] {
        guard case .unknown(let reasons) = evidence else { return [] }
        return reasons.compactMap {
            if case .facetMissing(let id) = $0 { return id }
            return nil
        }
    }

    // MARK: The common case

    /// The step with a shell command and a file write, and the step with a file edit: only the
    /// network facet is unknown, and it names the container, nothing else.
    @Test func aContainerizedStepWithAShellCommandAndEditsReadsUnknownOnlyForTheNetwork() async throws {
        let result = try await Self.perform(Run())
        for summary in [result.shellStep, result.editStep] {
            #expect(summary.networkReach == .unknown([.facetMissing(environment: Self.containerID)]))
            #expect(summary.outsideWorktreeWrite == .notObserved)
            #expect(summary.gitDirWrite == .notObserved)
            #expect(summary.credentialRead == .notObserved)
            #expect(summary.coverage == Self.declared)
        }
        // The shell command's events are filed under the container's declared id.
        let shells = result.events.filter { $0.attribution.source == .known(.shell) }
        #expect(!shells.isEmpty)
        #expect(Set(shells.map(\.attribution.environment.id)) == [Self.containerID])
        // Redo: the one reason is the unknown network reach.
        let ask = HydrangeaTraceRedoPolicy().recommend(result.editStep)
        guard case .ask(let reasons) = ask else { Issue.record("expected ask"); return }
        #expect(reasons.count == 1)
        guard case .unknown(let effect, _)? = reasons.first else {
            Issue.record("expected an unknown reason")
            return
        }
        #expect(effect == .networkReach)
    }

    /// A step made only of read-only tools never asks for unknown evidence (here the policy is
    /// told these tools are read-only): the unknown network facet does not change that.
    @Test func anUnknownNetworkReachDoesNotAskForAStepOfOnlyPureTools() async throws {
        let result = try await Self.perform(Run())
        #expect(HydrangeaTraceRedoPolicy(pureTools: ["Edit"]).recommend(result.editStep) == .rerun)
    }

    /// A connect the gate saw is evidence, as before.
    @Test func aConnectIsObserved() async throws {
        let connect = Self.record(
            2, .connect, pid: 901, comm: "curl", path: "tcp4 93.184.216.34:443")
        let result = try await Self.perform(Run(shellStepRecords: [connect]))
        guard case .observed = result.shellStep.networkReach else {
            Issue.record("expected observed, got \(result.shellStep.networkReach)")
            return
        }
        #expect(result.editStep.outsideWorktreeWrite == .notObserved)
    }

    // MARK: Proof rows: each fix reverted alone

    /// (3) reverted: the shell events are filed under `agent`, which nothing declared.
    @Test func shellEventsFiledUnderAgentReadUnknownForAnUndeclaredEnvironment() async throws {
        let result = try await Self.perform(Run(shellUnder: "agent"))
        #expect(Self.missing(result.shellStep.outsideWorktreeWrite) == ["agent"])
        #expect(Self.missing(result.shellStep.credentialRead) == ["agent"])
        // The edit step has no shell event: unaffected.
        #expect(result.editStep.outsideWorktreeWrite == .notObserved)
    }

    /// (1) reverted: no marker, the agent may be on the host.
    @Test func noMarkerCountsTheHost() async throws {
        let result = try await Self.perform(Run(marker: nil))
        #expect(Self.missing(result.shellStep.outsideWorktreeWrite) == ["host"])
        #expect(Self.missing(result.editStep.outsideWorktreeWrite) == ["host"])
    }

    /// (6) reverted: with the network facet declared, a step that only SENT (no connect record)
    /// reads as no network reach. This is the claim the gate cannot back.
    @Test func withTheNetworkFacetDeclaredAnUnconnectedSendReadsNotObserved() async throws {
        let result = try await Self.perform(Run(coverage: Self.withNetwork))
        #expect(result.shellStep.networkReach == .notObserved)
        #expect(result.editStep.networkReach == .notObserved)
    }

    // MARK: The pid

    /// The sentinel reclassifies nothing: a tool's connect counts.
    @Test func theSentinelMarkerHidesNoEvidence() async throws {
        let connect = Self.record(
            2, .connect, pid: 901, comm: "curl", path: "tcp4 93.184.216.34:443")
        let result = try await Self.perform(Run(marker: Self.sentinel, shellStepRecords: [connect]))
        guard case .observed = result.shellStep.networkReach else {
            Issue.record("the connect of another process must count, got \(result.shellStep.networkReach)")
            return
        }
    }

    /// Why the real pid is declared only after a matching exec record: a pid that belongs to
    /// another process of the container hides that process's connect from the evidence.
    @Test func aWrongRealPidWouldHideAToolsConnect() async throws {
        let connect = Self.record(
            2, .connect, pid: 901, comm: "curl", path: "tcp4 93.184.216.34:443")
        let result = try await Self.perform(
            Run(marker: Self.sentinel, confirmedPid: 901, shellStepRecords: [connect]))
        #expect(result.shellStep.networkReach == .unknown([.facetMissing(environment: Self.containerID)]))
    }

    /// The confirmed pid takes the CLI's own connect (its model API) out of the evidence and keeps
    /// a tool's.
    @Test func theConfirmedPidTakesTheCLIsOwnConnectOutAndKeepsTheToolsOwn() async throws {
        let cli = Self.record(
            2, .connect, pid: 311, comm: "claude", path: "tcp4 160.79.104.10:443")
        let onlyCLI = try await Self.perform(
            Run(marker: Self.sentinel, confirmedPid: 311, shellStepRecords: [cli]))
        #expect(onlyCLI.shellStep.networkReach == .unknown([.facetMissing(environment: Self.containerID)]))
        let tool = Self.record(
            3, .connect, pid: 901, comm: "curl", path: "tcp4 93.184.216.34:443")
        let both = try await Self.perform(
            Run(marker: Self.sentinel, confirmedPid: 311, shellStepRecords: [cli, tool]))
        guard case .observed(let ids) = both.shellStep.networkReach else {
            Issue.record("the tool's connect must count, got \(both.shellStep.networkReach)")
            return
        }
        #expect(ids.count == 1)
    }

    // MARK: A shared control container

    /// Two sessions in one container: the marker is per session. The session whose agent runs in
    /// the container is vouched; the one that is host-run (no marker of its own) is not, though the
    /// container is declared live for it too.
    @Test func theMarkerIsPerSessionInASharedContainer() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func steps(_ id: SessionID, marker: UInt32?) -> [HydrangeaTraceObservation] {
            var batch: [HydrangeaTraceObservation] = [
                .agent(sessionID: id, signal: .turnStarted(turnIndex: 0), atMs: t0),
                .environment(
                    sessionID: id,
                    environment: Self.environment(coverage: Self.declared, agentPid: nil),
                    atMs: t0 + 1),
            ]
            if let marker {
                batch.append(.environment(
                    sessionID: id,
                    environment: Self.environment(coverage: Self.declared, agentPid: marker),
                    atMs: t0 + 2))
            }
            batch += [
                .agent(
                    sessionID: id, signal: .toolCallStarted(toolCallID: "c0", toolName: "Read"),
                    atMs: t0 + 8, environment: Self.own),
                .agent(sessionID: id, signal: Self.started(0, "Read"), atMs: t0 + 9),
                .agent(
                    sessionID: id, signal: .toolCallStarted(toolCallID: "c1", toolName: "Edit"),
                    atMs: t0 + 10, environment: Self.own),
                .agent(sessionID: id, signal: Self.completed(0, "Read"), atMs: t0 + 11),
                .agent(sessionID: id, signal: Self.started(1, "Edit"), atMs: t0 + 12),
                .agent(sessionID: id, signal: Self.completed(1, "Edit"), atMs: t0 + 20),
                .agent(sessionID: id, signal: .turnCompleted, atMs: t0 + 21),
            ]
            return batch
        }
        await trace.process(steps(Self.session, marker: Self.sentinel))
        await trace.process(steps(Self.other, marker: nil))
        rig.advance(20_000)
        let marked = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        let unmarked = try await trace.stepSummary(sessionID: Self.other, turn: 0, step: 1)
        #expect(marked.outsideWorktreeWrite == .notObserved)
        #expect(Self.missing(unmarked.outsideWorktreeWrite) == ["host"])
    }
}
