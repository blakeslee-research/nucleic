import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
@testable import HydrangeaCore
@testable import HydrangeaNode

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private actor StagedCalls {
    private(set) var finished: [Bool] = []
    private(set) var yielded: [URL] = []
    private(set) var shardRestores = 0
    private(set) var stagedSeenByLane: [Bool] = []
    func finish(_ committed: Bool) { finished.append(committed) }
    func yield(_ url: URL) { yielded.append(url) }
    func shards() { shardRestores += 1 }
    func laneSaw(_ staged: Bool) { stagedSeenByLane.append(staged) }
}

/// B6 slice 2 in `HydrangeaSessionResuscitator`: a standby lane staged at the session's final path
/// is not a crashed attempt's leftover. It is adopted in place, a failed activation leaves it where
/// it is (it is the lane again), and a restore that does not use it asks it to give the path up.
@Suite struct HydrangeaResuscitatorStagedLaneTests {
    private let id = SessionID(rawValue: "staged-session")
    private let owner = "dead-owner"

    private func candidate() -> HydrangeaResuscitationCandidate {
        HydrangeaResuscitationCandidate(summary: WireSessionSummary(
            sessionID: id, projectID: "p", projectName: "Project", backend: .codex,
            status: .running, title: "Session", branch: "nucleic/staged", lastSeq: 1,
            diffStat: nil, updatedAt: epoch, ownership: .baseline(ownerDeviceID: owner)),
            observedAt: epoch)!
    }

    private struct Rig {
        let ports: DrillResuscitationPorts
        let resuscitator: HydrangeaSessionResuscitator
        let calls: StagedCalls
        let root: URL
        /// The session's final path: the drill project's `<worktree base>/<slug>`.
        let worktree: URL
    }

    /// A rig whose standby lane is staged at the final path, holding `staged.txt`. `usable` false:
    /// the lane cannot be adopted (the shards restore instead).
    private func rig(usable: Bool) async throws -> Rig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("staged-lane-\(UUID().uuidString)")
        let worktree = root.appendingPathComponent("worktrees/staged", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try Data("staged\n".utf8).write(to: worktree.appendingPathComponent("staged.txt"))
        let calls = StagedCalls()
        let ports = DrillResuscitationPorts(
            root: root, deviceID: "standby", ownership: DrillOwnershipStore(localDeviceID: "standby"))
        let clock = HydrangeaDrillVirtualClock(start: epoch)
        let resuscitator = ports.resuscitator(
            clock: clock.nodeClock, onRestore: { await calls.shards() },
            restoreFromLane: { request in
                let staged = FileManager.default.fileExists(
                    atPath: request.worktree.appendingPathComponent("staged.txt").path)
                await calls.laneSaw(staged)
                guard usable, staged else { return nil }
                return HydrangeaLaneRestore(
                    restored: HydrangeaRestore.RestoredSession(
                        branch: request.branch ?? "nucleic/staged", branchTipSHA: "lane-base",
                        baseSHA: nil, worktreePath: request.worktree.path, indexUnavailable: true),
                    inPlace: true)
            },
            finishLanePromotion: { _, committed in await calls.finish(committed) },
            stagedLane: { _ in worktree },
            yieldStagedLane: { url in
                await calls.yield(url)
                try? FileManager.default.removeItem(at: url)
            })
        await ports.update([], presence: [owner: .hostAbsent])
        return Rig(ports: ports, resuscitator: resuscitator, calls: calls, root: root, worktree: worktree)
    }

    @Test func aLaneStagedAtTheFinalPathIsNotClearedAndIsAdoptedInPlace() async throws {
        let rig = try await rig(usable: true)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let activation = try await rig.resuscitator.resuscitateAutomatically(
            candidate(), activation: rig.ports, validate: {})
        #expect(await rig.calls.stagedSeenByLane == [true])
        #expect(await rig.resuscitator.codeSource(of: id) == .lane)
        #expect(await rig.calls.shardRestores == 0)
        #expect(await rig.calls.yielded.isEmpty)
        #expect(await rig.calls.finished == [true])
        #expect(activation.manifest.worktree.path.standardizedFileURL.path
            == rig.worktree.standardizedFileURL.path)
        #expect(FileManager.default.contents(
            atPath: rig.worktree.appendingPathComponent("staged.txt").path) == Data("staged\n".utf8))
    }

    @Test func aFailedActivationPutsTheLaneBackAndLeavesTheStagedTree() async throws {
        let rig = try await rig(usable: true)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        await rig.ports.ownership.seed(
            id, SessionOwnership(ownerDeviceID: "someone-else", generation: 2))
        await #expect(throws: HydrangeaResuscitationError.ownershipChanged) {
            _ = try await rig.resuscitator.resuscitateAutomatically(
                candidate(), activation: rig.ports, validate: {})
        }
        #expect(await rig.calls.finished == [false])
        // The worktree is the staged lane again: nothing of it was discarded.
        #expect(FileManager.default.contents(
            atPath: rig.worktree.appendingPathComponent("staged.txt").path) == Data("staged\n".utf8))
        #expect(!FileManager.default.fileExists(
            atPath: rig.root.appendingPathComponent("transcripts/\(id.rawValue)").path))
    }

    @Test func aRestoreThatDoesNotUseTheStagedLaneAsksItToMakeWayFirst() async throws {
        let rig = try await rig(usable: false)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        _ = try await rig.resuscitator.resuscitateAutomatically(
            candidate(), activation: rig.ports, validate: {})
        #expect(await rig.calls.stagedSeenByLane == [true])
        #expect(await rig.calls.yielded.map(\.standardizedFileURL.path)
            == [rig.worktree.standardizedFileURL.path])
        #expect(await rig.calls.shardRestores == 1)
        #expect(await rig.resuscitator.codeSource(of: id) == .shards)
        #expect(!FileManager.default.fileExists(
            atPath: rig.worktree.appendingPathComponent("staged.txt").path))
    }
}
