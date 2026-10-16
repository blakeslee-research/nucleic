import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// The `standby-has-live-lane` drill (B5 §6.1, waves 2–3). Safety runs on the node runner with
/// the real resuscitation parts, where the lane liveness stays pending (`liveLanes` is not a
/// capability that runner declares). The lane itself runs on the same scenario timeline over the
/// lane fake mesh: the subject's real lane server and refuge-1's real follower, a committed git
/// worktree with refuge-1's own clone (so the lane is a git worktree), the transcript streamed
/// into refuge-1's mirror, a 1-op ring, and the scenario's partitions cutting the link.
///
/// This runner judges the scenario's own vocabulary:
/// - `standbyCoverage`: refuge-1's lane finished a reset, and its registry publishes coverage for
///   the session, within `withinSeconds` of the start;
/// - `standbyLive`: every step outside a partition is fenced and accepted within `withinSeconds`
///   with equal trees and the mirror at the step's transcript seq; each heal is live again within
///   3 s; the first heal resumes by cursor and the second resets; the step-6 rewrite of the 8 MiB
///   file sends at most 2 of its chunks.
///
/// The link is not a qualifying wired path (owner decision 2026-10-14: a 2 s cut on one is a
/// failover, so `noTakeover` could not hold; B6 adds a second-path confirmation).
@Suite(.serialized) struct HydrangeaDrillStandbyLaneTests {
    static let stepTimes: [Double] = [1, 2, 3, 5, 7, 8, 10, 12, 14, 16, 41, 42]
    static let rewriteStep = 6
    static let healWindow = 3.0

    @Test func theScenarioFileIsPinned() throws {
        let url = HydrangeaDrillScenarioLibrary.url("standby-has-live-lane")
        let (file, canonical, scenario) = try HydrangeaDrillScenarioLibrary.pin(url)
        #expect(canonical == file)
        #expect(scenario.name == "standby-has-live-lane")
        #expect(scenario.workload.map(\.kind) == [.midTurn])
        #expect(scenario.expectations.liveness.map(\.kind) == [.standbyCoverage, .standbyLive])
    }

