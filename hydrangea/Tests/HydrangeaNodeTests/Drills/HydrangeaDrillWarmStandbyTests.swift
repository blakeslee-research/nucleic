import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// B6's warm standby end to end (`warm-standby-takeover`), split as the promotion-from-lane
/// drills are.
///
/// - **The node runner** plays the scenario with no workload `standby`: the subject's real
///   `HydrangeaStandbyElector` picks refuge-2 (on AC and closer, on a wired path) over refuge-1
///   and stamps it on the summary. The subject crashes; refuge-2 sees the silent path, the relay
///   (lingering) confirms nothing, and the 3 s standby debounce promotes it. Safety holds:
///   one owner throughout, refuge-1 and observer-1 seize nothing, the subject steps down.
/// - **The lane half** runs the real resuscitator over the lane fake mesh: the standby follows
///   because the owner's summary names it (no "Standby Mac" set anywhere), steps 1–4 complete as
///   Codex checkpoints, step 5 half written, then `resuscitateAutomatically` takes the `.lane`
///   code source, rolls back to step 4, adopts in place and commits on activation.
@Suite(.serialized) struct HydrangeaDrillWarmStandbyTests {
    static let name = "warm-standby-takeover"
    static let relativeNative = "sessions/rollout-1.jsonl"

    @Test func theScenarioFilesArePinned() throws {
        for name in [Self.name, "wired-cut-needs-confirmation"] {
            let (file, canonical, scenario) = try HydrangeaDrillScenarioLibrary.pin(
                HydrangeaDrillScenarioLibrary.url(name))
            #expect(canonical == file, "\(name)")
            #expect(scenario.name == name)
        }
        let scenario = try HydrangeaDrillScenarioLibrary.load(Self.name)
        // No designated standby: the election names it.
        #expect(scenario.workload.map(\.standby) == [nil])
        #expect(scenario.expectations.liveness.map(\.kind)
            == [.promoted, .promotedFromLane, .stepsDown])
    }

    @Test func theNodeRunnerPromotesTheElectedStandbyAfterTheDebounce() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            HydrangeaDrillScenarioLibrary.load(Self.name))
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
        let crash = try #require(report.events.first { $0.kind == "crash" })
        let claims = report.events.filter {
            $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue
        }
        #expect(claims.count == 1)
        let claim = try #require(claims.first)
        print("\(Self.name): \(claim.role ?? "?") \(claim.detail) at \(claim.at)s")
        #expect(claim.role == "refuge-2")
        #expect(abs((claim.at - crash.at) - 3.3) < 0.01, "\(claim.at - crash.at)")
    }

    @Test func theElectedStandbyPromotesFromItsLaneThroughTheResuscitator() async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load(Self.name)
        let budget = try #require(scenario.expectations.liveness
            .first { $0.kind == .promotedFromLane }?.withinMilliseconds)

        // The owner's election named the standby; neither host has a "Standby Mac".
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
        #expect(await mesh.standbyMatchesOwner(), "the elected standby did not follow")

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
        // The relay reports the owner's room empty.
        await ports.update([], presence: [LaneTestMesh.ownerID: .hostAbsent])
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
        let wallStart = ContinuousClock.now
        let activation = try await resuscitator.resuscitateAutomatically(
            candidate, activation: ports, validate: {})
        let handoff = mesh.clock.now().timeIntervalSince(startedAt) * 1000
        print("\(Self.name): lane handoff \(handoff) ms on the node clock, \(ContinuousClock.now - wallStart) wall")

        #expect(handoff <= budget)
        #expect(await resuscitator.codeSource(of: LaneTestMesh.session) == .lane)
        let adopted = activation.manifest.worktree.path
        #expect(LaneTestMesh.files(under: adopted.path) == atStep4)
        #expect(await ports.ownership.snapshot()[LaneTestMesh.session]
            == SessionOwnership(ownerDeviceID: LaneTestMesh.standbyID, generation: 2))
        // Committed: the lane's bookkeeping is gone and its tree is the session's worktree.
        #expect(await standby.replica(LaneTestMesh.subject) == nil)
        #expect(await standby.stats.promotions == 1)
        let head = try await GitRunner().checked(["symbolic-ref", "HEAD"], in: adopted.path)
        #expect(head == "refs/heads/nucleic/lane-chat")
    }
}
