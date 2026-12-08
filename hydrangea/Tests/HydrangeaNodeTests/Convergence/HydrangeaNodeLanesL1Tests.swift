import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// B5's last slice in the node: phase 4's implicit path locks gating a root lane, the root lane
/// moving phase 1's applied marker, and rolling checkpoints cut from the transcript's
/// `stepCompleted` events, all over the lane fake mesh on virtual time.
@Suite(.serialized) struct HydrangeaNodeLanesL1Tests {
    private typealias Mesh = LaneTestMesh

    // MARK: - Fakes

    /// A lock authority that answers per path: free, or held by someone else.
    actor FakeAuthority: ImplicitLockPort {
        private(set) var blocked: Set<String> = []
        private(set) var held: Set<String> = []
        private(set) var released: [String] = []
        private(set) var parkedPaths: Set<String> = []

        func block(_ paths: Set<String>) { blocked.formUnion(paths) }
        func unblock(_ paths: Set<String>) { blocked.subtract(paths) }
        func park(_ paths: Set<String>) { parkedPaths.formUnion(paths) }
        func unpark(_ paths: Set<String>) { parkedPaths.subtract(paths) }
        func holder(of path: String) async -> String? { blocked.contains(path) ? "Studio" : nil }

        func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome] {
            var result: [String: ImplicitLockOutcome] = [:]
            for path in paths {
                if blocked.contains(path) { result[path] = .denied } else {
                    held.insert(path)
                    result[path] = .granted
                }
            }
            return result
        }

