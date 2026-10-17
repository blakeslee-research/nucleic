import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// `takeover-redo-clean-tail`: B7's re-run with the trace streamed on the lane (B5 lane tail),
/// split as the other redo drills are.
///
/// - **The node runner** plays the scenario: the subject crashes mid step 5, refuge-1 is promoted
///   after the 3 s standby debounce, and safety holds; the lane expectation stays pending.
/// - **The lane half** runs the real resuscitator over the lane fake mesh. Unlike
///   `takeover-redo-clean`, nothing hands the standby a trace: the owner's lane streams its open
///   trace tail (nothing was sealed), the standby's own `HydrangeaNodeTrace` takes each frame in,
///   and that trace is the redo decision's evidence source. Step 5 wrote only inside the
///   worktree, so the standby re-runs it from the step-4 checkpoint without asking; the same
///   standby without the tail would have asked (`traceUnavailable`).
@Suite(.serialized) struct HydrangeaDrillTakeoverRedoTailTests {
    static let name = "takeover-redo-clean-tail"

    /// The owner's trace as its lane reads it: the dead owner's turn, revealed step by step, all
    /// of it still unsealed.
    actor OwnerTrace {
        let events: [HydrangeaTraceEvent]
        private var revealed = 0

        init(_ trace: DrillRedoTrace) { events = trace.events }

        /// Everything up to and including step `step`'s events.
        func reveal(throughStep step: Int) {
            revealed = events.prefix(while: { ($0.attribution.step.index ?? 0) <= step }).count
        }

        func tail() -> HydrangeaTraceTail? {
            let open = Array(events.prefix(revealed))
            return HydrangeaTraceTail(
                sessionID: LaneTestMesh.session, generation: 1, events: open,
                liveThroughMs: (open.last?.atMs ?? 0) + 100, afterSeq: 0)
        }
    }

    /// The standby's trace: no producer, nothing sealed, and only what the lane brings.
    static func standbyTrace() throws -> HydrangeaNodeTrace {
        let rig = try HydrangeaNodeTraceRig()
        return HydrangeaNodeTrace(
            configuration: .init(
                enabled: false, durabilityStoreRoot: rig.durability, contextRefreshInterval: 0),
            store: rig.store(),
            keyring: HydrangeaTraceKeyring(provider: { @Sendable _ in HydrangeaNodeTraceRig.key }),
            dependencies: .init(
                resolveSession: { _ in nil }, ownerDeviceID: { LaneTestMesh.standbyID },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
    }

    @Test func theScenarioFileIsPinned() throws {
        let (file, canonical, scenario) = try HydrangeaDrillScenarioLibrary.pin(
            HydrangeaDrillScenarioLibrary.url(Self.name))
        #expect(canonical == file)
        #expect(scenario.name == Self.name)
        #expect(scenario.expectations.liveness.map(\.kind) == [.promoted, .promotedFromLane, .stepsDown])
        #expect(scenario.expectations.liveness[1].outcome == "rerun")
        #expect(scenario.expectations.liveness[1].reason == nil)
    }

    @Test func theNodeRunnerPromotesTheStandbyAndSafetyHolds() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(HydrangeaDrillScenarioLibrary.load(Self.name))
        for result in report.results(.safety) {
            #expect(result.outcome.isPass, "\(result.expectation.kind): \(result.outcome)")
        }
        for result in report.results(.liveness) {
            if result.expectation.kind == .promotedFromLane {
                #expect(result.outcome == .pending(missing: [.liveLanes]))
            } else {
                #expect(result.outcome.isPass, "\(result.expectation.kind): \(result.outcome)")
            }
        }
        let claims = report.events.filter {
            $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue
        }
        #expect(claims.count == 1)
        #expect(claims.first?.role == "refuge-1")
    }

    @Test func theLaneHalfRerunsFromTheStreamedTail() async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load(Self.name)
        let expectation = try #require(scenario.expectations.liveness
            .first { $0.kind == .promotedFromLane })
        let budget = try #require(expectation.withinMilliseconds)

