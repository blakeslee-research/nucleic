import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

private let projectUUID = UUID(uuidString: "B9B90000-0000-4000-8000-0000000000B9")!

private func sid(_ raw: String) -> SessionID { SessionID(rawValue: raw) }
private func lane(_ raw: String) -> LaneSubject { .session(sessionID: sid(raw)) }

/// What each test host answers to `mirrorWorktree(_:)`: the shared fake host of the mirror suites
/// predates it, so its answers live here, per host.
private final class SettledWorktrees: @unchecked Sendable {
    static let shared = SettledWorktrees()
    private let lock = NSLock()
    private var answers: [ObjectIdentifier: [SessionID: HydrangeaSessionWorktree]] = [:]

    func set(_ worktree: HydrangeaSessionWorktree?, for id: SessionID, on host: MirrorLaneHost) {
        lock.withLock { answers[ObjectIdentifier(host), default: [:]][id] = worktree }
    }

    func answer(_ id: SessionID, on host: MirrorLaneHost) -> HydrangeaSessionWorktree? {
        lock.withLock { answers[ObjectIdentifier(host)]?[id] }
    }

    func forget(_ host: MirrorLaneHost) { lock.withLock { answers[ObjectIdentifier(host)] = nil } }
}

extension MirrorLaneHost {
    func mirrorWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        SettledWorktrees.shared.answer(id, on: self)
    }
}

/// B9 W3, settled mirroring (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3.2, decision 6):
/// a chat that finished, was interrupted or errored (and is not archived) answers nil to
/// `sessionWorktree`, so no standby is served a finished chat, but its owner serves a mirror
/// follower once, from `mirrorWorktree`: the follower takes the settled state, then detaches
/// (`stop`) and sets the mirror down, and asks again only when the chat's `updatedAt` moves.
@Suite(.serialized) struct HydrangeaLaneMirrorSettledServingTests {
    typealias Mesh = HydrangeaLaneMirrorTests.Mesh
    typealias Member = HydrangeaLaneMirrorTests.Member
    static let ownerID = HydrangeaLaneMirrorTests.ownerID
    static let standbyID = HydrangeaLaneMirrorTests.standbyID
    static let mirrorID = HydrangeaLaneMirrorTests.mirrorID

    /// A finished chat of the owner in `worktree`, with the host answering its worktree to
    /// mirrors only.
    static func publishSettled(
        _ mesh: Mesh, _ worktree: String, updated: TimeInterval = 0, answering: Bool = true
    ) -> Member {
        let member = Member(
            "alpha-lead", mesh.path(worktree), created: 0, status: .finished, updated: updated)
        mesh.publish([member])
        SettledWorktrees.shared.set(
            answering
                ? HydrangeaSessionWorktree(
                    sessionID: member.id, path: member.worktree, branch: member.branch,
                    projectUUID: projectUUID, ownerGeneration: 1)
                : nil,
            for: member.id, on: mesh.ownerHost)
        return member
    }

    @Test func aSettledSessionIsServedToAMirrorFollowerAndToNoOtherRole() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer {
            SettledWorktrees.shared.forget(mesh.ownerHost)
            mesh.cleanup()
        }
        _ = Self.publishSettled(mesh, "alpha")
        // The host reads it as gone for everything but a mirror.
        #expect(await mesh.ownerHost.sessionWorktree(sid("alpha-lead")) == nil)

        // A standby (or anything but a mirror) is refused as before: nothing finished is streamed.
        let standby = MirrorFrameSink()
        await mesh.owner.serve(
            HydrangeaLaneMirrorTests.standbyRequest("alpha-lead"),
            from: HydrangeaLaneMirrorTests.peer(Self.standbyID), sink: standby.sink)
        #expect(await standby.ends == [.sessionGone])

        // The mirror follower is served: a reset, no end.
        let served = MirrorFrameSink()
        await mesh.owner.serve(
            HydrangeaLaneMirrorTests.mirrorRequest("alpha-lead"),
            from: HydrangeaLaneMirrorTests.peer(Self.mirrorID), sink: served.sink)
        await served.untilFrames(1)
        #expect(await served.ends.isEmpty)
        #expect(await served.frames.contains { $0.reset != nil })
        #expect(await mesh.owner.stats.mirrorsServed == 1)

