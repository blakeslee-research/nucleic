import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
@testable import HydrangeaCore
@testable import HydrangeaNode

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private actor LaneCalls {
    private(set) var requests: [HydrangeaLaneRestoreRequest] = []
    private(set) var finished: [(SessionID, Bool)] = []
    private(set) var shardRestores = 0
    func requested(_ request: HydrangeaLaneRestoreRequest) { requests.append(request) }
    func finish(_ id: SessionID, _ committed: Bool) { finished.append((id, committed)) }
    func shards() { shardRestores += 1 }
}

/// B6's `.lane` code source in `HydrangeaSessionResuscitator`: the standby lane before the shards,
/// the native file from the lane's verified copy, and the adoption committed on activation or put
/// back on any failure.
@Suite struct HydrangeaResuscitatorLaneSourceTests {
    private let id = SessionID(rawValue: "lane-source-session")
    private let owner = "dead-owner"

    private func candidate(backend: BackendID) -> HydrangeaResuscitationCandidate {
        HydrangeaResuscitationCandidate(summary: WireSessionSummary(
            sessionID: id, projectID: "p", projectName: "Project", backend: backend,
            status: .running, title: "Session", branch: "nucleic/lane-source", lastSeq: 1,
            diffStat: nil, updatedAt: epoch, ownership: .baseline(ownerDeviceID: owner)),
            observedAt: epoch)!
    }

    private struct Rig {
        let ports: DrillResuscitationPorts
        let resuscitator: HydrangeaSessionResuscitator
        let calls: LaneCalls
        let root: URL
    }

    /// `lane` answers the `.lane` source; nil there means no usable lane.
    private func rig(
        lane: (@Sendable (HydrangeaLaneRestoreRequest) async -> HydrangeaLaneRestore?)?
    ) async -> Rig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-source-\(UUID().uuidString)")
        let calls = LaneCalls()
        let ports = DrillResuscitationPorts(
            root: root, deviceID: "standby", ownership: DrillOwnershipStore(localDeviceID: "standby"))
        let clock = HydrangeaDrillVirtualClock(start: epoch)
        var source: (@Sendable (HydrangeaLaneRestoreRequest) async -> HydrangeaLaneRestore?)?
        if let lane {
            source = { request in
                await calls.requested(request)
                return await lane(request)
            }
        }
        let resuscitator = ports.resuscitator(
            clock: clock.nodeClock, onRestore: { await calls.shards() },
            restoreFromLane: source,
            finishLanePromotion: { id, committed in await calls.finish(id, committed) })
        // The relay reports the owner's room empty.
        await ports.update([], presence: [owner: .hostAbsent])
        return Rig(ports: ports, resuscitator: resuscitator, calls: calls, root: root)
    }

    /// A lane adoption the way the node reports one: the worktree in place at the request's path.
    private static func adopt(
        _ request: HydrangeaLaneRestoreRequest, step: Int?, native: Data? = nil
    ) -> HydrangeaLaneRestore? {
        do {
            try FileManager.default.createDirectory(
                at: request.worktree, withIntermediateDirectories: true)
            try Data("from the lane\n".utf8).write(
                to: request.worktree.appendingPathComponent("lane.txt"))
            var placed: URL?
            if let native, let placement = request.nativePlacement {
                try FileManager.default.createDirectory(
                    at: placement.deletingLastPathComponent(), withIntermediateDirectories: true)
                try native.write(to: placement)
                placed = placement
            }
            return HydrangeaLaneRestore(
                restored: HydrangeaRestore.RestoredSession(
                    branch: request.branch ?? "nucleic/lane", branchTipSHA: "lane-base",
                    baseSHA: nil, worktreePath: request.worktree.path, indexUnavailable: true),
                nativeTranscript: placed, rolledBackToStep: step)
        } catch {
            return nil
        }
    }

    @Test func aResuscitationThatFailsAfterAdoptionPutsTheLaneBack() async throws {
        let rig = await rig(lane: { Self.adopt($0, step: 4) })
        defer { try? FileManager.default.removeItem(at: rig.root) }
        // Another host claimed the session meanwhile: the ownership check refuses activation.
        await rig.ports.ownership.seed(
            id, SessionOwnership(ownerDeviceID: "someone-else", generation: 2))
        await #expect(throws: HydrangeaResuscitationError.ownershipChanged) {
            _ = try await rig.resuscitator.resuscitateAutomatically(
                candidate(backend: .codex), activation: rig.ports, validate: {})
        }
        let finished = await rig.calls.finished
        #expect(finished.count == 1)
        #expect(finished.first?.1 == false)
    }

}
