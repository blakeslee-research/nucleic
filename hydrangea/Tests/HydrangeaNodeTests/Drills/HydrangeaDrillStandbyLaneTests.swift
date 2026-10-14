import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// The `standby-has-live-lane` drill (B5 §6.1, wave 2). Safety runs on the node runner with the
/// real resuscitation parts, where the lane liveness stays pending (`liveLanes` is not a
/// capability that runner declares). The lane itself runs on the same scenario timeline over the
/// lane fake mesh: the subject's real lane server and refuge-1's real follower, a real git
/// worktree, a 1-op ring, and the scenario's partitions cutting the link between them.
///
/// The scenario vocabulary has no `standbyLive` kind yet (D1, wave 3), so this runner judges it
/// directly: every step outside a partition is fenced and accepted with equal trees within 1 s;
/// each heal resumes the lane within 3 s; the first heal resumes by cursor and the second resets;
/// and the step-6 rewrite of the 8 MiB file sends at most 2 of its chunks.
@Suite(.serialized) struct HydrangeaDrillStandbyLaneTests {
    static let liveLanes = HydrangeaDrillCapability(rawValue: "liveLanes")
    static let stepTimes: [Double] = [1, 2, 3, 5, 7, 8, 10, 12, 14, 16, 41, 42]
    static let rewriteStep = 6

    @Test func theScenarioFileIsPinned() throws {
        let url = HydrangeaDrillScenarioLibrary.url("standby-has-live-lane")
        let (file, canonical, scenario) = try HydrangeaDrillScenarioLibrary.pin(url)
        #expect(canonical == file)
        #expect(scenario.name == "standby-has-live-lane")
        #expect(scenario.workload.map(\.kind) == [.midTurn])
    }

    @Test func safetyHoldsOnTheNodeRunnerAndLaneLivenessIsPendingThere() async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load("standby-has-live-lane")
        let report = try await HydrangeaDrillNodeRunner.run(scenario)
        #expect(report.safetyHolds)
        #expect(report.results(.safety).allSatisfy { $0.outcome.isPass })
        for result in report.results(.liveness) {
            #expect(result.outcome == .pending(missing: [Self.liveLanes]))
        }
    }

    @Test func theStandbyHoldsALiveLaneThroughBothPartitions() async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load("standby-has-live-lane")
        let standbyRole = try #require(scenario.roles.refuges.first)
        let workload = try #require(scenario.workload.first)
        #expect(scenario.expectations.liveness.allSatisfy { $0.requires == [Self.liveLanes] })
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
            ringOps: 1, files: ["README.md": Data("# lane\n".utf8), "big.bin": big])
        defer { mesh.cleanup() }
        let subject = LaneTestMesh.subject

        // Coverage (§5.1): the standby's real registry, fed its complete candidate at t=0.
        var registry = HydrangeaStandbyRegistry()
        _ = registry.update(
            isStandby: true, localDeviceID: LaneTestMesh.standbyID,
            candidates: await mesh.standbyDelegate.standbyCandidates())
        let coverageShown = registry.coverage.contains { $0.sessionID == LaneTestMesh.session }
        #expect(coverageShown, "\(standbyRole) never published coverage for \(workload.name)")

        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())

        var now = 0.0
        var partitioned = false
        var live: [Int] = []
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

            if let step = Self.stepTimes.firstIndex(of: now).map({ $0 + 1 }) {
                let replica = await mesh.standby.replica(subject)
                let sentBefore = await mesh.owner.servedStats(subject)?.chunksSent ?? 0
                let bigBefore = Set(replica?.state.entries["big.bin"]?.chunks ?? [])
                try mesh.write("steps/step-\(step).txt", "step \(step) at \(now)\n")
                if step == Self.rewriteStep {
                    bigContent.replaceSubrange(
                        5_000_000..<5_000_016, with: Data(repeating: 0xAB, count: 16))
                    try mesh.write("big.bin", bigContent)
                }
                await mesh.owner.noteStepCheckpoint(
                    LaneTestMesh.session, stepIndex: step, transcriptSeq: UInt64(step * 2),
                    checkpoint: nil,
                    nativeCut: NativeCut(
                        backend: .claudeCode, backendSessionID: "drill", relativePath: "lane-1.jsonl",
                        byteLength: 0, sha256: "", stepIndex: step))
                await mesh.settle()
                let accepted = replica?.state.checkpoint
                if accepted?.stepIndex == step, await mesh.standbyMatchesOwner() {
                    live.append(step)
                }
                if step == Self.rewriteStep {
                    let bigAfter = Set(replica?.state.entries["big.bin"]?.chunks ?? [])
                    rewrite = (
                        (await mesh.owner.servedStats(subject)?.chunksSent ?? 0) - sentBefore,
                        bigAfter.subtracting(bigBefore).count)
                }
            }
            if let open = heals.lastIndex(where: { $0.resumedAt == nil }),
                now - heals[open].at <= 3, await mesh.standbyMatchesOwner()
            {
                heals[open].resumedAt = now
            }
        }

        // standbyLive within 1 s for every step outside a partition (no virtual time passes
        // between a step's fence and its check).
        let outside = Self.stepTimes.enumerated().filter { _, at in
            !(at >= 4 && at < 6) && !(at >= 9 && at < 40)
        }.map { $0.offset + 1 }
        #expect(live == outside, "live \(live), expected \(outside)")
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
        #expect(FileManager.default.contents(atPath: try #require(
            await mesh.standby.replica(subject)).treeRoot.appendingPathComponent("big.bin").path)
            == bigContent)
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
