import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaTrace
@testable import HydrangeaCore
@testable import HydrangeaNode

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

/// B7 (owner decision 2026-10-08): after a takeover the standby re-runs the interrupted step
/// unless the trace shows network reach or a write outside the worktree (or a credential read the
/// summary flags), and asks with `traceUnavailable` whenever the trace cannot vouch for the step.
@Suite struct HydrangeaRedoPolicyTests {
    private let id = SessionID(rawValue: "redo-session")
    /// Lane accepted step 4 of turn 1; the owner died in step 5.
    private let after = HydrangeaRedoStep(turn: 1, step: 4)

    private func decide(
        _ trace: DrillRedoTrace?, policy: HydrangeaRedoPolicy = .init(),
        after: HydrangeaRedoStep? = HydrangeaRedoStep(turn: 1, step: 4)
    ) async -> HydrangeaRedoDecision {
        let checkpoint = Self.checkpoint(turn: after?.turn, step: after?.step ?? 4)
        return await HydrangeaRedoEvaluator(trace: trace, policy: policy)
            .decide(sessionID: id, checkpoint: checkpoint)
    }

    static func checkpoint(turn: Int?, step: Int) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: SessionID(rawValue: "redo-session"), backend: .codex,
            turn: .init(turnIndex: turn, nativeTurnID: "turn"), stepIndex: step,
            native: .init(
                backendSessionID: "rollout-1", relativePath: "sessions/rollout-1.jsonl",
                byteLength: 10, sha256: nil, boundary: .codexFunctionCallOutput(callID: "call-\(step)")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(path: "/dead/worktree", branch: "nucleic/redo", headCommit: nil,
                            uncommittedDigest: nil),
            resume: .init(model: "gpt-6.1", effort: "medium", autoApprove: true, sandbox: .fullAccess),
            createdAt: epoch)
    }

    private func trace(_ interrupted: [HydrangeaTraceBody] = [], tool: String = "apply_patch")
        -> DrillRedoTrace
    {
        .takeover(sessionID: id, turn: 1, completed: 4, toolName: tool, interrupted: interrupted)
    }

    // MARK: Re-run

    @Test func aCleanInterruptedStepReruns() async {
        let decision = await decide(trace())
        #expect(decision.action == .rerun)
        #expect(decision.reruns)
        #expect(decision.reasons.isEmpty)
        #expect(decision.after == after)
        #expect(decision.steps == [HydrangeaRedoStep(turn: 1, step: 5)])
        #expect(decision.toolNames == ["apply_patch"])
    }

    @Test func containerLocalAndLoopbackEffectsStillRerun() async {
        let decision = await decide(trace([
            DrillRedoTrace.write("/tmp/scratch", .containerLocal),
            DrillRedoTrace.connect(.loopback),
        ]))
        #expect(decision.action == .rerun)
    }

    // MARK: Ask on what the trace shows

    @Test func networkReachAsksWithItsEvidence() async {
        let decision = await decide(trace([DrillRedoTrace.connect(.internet)]))
        #expect(decision.action == .ask)
        #expect(decision.reasons == [.networkReach])
        #expect(decision.evidence.count == 1)
    }

    @Test func aWriteOutsideTheWorktreeAsks() async {
        let decision = await decide(trace([DrillRedoTrace.write("/home/agent/x", .sharedMount)]))
        #expect(decision.reasons == [.outsideWorktreeWrite])
    }

    @Test func gitDirWritesAskUnlessThePolicySaysOtherwise() async {
        let git = trace([DrillRedoTrace.write("/repo/.git/refs/heads/x", .gitDir)])
        #expect(await decide(git).reasons == [.outsideWorktreeWrite])
        #expect(await decide(git, policy: .init(gitDirWritesAsk: false)).action == .rerun)
    }

    @Test func aCredentialReadTheSummaryFlagsAsks() async {
        let decision = await decide(trace([
            .credentialRead(HydrangeaTraceCredentialRead(path: "/home/agent/.netrc", via: .known(.kernel))),
        ]))
        #expect(decision.reasons == [.credentialRead])
    }

    @Test func anInProcessNetworkToolAsksWithoutKernelEvidence() async {
        let decision = await decide(trace(tool: "WebFetch"))
        #expect(decision.reasons == [.networkReach])
        #expect(decision.evidence.isEmpty)
    }

    @Test func reasonsComeInDeclarationOrder() async {
        let decision = await decide(trace([
            DrillRedoTrace.write("/home/agent/x", .host),
            DrillRedoTrace.connect(.privateNetwork),
        ]))
        #expect(decision.reasons == [.networkReach, .outsideWorktreeWrite])
    }

    /// The fence for step 5 never arrived, so a re-run from step 4 repeats steps 5 and 6: any of
    /// them reaching the network asks.
    @Test func everyStepAfterTheCheckpointCounts() async {
        var t = DrillRedoTrace.takeover(sessionID: id, turn: 1, completed: 5)
        t.observe(DrillRedoTrace.connect(.internet), at: 6_100)
        let decision = await decide(t)
        #expect(decision.steps.map(\.step) == [5, 6])
        #expect(decision.reasons == [.networkReach])
    }

    // MARK: Never a silent re-run

    @Test func noTraceAsksTraceUnavailable() async {
        let decision = await decide(nil)
        #expect(decision.action == .ask)
        #expect(decision.reasons == [.traceUnavailable])
    }

    @Test func aCheckpointWithoutATurnAsks() async {
        let decision = await decide(trace(), after: nil)
        #expect(decision.reasons == [.traceUnavailable])
        #expect(decision.after == nil)
    }

    @Test func noDataForTheStepAsks() async {
        // The trace stops at step 4: step 5's start never reached this host.
        var t = DrillRedoTrace(sessionID: id)
        t.agent(.turnStarted(turnIndex: 1), at: 1)
        t.attach(at: 2)
        t.agent(.stepStarted(StepStarted(stepIndex: 4, toolCallID: "c4", toolName: "apply_patch")), at: 10)
        let decision = await decide(t)
        #expect(decision.reasons == [.traceUnavailable])
        #expect(decision.steps.isEmpty)
        // Another session's trace, or another turn's, is no data either.
        #expect(await decide(trace(), after: HydrangeaRedoStep(turn: 2, step: 4)).reasons
            == [.traceUnavailable])
    }

    /// A replica holds only sealed segments, so an interrupted step's slice is not covered: the
    /// evidence is `unknown(openTail)` and the decision asks (C3 §4.3), unless every tool is pure.
    @Test func aSealedOnlyReplicaAsksUnlessTheToolIsPure() async {
        let decision = await decide(trace().sealedOnly())
        #expect(decision.reasons == [.traceUnavailable])
        #expect(decision.unknown.contains(.openTail))
        #expect(await decide(trace(tool: "Read").sealedOnly()).action == .rerun)
    }

    @Test func aMissingFacetAsks() async {
        var t = DrillRedoTrace(sessionID: id)
        t.agent(.turnStarted(turnIndex: 1), at: 1)
        t.agent(.stepStarted(StepStarted(stepIndex: 5, toolCallID: "c5", toolName: "Bash")), at: 10)
        let decision = await decide(t)
        #expect(decision.reasons == [.traceUnavailable])
        #expect(decision.unknown.contains(.noEnvironment))
    }

    @Test func aTraceReadFailureAsks() async {
        struct Failing: HydrangeaRedoTraceSource {
            struct Down: Error {}
            func steps(sessionID: SessionID, turn: Int?) async throws -> [HydrangeaTraceStepIndexEntry] {
                throw Down()
            }
            func stepSummary(sessionID: SessionID, turn: Int, step: Int) async throws
                -> HydrangeaTraceStepSummary { throw Down() }
        }
        let decision = await HydrangeaRedoEvaluator(trace: Failing())
            .decide(sessionID: id, checkpoint: Self.checkpoint(turn: 1, step: 4))
        #expect(decision.reasons == [.traceUnavailable])
    }

    // MARK: Configuration

    @Test func theDefaultPolicyEncodesAsNothing() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(HydrangeaRedoPolicy()), as: UTF8.self) == "{}")
        let custom = HydrangeaRedoPolicy(enabled: false, pureTools: ["Read"], gitDirWritesAsk: false)
        let data = try encoder.encode(custom)
        #expect(String(decoding: data, as: UTF8.self)
            == #"{"enabled":false,"gitDirWritesAsk":false,"pureTools":["Read"]}"#)
        #expect(try JSONDecoder().decode(HydrangeaRedoPolicy.self, from: data) == custom)
        #expect(try JSONDecoder().decode(HydrangeaRedoPolicy.self, from: Data("{}".utf8)) == .init())
    }

    @Test func aDefaultConfigurationCarriesNoRedoKey() throws {
        var configuration = HydrangeaNode.Configuration(
            hostName: "h", selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: URL(fileURLWithPath: "/tmp/redo-config"))
        let plain = String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self)
        #expect(!plain.contains("redoPolicy"))
        configuration.redoPolicy.gitDirWritesAsk = false
        let data = try JSONEncoder().encode(configuration)
        #expect(String(decoding: data, as: UTF8.self).contains("redoPolicy"))
        let decoded = try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: data)
        #expect(decoded.redoPolicy == configuration.redoPolicy)
    }
}