        let ownerTrace = OwnerTrace(DrillRedoTrace.takeover(
            sessionID: LaneTestMesh.session, turn: 1, completed: 4))
        let standbyTrace = try Self.standbyTrace()
        let mesh = try await LaneTestMesh.make(
            committed: true, pin: nil, elected: LaneTestMesh.standbyID,
            ownerTraceTail: { _ in await ownerTrace.tail() },
            standbyTraceTail: { tail, project in
                await standbyTrace.receiveFollowedTail(tail, projectUUID: project)
            })
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        await mesh.mirror.writeFull([], epoch: 0)
        let relativeNative = HydrangeaDrillTakeoverRedoTests.relativeNative
        let rollout = URL(fileURLWithPath: mesh.container)
            .appendingPathComponent("owner-home").appendingPathComponent(relativeNative)
        try FileManager.default.createDirectory(
            at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        var native = Data("{\"type\":\"session_meta\"}\n".utf8)
        try native.write(to: rollout)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: rollout, backendSessionID: "rollout-1", relativePath: relativeNative),
            for: LaneTestMesh.session)
        await ownerTrace.reveal(throughStep: 0)
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner(), "the standby did not follow")

        var atStep4: [String: Data] = [:]
        for step in 1...4 {
            try mesh.write("steps/step-\(step).txt", "step \(step)\n")
            native.append(Data("{\"step\":\(step)}\n".utf8))
            try native.write(to: rollout)
            await ownerTrace.reveal(throughStep: step)
            await mesh.transcript.append(2)
            await mesh.advance(1)
            await mesh.owner.noteStepCheckpoint(
                LaneTestMesh.session, stepIndex: step, transcriptSeq: nil,
                checkpoint: HydrangeaDrillPromotionFromLaneTests.codexCheckpoint(
                    step: step, native: native),
                nativeCut: nil)
            await mesh.settle()
            if step == 4 { atStep4 = LaneTestMesh.files(under: mesh.worktree) }
        }
        try mesh.write("steps/step-5.txt", "step 5, unfinished\n")
        await ownerTrace.reveal(throughStep: 5)
        await mesh.advance(2.5)
        await mesh.link.setPartitioned(true)
        await mesh.advance(1)

        // What the standby's trace holds of the dead owner's turn: step 5, vouched for.
        let overview = try await standbyTrace.overview(sessionID: LaneTestMesh.session)
        #expect(overview.steps.map(\.index) == [1, 2, 3, 4, 5])
        guard case .liveThrough = overview.completeness else {
            Issue.record("the streamed tail vouches for step 5, got \(overview.completeness)")
            return
        }
        let ownerStats = try #require(await mesh.owner.servedStats(LaneTestMesh.subject))
        #expect(ownerStats.traceTailFrames >= 5)

        let root = URL(fileURLWithPath: mesh.container).appendingPathComponent("rescue")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("worktrees"), withIntermediateDirectories: true)
        let ports = DrillResuscitationPorts(
            root: root, deviceID: LaneTestMesh.standbyID,
            ownership: DrillOwnershipStore(localDeviceID: LaneTestMesh.standbyID))
        await ports.update([], presence: [LaneTestMesh.ownerID: .hostAbsent])
        // The evidence source is the standby's real trace, holding only what the lane streamed.
        await ports.setRedoTrace(standbyTrace)
        let standby = mesh.standby
        let resuscitator = ports.resuscitator(
            clock: mesh.clock.nodeClock,
            restoreFromLane: { request in
                guard case .success(let promotion) = await standby.promote(
                    request.sessionID, ownerGeneration: request.ownerGeneration, repoPath: repo,
                    destination: request.worktree, branch: request.branch,
                    rollBackToCheckpoint: request.rollBackToCheckpoint,
                    nativePlacement: request.nativePlacement)
                else { return nil }
                return HydrangeaLaneRestore(promotion.adopted)
            },
            finishLanePromotion: { id, committed in
                await standby.finishPromotion(id, committed: committed)
            })
        let candidate = try #require(HydrangeaResuscitationCandidate(
            summary: WireSessionSummary(
                sessionID: LaneTestMesh.session, projectID: "p", projectName: "Project",
                backend: .codex, status: .running, title: "Lane chat",
                branch: "nucleic/lane-chat", lastSeq: 1, diffStat: nil,
                updatedAt: mesh.clock.now(),
                ownership: .baseline(ownerDeviceID: LaneTestMesh.ownerID),
                standbyDeviceID: LaneTestMesh.standbyID),
            observedAt: mesh.clock.now()))

        let startedAt = mesh.clock.now()
        let activation = try await resuscitator.resuscitateAutomatically(
            candidate, activation: ports, validate: {})
        let handoff = mesh.clock.now().timeIntervalSince(startedAt) * 1000
        #expect(handoff <= budget)
        #expect(await resuscitator.codeSource(of: LaneTestMesh.session) == .lane)
        #expect(LaneTestMesh.files(under: activation.manifest.worktree.path.path) == atStep4)

        let decision = try #require(await resuscitator.redoDecision(of: LaneTestMesh.session))
        print("\(Self.name): \(decision.action.rawValue) \(decision.reasons.map(\.rawValue)) "
            + "after \(decision.after.map { "\($0.turn).\($0.step)" } ?? "?") "
            + "steps \(decision.steps.map(\.step)) in \(handoff) ms")
        #expect(decision.action.rawValue == expectation.outcome)
        #expect(decision.reasons.isEmpty)
        #expect(decision.after == HydrangeaRedoStep(turn: 1, step: 4))
        #expect(decision.steps == [HydrangeaRedoStep(turn: 1, step: 5)])
        #expect(await ports.reruns.map(\.from.stepIndex) == [4])
        #expect(await ports.asks.isEmpty)

        // The control: a standby whose trace never got the tail asks instead.
        let without = await HydrangeaRedoEvaluator(trace: try Self.standbyTrace()).decide(
            sessionID: LaneTestMesh.session,
            checkpoint: HydrangeaDrillPromotionFromLaneTests.codexCheckpoint(step: 4, native: native))
        #expect(without.action == .ask)
        #expect(without.reasons == [.traceUnavailable])
    }
}