        // The caps and the peer check still apply to it.
        let stranger = MirrorFrameSink()
        await mesh.owner.serve(
            HydrangeaLaneMirrorTests.mirrorRequest("alpha-lead"),
            from: HydrangeaLaneMirrorTests.peer("keyless-mac"), sink: stranger.sink)
        #expect(await stranger.ends == [.notDesignated])
    }

    @Test func aSettledSessionTheHostDoesNotAnswerStaysGone() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer {
            SettledWorktrees.shared.forget(mesh.ownerHost)
            mesh.cleanup()
        }
        _ = Self.publishSettled(mesh, "alpha", answering: false)
        let sink = MirrorFrameSink()
        await mesh.owner.serve(
            HydrangeaLaneMirrorTests.mirrorRequest("alpha-lead"),
            from: HydrangeaLaneMirrorTests.peer(Self.mirrorID), sink: sink.sink)
        #expect(await sink.ends == [.sessionGone])
        #expect(await mesh.owner.stats.mirrorsServed == 0)
    }

    @Test func theOwnerKeepsServingASettledLaneToItsMirrorsButNotToAStandbyOnIt() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer {
            SettledWorktrees.shared.forget(mesh.ownerHost)
            mesh.cleanup()
        }
        let member = Self.publishSettled(mesh, "alpha")
        let served = MirrorFrameSink()
        await mesh.owner.serve(
            HydrangeaLaneMirrorTests.mirrorRequest("alpha-lead"),
            from: HydrangeaLaneMirrorTests.peer(Self.mirrorID), sink: served.sink)
        await served.untilFrames(1)

        // Past the revalidation interval the lane is still served: `sessionWorktree` is nil, but
        // only a mirror is on it and the host still answers the same worktree.
        for _ in 0..<3 {
            mesh.clock.advance(by: .seconds(3))
            await mesh.owner.tick()
        }
        #expect(await served.ends.isEmpty)

        // The host stops answering (archived, moved, deleted): the lane ends `sessionGone`.
        SettledWorktrees.shared.set(nil, for: member.id, on: mesh.ownerHost)
        for _ in 0..<3 {
            mesh.clock.advance(by: .seconds(3))
            await mesh.owner.tick()
        }
        await served.untilEnded()
        #expect(await served.ends == [.sessionGone])
    }

    @Test func aMirrorFollowsASettledGroupOnceSetsItDownAndAsksAgainOnlyWhenItChanges() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer {
            SettledWorktrees.shared.forget(mesh.ownerHost)
            mesh.cleanup()
        }
        _ = Self.publishSettled(mesh, "alpha")
        for _ in 0..<8 { await mesh.advance(1) }

        // Taken once: the tree is the owner's, the mirror was stopped and set down.
        let tree = mesh.path("mirror-base/.lanes/alpha-lead")
        #expect(LaneTestMesh.files(under: tree) == LaneTestMesh.files(under: mesh.path("alpha")))
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(await mesh.mirror.stats.mirrorsFollowed == 1)
        #expect(await mesh.mirror.stats.mirrorsSetDown == 1)
        let asked = await mesh.link.followsFrom(Self.mirrorID).filter { $0.subject == lane("alpha-lead") }
        #expect(asked.filter { !$0.stop }.count == 1)
        #expect(asked.last?.stop == true)
        #expect(await mesh.mirror.mirrorReport().followed.map(\.state) == [.setDown])

        // Nothing changed: not asked for again, however long it waits.
        for _ in 0..<10 { await mesh.advance(1) }
        #expect(await mesh.link.followsFrom(Self.mirrorID)
            .filter { $0.subject == lane("alpha-lead") && !$0.stop }.count == 1)

        // The chat's `updatedAt` moves (its owner changed it): one more follow brings the file in.
        try mesh.write("alpha", "late.txt", Data("late\n".utf8))
        _ = Self.publishSettled(mesh, "alpha", updated: 30)
        for _ in 0..<8 { await mesh.advance(1) }
        #expect(FileManager.default.contents(atPath: tree + "/late.txt") == Data("late\n".utf8))
        #expect(await mesh.link.followsFrom(Self.mirrorID)
            .filter { $0.subject == lane("alpha-lead") && !$0.stop }.count == 2)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(await mesh.mirror.mirrorReport().followed.map(\.state) == [.setDown])
    }

    @Test func anOwnerThatTurnsTheSettledGroupAwayIsNotAskedAgainUntilItChanges() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer {
            SettledWorktrees.shared.forget(mesh.ownerHost)
            mesh.cleanup()
        }
        // An owner that predates settled serving answers `sessionGone` to the follow.
        _ = Self.publishSettled(mesh, "alpha", answering: false)
        for _ in 0..<12 { await mesh.advance(1) }
        let first = await mesh.link.followsFrom(Self.mirrorID)
            .filter { $0.subject == lane("alpha-lead") && !$0.stop }.count
        #expect(first == 1)
        for _ in 0..<12 { await mesh.advance(1) }
        #expect(await mesh.link.followsFrom(Self.mirrorID)
            .filter { $0.subject == lane("alpha-lead") && !$0.stop }.count == first)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(await mesh.mirror.mirrorReport().followed.isEmpty)
    }

    @Test func noSettledOneShotsStartWhileMirrorsAreOffOrTheOwnerServesNone() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"], mirrors: false)
        defer {
            SettledWorktrees.shared.forget(mesh.ownerHost)
            mesh.cleanup()
        }
        _ = Self.publishSettled(mesh, "alpha")
        for _ in 0..<4 { await mesh.advance(1) }
        #expect(await mesh.link.followsFrom(Self.mirrorID).isEmpty)
        mesh.mirrorHost.setMirrors(true)
        mesh.knobs.advertise(Self.ownerID, false)
        for _ in 0..<4 { await mesh.advance(1) }
        #expect(await mesh.link.followsFrom(Self.mirrorID).isEmpty)
    }
}