/// The resuscitator's half of B7: the decision is made once the session is active here, only for
/// a lane rolled back to a backend checkpoint, and handed to the host's redo delegate.
@Suite struct HydrangeaResuscitatorRedoTests {
    private let id = SessionID(rawValue: "redo-session")
    private let owner = "dead-owner"

    private func candidate() -> HydrangeaResuscitationCandidate {
        HydrangeaResuscitationCandidate(summary: WireSessionSummary(
            sessionID: id, projectID: "p", projectName: "Project", backend: .codex,
            status: .running, title: "Session", branch: "nucleic/redo", lastSeq: 1,
            diffStat: nil, updatedAt: epoch, ownership: .baseline(ownerDeviceID: owner)),
            observedAt: epoch)!
    }

    private func run(
        checkpoint: AgentStepCheckpoint?, trace: DrillRedoTrace?,
        policy: HydrangeaRedoPolicy = .init()
    ) async throws -> (DrillResuscitationPorts, HydrangeaSessionResuscitator, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("redo-\(UUID().uuidString)")
        let ports = DrillResuscitationPorts(
            root: root, deviceID: "standby", ownership: DrillOwnershipStore(localDeviceID: "standby"))
        await ports.setRedoTrace(trace, policy: policy)
        await ports.update([], presence: [owner: .hostAbsent])
        let resuscitator = ports.resuscitator(
            clock: HydrangeaDrillVirtualClock(start: epoch).nodeClock,
            restoreFromLane: { request in
                try? FileManager.default.createDirectory(
                    at: request.worktree, withIntermediateDirectories: true)
                return HydrangeaLaneRestore(
                    restored: HydrangeaRestore.RestoredSession(
                        branch: request.branch ?? "nucleic/redo", branchTipSHA: "lane-base",
                        baseSHA: nil, worktreePath: request.worktree.path, indexUnavailable: true),
                    rolledBackToStep: checkpoint?.stepIndex, checkpoint: checkpoint)
            })
        _ = try await resuscitator.resuscitateAutomatically(
            candidate(), activation: ports, validate: {})
        return (ports, resuscitator, root)
    }