        func release(paths: [String]) async {
            for path in paths {
                held.remove(path)
                released.append(path)
            }
        }
    }

    // MARK: - Rolling checkpoints

    // MARK: - Root lane marker

    // MARK: - Pending reconcile (D4-D6 pause)

    @Test func aRootLaneFollowerParksDeletesAndOverwritesAndReportsThemButStillTakesNewFiles() async throws {
        let mesh = try await Mesh.make(files: [
            "README.md": Data("# root\n".utf8), "keep.txt": Data("same\n".utf8),
        ])
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        mesh.ownerDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "origin", name: "P", projectUUID: namespace, rootPath: mesh.worktree)])
        let copy = (mesh.container as NSString).appendingPathComponent("copy")
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        let copyURL = URL(fileURLWithPath: copy)
        try Data("same\n".utf8).write(to: copyURL.appendingPathComponent("keep.txt"))
        try Data("mine\n".utf8).write(to: copyURL.appendingPathComponent("local.txt"))
        mesh.standbyDelegate.setCandidates([])
        mesh.standbyDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "copy", name: "P", projectUUID: UUID(), rootPath: copy,
            sourceNamespaces: [namespace], rootSourceDeviceID: Mesh.ownerID)])
        mesh.standbyDelegate.setFollowsRootLanes(true)

        // The default policy: the reset would remove local.txt, so it is parked and left alone.
        await mesh.advance(0)
        #expect(Mesh.files(under: copy)["local.txt"] == Data("mine\n".utf8))
        #expect(await mesh.standby.stats.localBackups == 0)
        var rows = await mesh.standby.rootLanePendingReconciles()
        #expect(rows.map(\.count) == [1] && rows.first?.writerDeviceID == Mesh.ownerID)
        #expect(rows.first?.deletes == 1 && rows.first?.overwrites == 0)

        // A new file still arrives; an upstream edit of an untouched local copy is applied, its
        // pre-image kept in the follower's backup.
        try mesh.write("added.txt", "from the source\n")
        try mesh.write("keep.txt", "changed upstream\n")
        await mesh.advance(2)
        #expect(Mesh.files(under: copy)["added.txt"] == Data("from the source\n".utf8))
        #expect(Mesh.files(under: copy)["keep.txt"] == Data("changed upstream\n".utf8))
        let backedUp = FileManager.default.enumerator(atPath: mesh.container)?.allObjects
            .compactMap { $0 as? String }
            .filter { $0.contains("/backup/") && $0.hasSuffix("/keep.txt") } ?? []
        #expect(backedUp.compactMap {
            FileManager.default.contents(atPath: (mesh.container as NSString).appendingPathComponent($0))
        } == [Data("same\n".utf8)])
        rows = await mesh.standby.rootLanePendingReconciles()
        #expect(rows.map(\.count) == [1] && rows.first?.overwrites == 0)

        // An upstream edit of a copy the follower changed itself is parked, the local copy kept.
        try Data("my edit\n".utf8).write(to: copyURL.appendingPathComponent("keep.txt"))
        try mesh.write("keep.txt", "changed again\n")
        await mesh.advance(2)
        #expect(Mesh.files(under: copy)["keep.txt"] == Data("my edit\n".utf8))
        rows = await mesh.standby.rootLanePendingReconciles()
        #expect(rows.map(\.count) == [2] && rows.first?.overwrites == 1)
        #expect(await mesh.standby.stats.reconcilesParked == 2)
    }

    // MARK: - Implicit locks on the root lane

    // MARK: - Parked edits: list, retry, discard

    /// A mesh whose owner's root lane is gated by `authority`, with a follower copy.
    private func lockedMesh(
        authority: FakeAuthority, files: [String: Data], committed: Bool
    ) async throws -> (mesh: Mesh, copy: String) {
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let locks = ImplicitPathLocks(
            port: authority, now: { clock.nodeClock.now() },
            park: { await authority.park($0) }, unpark: { await authority.unpark($0) })
        let mesh = try await Mesh.make(
            files: files, committed: committed, ownerImplicitLocks: { _ in locks }, clock: clock)
        let namespace = Mesh.projectUUID
        mesh.ownerDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "origin", name: "P", projectUUID: namespace, rootPath: mesh.worktree)])
        let copy = (mesh.container as NSString).appendingPathComponent("copy")
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        mesh.standbyDelegate.setCandidates([])
        mesh.standbyDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "copy", name: "P", projectUUID: UUID(), rootPath: copy,
            sourceNamespaces: [namespace], rootSourceDeviceID: Mesh.ownerID)])
        mesh.standbyDelegate.setFollowsRootLanes(true)
        await mesh.advance(0)
        return (mesh, copy)
    }

    @Test func discardingAParkedEditPutsTheCommittedLaneVersionBackAndNothingIsStreamed() async throws {
        let authority = FakeAuthority()
        let (mesh, copy) = try await lockedMesh(
            authority: authority, files: ["doc.txt": Data("base\n".utf8)], committed: true)
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        await authority.block(["doc.txt", "new.txt"])
        try mesh.write("doc.txt", "my local edit\n")
        try mesh.write("new.txt", "only mine\n")
        await mesh.advance(2)
        #expect(Set(try #require(await mesh.owner.parkedEditStates()[namespace]).map(\.path))
            == ["doc.txt", "new.txt"])

        #expect(await mesh.owner.discardParkedEdit(namespace, path: "doc.txt") == .discarded)
        #expect(await mesh.owner.discardParkedEdit(namespace, path: "new.txt") == .discarded)
        // Back to the lane's version; a file the lane never had is gone with the edit.
        #expect(Mesh.files(under: mesh.worktree)["doc.txt"] == Data("base\n".utf8))
        #expect(Mesh.files(under: mesh.worktree)["new.txt"] == nil)
        #expect(await mesh.owner.parkedEditStates()[namespace] == nil)
        #expect(await authority.parkedPaths.isEmpty)
        #expect(await mesh.owner.discardParkedEdit(namespace, path: "doc.txt") == .notParked)

        // The re-seat is not captured again: nothing streams, nothing is parked afresh.
        await mesh.advance(2)
        await mesh.advance(2)
        #expect(await mesh.owner.parkedEditStates()[namespace] == nil)
        #expect(Mesh.files(under: copy)["doc.txt"] == Data("base\n".utf8))
        #expect(Mesh.files(under: copy)["new.txt"] == nil)
        #expect(await mesh.owner.implicitLockStatus(namespace)?.parked.isEmpty == true)
    }

    // MARK: - The production port over the real engine

}
