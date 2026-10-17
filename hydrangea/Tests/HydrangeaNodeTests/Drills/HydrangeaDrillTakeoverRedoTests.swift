import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// B7's drill pair, split as the promotion-from-lane drills are.
///
/// - **The node runner** plays each scenario: the subject crashes mid step 5, refuge-1 (on a
///   wired path, its socket lingering at the relay) is promoted after the 3 s standby debounce,
///   and safety holds. The lane expectation stays pending (`liveLanes`).
/// - **The lane half** runs the real resuscitator over the lane fake mesh with a fake trace
///   source: steps 1–4 complete as Codex checkpoints, step 5 half written, then
///   `resuscitateAutomatically` adopts the lane rolled back to step 4 and decides about step 5.
///   `takeover-redo-clean`'s trace shows only worktree writes, so the host re-runs step 5 from
///   the checkpoint; `takeover-redo-asks`'s shows an internet connect, so the host records an ask
///   (`networkReach`) and re-runs nothing. The `promotedFromLane` expectation's `outcome` (and
///   `reason`) say which.
@Suite(.serialized) struct HydrangeaDrillTakeoverRedoTests {
    static let names = ["takeover-redo-clean", "takeover-redo-asks"]
    static let relativeNative = "sessions/rollout-1.jsonl"

    @Test func theScenarioFilesArePinned() throws {
        for name in Self.names {
            let (file, canonical, scenario) = try HydrangeaDrillScenarioLibrary.pin(
                HydrangeaDrillScenarioLibrary.url(name))
            #expect(canonical == file, "\(name)")
            #expect(scenario.name == name)
            #expect(scenario.expectations.liveness.map(\.kind)
                == [.promoted, .promotedFromLane, .stepsDown])
        }
        let lane = { (name: String) in
            try HydrangeaDrillScenarioLibrary.load(name).expectations.liveness[1]
        }
        #expect(try lane("takeover-redo-clean").outcome == "rerun")
        #expect(try lane("takeover-redo-clean").reason == nil)
        #expect(try lane("takeover-redo-asks").outcome == "ask")
        #expect(try lane("takeover-redo-asks").reason == "networkReach")
    }

    @Test(arguments: names)
    func theNodeRunnerPromotesTheStandbyAndSafetyHolds(name: String) async throws {
        let report = try await HydrangeaDrillNodeRunner.run(HydrangeaDrillScenarioLibrary.load(name))
        for result in report.results(.safety) {
            #expect(result.outcome.isPass, "\(name) \(result.expectation.kind): \(result.outcome)")
        }
        for result in report.results(.liveness) {
            if result.expectation.kind == .promotedFromLane {
                #expect(result.outcome == .pending(missing: [.liveLanes]))
            } else {
                #expect(result.outcome.isPass, "\(name) \(result.expectation.kind): \(result.outcome)")
            }
        }
        let crash = try #require(report.events.first { $0.kind == "crash" })
        let claims = report.events.filter {
            $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue
        }
        #expect(claims.count == 1)
        #expect(claims.first?.role == "refuge-1")
        #expect(abs(((claims.first?.at ?? 0) - crash.at) - 3.3) < 0.01)
    }

    @Test(arguments: names)
    func theLaneHalfRerunsOrAsksByTheTrace(name: String) async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load(name)
        let expectation = try #require(scenario.expectations.liveness
            .first { $0.kind == .promotedFromLane })
        let budget = try #require(expectation.withinMilliseconds)
        // What step 5 did besides its worktree write, by the scenario's expected reason.
        let interrupted: [HydrangeaTraceBody] = expectation.reason == "networkReach"
            ? [DrillRedoTrace.connect(.internet)] : []

        let mesh = try await LaneTestMesh.make(
            committed: true, pin: nil, elected: LaneTestMesh.standbyID)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        await mesh.mirror.writeFull([], epoch: 0)
        let rollout = URL(fileURLWithPath: mesh.container)
            .appendingPathComponent("owner-home").appendingPathComponent(Self.relativeNative)
        try FileManager.default.createDirectory(
            at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        var native = Data("{\"type\":\"session_meta\"}\n".utf8)
        try native.write(to: rollout)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: rollout, backendSessionID: "rollout-1", relativePath: Self.relativeNative),
            for: LaneTestMesh.session)
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner(), "the standby did not follow")

        var atStep4: [String: Data] = [:]
        for step in 1...4 {
            try mesh.write("steps/step-\(step).txt", "step \(step)\n")
            native.append(Data("{\"step\":\(step)}\n".utf8))
            try native.write(to: rollout)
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
        await mesh.advance(2.5)
        await mesh.link.setPartitioned(true)
        await mesh.advance(1)

        let root = URL(fileURLWithPath: mesh.container).appendingPathComponent("rescue")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("worktrees"), withIntermediateDirectories: true)
        let ports = DrillResuscitationPorts(
            root: root, deviceID: LaneTestMesh.standbyID,
            ownership: DrillOwnershipStore(localDeviceID: LaneTestMesh.standbyID))
        await ports.update([], presence: [LaneTestMesh.ownerID: .hostAbsent])
        // The trace of the dead owner's turn 1, held through the crash.
        await ports.setRedoTrace(DrillRedoTrace.takeover(
            sessionID: LaneTestMesh.session, turn: 1, completed: 4, interrupted: interrupted))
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
        print("\(name): \(decision.action.rawValue) \(decision.reasons.map(\.rawValue)) "
            + "after \(decision.after.map { "\($0.turn).\($0.step)" } ?? "?") "
            + "steps \(decision.steps.map(\.step)) in \(handoff) ms")
        #expect(decision.action.rawValue == expectation.outcome)
        #expect(decision.after == HydrangeaRedoStep(turn: 1, step: 4))
        #expect(decision.steps == [HydrangeaRedoStep(turn: 1, step: 5)])
        let redos = await ports.redos
        #expect(redos.count == 1)
        #expect(redos.first?.checkpoint.stepIndex == 4)
        #expect(redos.first?.worktreePath == activation.manifest.worktree.path.path)
        switch decision.action {
        case .rerun:
            #expect(decision.reasons.isEmpty)
            #expect(await ports.reruns.map(\.from.stepIndex) == [4])
            #expect(await ports.asks.isEmpty)
        case .ask:
            #expect(decision.reasons.map(\.rawValue) == [expectation.reason].compactMap { $0 })
            #expect(decision.evidence.count == 1)
            #expect(await ports.reruns.isEmpty)
            #expect(await ports.asks.count == 1)
        }
    }
}