    @Test func safetyHoldsOnTheNodeRunnerAndLaneLivenessIsPendingThere() async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load("standby-has-live-lane")
        let report = try await HydrangeaDrillNodeRunner.run(scenario)
        #expect(report.safetyHolds)
        #expect(report.results(.safety).allSatisfy { $0.outcome.isPass })
        for result in report.results(.liveness) {
            #expect(result.outcome == .pending(missing: [.liveLanes]))
        }
    }

    @Test func theStandbyHoldsALiveLaneThroughBothPartitions() async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load("standby-has-live-lane")
        let standbyRole = try #require(scenario.roles.refuges.first)
        let workload = try #require(scenario.workload.first)
        let liveness = scenario.expectations.liveness
        #expect(liveness.allSatisfy { $0.requires == [.liveLanes] })
        let coverage = try #require(liveness.first { $0.kind == .standbyCoverage })
        let live = try #require(liveness.first { $0.kind == .standbyLive })
        #expect(coverage.role == standbyRole && live.role == standbyRole)
        #expect(coverage.session == workload.name && live.session == workload.name)
        let coverageWithin = try #require(coverage.withinSeconds)
        let liveWithin = try #require(live.withinSeconds)

        var faults: [(at: Double, partitioned: Bool)] = []
        for step in scenario.timeline {
            guard case .fault(let fault) = step.action, fault.from == [standbyRole] else { continue }
            switch fault.kind {
            case .partition: faults.append((step.at, true))
            case .heal: faults.append((step.at, false))
            default: break
            }
        }
        #expect(faults.map(\.partitioned) == [true, false, true, false])

        let big = Self.noise(8 * 1024 * 1024)
        let mesh = try await LaneTestMesh.make(
            ringOps: 1, files: ["README.md": Data("# lane\n".utf8), "big.bin": big],
            committed: true)
        defer { mesh.cleanup() }
        let subject = LaneTestMesh.subject
        await mesh.mirror.writeFull([], epoch: 0)
        var registry = HydrangeaStandbyRegistry()

        var now = 0.0
        var coveredAt: Double?
        func sampleCoverage() async {
            guard coveredAt == nil else { return }
            _ = registry.update(
                isStandby: true, localDeviceID: LaneTestMesh.standbyID,
                candidates: await mesh.standbyDelegate.standbyCandidates(),
                lanes: await mesh.standby.coverageState)
            if registry.coverage.contains(where: { $0.sessionID == LaneTestMesh.session }) {
                coveredAt = now
            }
        }
        await mesh.advance(0)
        await sampleCoverage()
        #expect(await mesh.standbyMatchesOwner())

        var partitioned = false
        var liveSteps: [Int] = []
        var heals: [(at: Double, resumedAt: Double?)] = []
        var rewrite: (sent: Int, newChunks: Int)?
        var bigContent = big
        while now < scenario.durationSeconds {
            now += 0.5
            mesh.clock.advance(by: .milliseconds(500))
            for fault in faults where fault.at == now {
                partitioned = fault.partitioned
                await mesh.link.setPartitioned(partitioned)
                if !partitioned { heals.append((now, nil)) }
            }
            await mesh.owner.tick()
            await mesh.standby.tick()
            await mesh.settle()
            await sampleCoverage()

            if let step = Self.stepTimes.firstIndex(of: now).map({ $0 + 1 }) {
                let replica = await mesh.standby.replica(subject)
                let sentBefore = await mesh.owner.servedStats(subject)?.chunksSent ?? 0
                let bigBefore = Set(replica?.state.entries["big.bin"]?.chunks ?? [])
                try mesh.write("steps/step-\(step).txt", "step \(step) at \(now)\n")
                await mesh.transcript.append(2)
                if step == Self.rewriteStep {
                    bigContent.replaceSubrange(
                        5_000_000..<5_000_016, with: Data(repeating: 0xAB, count: 16))
                    try mesh.write("big.bin", bigContent)
                }
                let fencedAt = now
                await mesh.owner.noteStepCheckpoint(
                    LaneTestMesh.session, stepIndex: step, transcriptSeq: nil, checkpoint: nil,
                    nativeCut: NativeCut(
                        backend: .claudeCode, backendSessionID: "drill",
                        relativePath: "lane-1.jsonl", byteLength: 0, sha256: "", stepIndex: step))
                await mesh.settle()
                // No virtual time passes between the fence and this check.
                let accepted = replica?.state.checkpoint
                let mirrored = await mesh.mirror.held?.seq ?? 0
                if accepted?.stepIndex == step, now - fencedAt <= liveWithin,
                    await mesh.standbyMatchesOwner(), mirrored >= (accepted?.transcriptSeq ?? .max),
                    mirrored == (await mesh.transcript.lastSeq)
                {
                    liveSteps.append(step)
                }
                if step == Self.rewriteStep {
                    let bigAfter = Set(replica?.state.entries["big.bin"]?.chunks ?? [])
                    rewrite = (
                        (await mesh.owner.servedStats(subject)?.chunksSent ?? 0) - sentBefore,
                        bigAfter.subtracting(bigBefore).count)
                }
            }
            if let open = heals.lastIndex(where: { $0.resumedAt == nil }),
                now - heals[open].at <= Self.healWindow, await mesh.standbyMatchesOwner()
            {
                heals[open].resumedAt = now
            }
        }

        // standbyCoverage, within its window.
        let shown = try #require(coveredAt, "\(standbyRole) never published coverage")
        #expect(shown <= coverageWithin)
        // standbyLive for every step outside a partition.
        let outside = Self.stepTimes.enumerated().filter { _, at in
            !(at >= 4 && at < 6) && !(at >= 9 && at < 40)
        }.map { $0.offset + 1 }
        #expect(liveSteps == outside, "live \(liveSteps), expected \(outside)")
        // After each heal the lane is live again within 3 s.
        #expect(heals.count == 2)
        for heal in heals {
            #expect(heal.resumedAt != nil, "heal at \(heal.at) did not resume within 3 s")
        }
        // The first heal resumed by cursor; the second, beyond the 1-op ring, reset.
        let stats = try #require(await mesh.owner.servedStats(subject))
        #expect(stats.cursorResumes == 1)
        #expect(stats.resets == 2)
        #expect(await mesh.standby.replica(subject)?.resetsCompleted == 2)
        // The step-6 rewrite: at most 2 of the big file's chunks travelled (plus the step file).
        let measured = try #require(rewrite)
        #expect(measured.newChunks <= 2, "\(measured)")
        #expect(measured.sent <= 3, "\(measured)")
        let lane = try #require(await mesh.standby.replica(subject)).treeRoot
        #expect(FileManager.default.contents(atPath: lane.appendingPathComponent("big.bin").path)
            == bigContent)
        // The lane is a git worktree of refuge-1's own checkout, and the mirror was the
        // stream's alone (the coordinator was told to skip the session).
        #expect(LaneWorktree.isAttached(lane))
        #expect(await mesh.streamed.history.contains([LaneTestMesh.session]))
    }

    static func noise(_ count: Int) -> Data {
        var state: UInt64 = 0xB5
        var data = Data(capacity: count)
        while data.count < count {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            withUnsafeBytes(of: z) { data.append(contentsOf: $0) }
        }
        return data.prefix(count)
    }
}
