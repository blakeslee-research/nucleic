import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// The three `promotion-from-lane*` drills (B5 §6.2, wave 4), split as `standby-has-live-lane`
/// is. The node runner plays each scenario with the real resuscitation parts: the subject's
/// summary names the workload's `standby`, so refuge-1 is the election's one peer member with
/// the newest copy and is promoted, refuge-2 (the project, no coverage) seizes nothing, and the
/// relaunched subject steps down. `promotedFromLane` is pending there (the runner moves no lane
/// frames). The lane promotion itself runs on the lane fake mesh: the subject's real lane
/// server and refuge-1's real follower over a committed repository with refuge-1's own clone,
/// steps 1–4 completed, step 5 half written when the subject dies, then refuge-1's real
/// `promote`:
/// - Codex (`promotion-from-lane`, `-subsecond`): every step is a v1 checkpoint carrying the
///   rollout's length and digest, so the lane rolls back to step 4 and the rollout copy is placed
///   cut at step 4;
/// - Claude (`-claude`): no step fence carries a checkpoint (only the turn boundary), so the lane
///   is adopted at its tip and the whole JSONL copy is placed.
///
/// The handoff budget is judged on the node clock, as §3.6 measures it; the wall time of the
/// git work is recorded in the test output for the owner's real-hardware run to compare.
@Suite(.serialized) struct HydrangeaDrillPromotionFromLaneTests {
    static let names = [
        "promotion-from-lane", "promotion-from-lane-claude", "promotion-from-lane-subsecond",
    ]
    static let relativeNative = "sessions/rollout-1.jsonl"