    @Test func aLaneCheckpointGetsADecisionAfterActivation() async throws {
        let checkpoint = HydrangeaRedoPolicyTests.checkpoint(turn: 1, step: 4)
        let (ports, resuscitator, root) = try await run(
            checkpoint: checkpoint,
            trace: .takeover(sessionID: id, turn: 1, completed: 4))
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await ports.activations.count == 1)
        let redo = try #require(await ports.redos.first)
        #expect(redo.decision.action == .rerun)
        #expect(redo.checkpoint == checkpoint)
        #expect(redo.ownerDeviceID == owner)
        #expect(await ports.reruns.map(\.from.stepIndex) == [4])
        #expect(await resuscitator.redoDecision(of: id)?.action == .rerun)
    }

    @Test func noTraceAsksAndDoesNotRerun() async throws {
        let (ports, _, root) = try await run(
            checkpoint: HydrangeaRedoPolicyTests.checkpoint(turn: 1, step: 4), trace: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await ports.reruns.isEmpty)
        #expect(await ports.asks.map(\.reasons) == [[.traceUnavailable]])
    }

    @Test func aLaneAtItsTipHasNothingToRerunFrom() async throws {
        let (ports, resuscitator, root) = try await run(
            checkpoint: nil, trace: .takeover(sessionID: id, turn: 1, completed: 4))
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await ports.activations.count == 1)
        #expect(await ports.redos.isEmpty)
        #expect(await resuscitator.redoDecision(of: id) == nil)
    }

    @Test func aDisabledPolicyDecidesNothing() async throws {
        let (ports, _, root) = try await run(
            checkpoint: HydrangeaRedoPolicyTests.checkpoint(turn: 1, step: 4),
            trace: .takeover(sessionID: id, turn: 1, completed: 4),
            policy: .init(enabled: false))
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await ports.redos.isEmpty)
    }
}