    @Test(arguments: names) func theScenarioFileIsPinned(_ name: String) throws {
        let (file, canonical, scenario) = try HydrangeaDrillScenarioLibrary.pin(
            HydrangeaDrillScenarioLibrary.url(name))
        #expect(canonical == file)
        #expect(scenario.name == name)
        #expect(scenario.workload.map(\.standby) == ["refuge-1"])
        #expect(scenario.expectations.liveness.map(\.kind)
            == [.promoted, .promotedFromLane, .stepsDown])
        let lane = try #require(
            scenario.expectations.liveness.first { $0.kind == .promotedFromLane })
        #expect(lane.withinMilliseconds == 100)
        #expect(lane.requires?.contains(.liveLanes) == true)
    }

    @Test(arguments: names) func theNodeRunnerPromotesTheDesignatedStandby(_ name: String)
        async throws
    {
        let scenario = try HydrangeaDrillScenarioLibrary.load(name)
        let report = try await HydrangeaDrillNodeRunner.run(scenario)
        for event in report.events where event.kind == HydrangeaDrillEventKind.ownerChanged.rawValue {
            print("\(name): \(event.role ?? "?") \(event.detail) at \(event.at)s")
        }
        #expect(report.safetyHolds, "\(report.results(.safety))")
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
    }

    @Test(arguments: names) func theStandbyPromotesFromItsLane(_ name: String) async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load(name)
        let codex = !name.hasSuffix("-claude")
        let expectation = try #require(
            scenario.expectations.liveness.first { $0.kind == .promotedFromLane })
        let budget = try #require(expectation.withinMilliseconds)

        let mesh = try await LaneTestMesh.make(committed: true)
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
        if !codex {
            // The previous turn's boundary: a fence with no checkpoint and no cut.
            await mesh.owner.noteStepCheckpoint(
                LaneTestMesh.session, stepIndex: nil, transcriptSeq: nil, checkpoint: nil,
                nativeCut: nil)
            await mesh.settle()
        }
        #expect(await mesh.standbyMatchesOwner())

        // Steps 1-4 complete; Codex fences each with a checkpoint at the rollout's length.
        var atStep4: [String: Data] = [:]
        var nativeAtStep4 = Data()
        for step in 1...4 {
            try mesh.write("steps/step-\(step).txt", "step \(step)\n")
            native.append(Data("{\"step\":\(step)}\n".utf8))
            try native.write(to: rollout)
            await mesh.transcript.append(2)
            await mesh.advance(1)
            if codex {
                await mesh.owner.noteStepCheckpoint(
                    LaneTestMesh.session, stepIndex: step, transcriptSeq: nil,
                    checkpoint: Self.codexCheckpoint(step: step, native: native), nativeCut: nil)
                await mesh.settle()
                let accepted = await mesh.standby.replica(LaneTestMesh.subject)?.state.checkpoint
                #expect(accepted?.stepIndex == step, "step \(step) fence not accepted")
            }
            if step == 4 {
                atStep4 = LaneTestMesh.files(under: mesh.worktree)
                nativeAtStep4 = native
            }
        }
        // Step 5 is half done when the subject dies: a new file, an edit, more rollout.
        try mesh.write("steps/step-5.txt", "step 5, unfinished\n")
        try mesh.write("README.md", "# edited mid-step 5\n")
        native.append(Data("{\"step\":5,\"partial\":true}\n".utf8))
        try native.write(to: rollout)
        await mesh.advance(2.5)
        #expect(await mesh.standbyMatchesOwner(), "step 5's writes did not stream")
        let tip = LaneTestMesh.files(under: mesh.worktree)
        let nativeTip = native

        // The subject is gone; refuge-1 has been elected (the node runner's half) and promotes.
        await mesh.link.setPartitioned(true)
        await mesh.advance(1)
        let destination = URL(fileURLWithPath: mesh.container).appendingPathComponent("adopted")
        let placement = URL(fileURLWithPath: mesh.container)
            .appendingPathComponent("standby-home").appendingPathComponent(Self.relativeNative)
        let startedAt = mesh.clock.now()
        let wallStart = ContinuousClock.now
        let result = await mesh.standby.promote(
            LaneTestMesh.session, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/lane-chat", rollBackToCheckpoint: true, nativePlacement: placement)
        let handoff = mesh.clock.now().timeIntervalSince(startedAt) * 1000
        let wall = ContinuousClock.now - wallStart
        print("\(name): handoff \(handoff) ms on the node clock, \(wall) wall (git work)")
        guard case .success(let promotion) = result else {
            Issue.record("\(name): not promoted: \(result)")
            return
        }
        #expect(handoff <= budget)
        #expect(await mesh.standby.stats.promotions == 1)
        let adopted = LaneTestMesh.files(under: destination.path)
        let placed = FileManager.default.contents(atPath: placement.path)
        if codex {
            #expect(promotion.adopted.rolledBack)
            #expect(promotion.adopted.cut?.stepIndex == 4)
            #expect(adopted == atStep4)
            #expect(placed == nativeAtStep4, "the rollout copy is not cut at step 4")
        } else {
            #expect(!promotion.adopted.rolledBack)
            #expect(adopted == tip)
            #expect(placed == nativeTip)
        }
        #expect(promotion.adopted.nativeTranscript == placement)
        await mesh.standby.finishPromotion(LaneTestMesh.session, committed: true)
        #expect(await mesh.standby.replica(LaneTestMesh.subject) == nil)
        let head = try await GitRunner().checked(["symbolic-ref", "HEAD"], in: destination.path)
        #expect(head == "refs/heads/nucleic/lane-chat")
    }

    static func codexCheckpoint(step: Int, native: Data) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: LaneTestMesh.session, backend: .codex,
            turn: .init(turnIndex: 1, nativeTurnID: "turn-1"), stepIndex: step,
            native: .init(
                backendSessionID: "rollout-1", relativePath: relativeNative,
                byteLength: UInt64(native.count), sha256: HydrangeaLaneKey.digest(native),
                boundary: .codexFunctionCallOutput(callID: "call-\(step)")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(
                path: "/drill/lane", branch: "nucleic/lane-chat",
                headCommit: "0000000000000000000000000000000000000000", uncommittedDigest: nil),
            resume: .init(model: "gpt-6.1", effort: "medium", autoApprove: true, sandbox: .fullAccess),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }
}
