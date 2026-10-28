import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// D14: an owner killed with an edit parked must not hand that edit to a follower when it comes
/// back. A new publisher seeds its shadow from the disk, parked edits included, so the parked set
/// is read back first (`parked.json`) and the seed keeps the lane's version of each.
@Suite(.serialized) struct HydrangeaNodeLanesParkedRestartTests {
    private typealias Mesh = LaneTestMesh
    private typealias Authority = HydrangeaNodeLanesL1Tests.FakeAuthority

    /// What the node holds between lives: the follower's copy, and the owner's convergence-side
    /// stores (the parked set and the aside copies), which a killed process leaves behind.
    private struct Shared {
        let root: String
        var copy: String { (root as NSString).appendingPathComponent("copy") }
        var parkedStore: URL { URL(fileURLWithPath: root).appendingPathComponent("parked") }
        var asideRoot: URL { URL(fileURLWithPath: root).appendingPathComponent("aside") }

        init() throws {
            root = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("parked-restart-\(UUID().uuidString)")
            try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        }

        func cleanup() { try? FileManager.default.removeItem(atPath: root) }
    }

    /// The owner's locks need the worktree's path, which the mesh makes after them.
    private final class LocksBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ImplicitPathLocks?
        var locks: ImplicitPathLocks? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private static func locks(
        authority: Authority, clock: HydrangeaDrillVirtualClock, worktree: String, shared: Shared
    ) -> ImplicitPathLocks {
        ImplicitPathLocks(
            port: authority, now: { clock.nodeClock.now() },
            aside: { paths in
                var found: [String: ParkedAside] = [:]
                for path in paths {
                    do {
                        let record = try LaneBackup.preserve(
                            path: path, from: URL(fileURLWithPath: worktree),
                            into: shared.asideRoot, opSeq: 0)
                        found[path] = ParkedAside(location: record.location, localDigest: record.digest)
                    } catch {
                        found[path] = ParkedAside(failure: "\(error)")
                    }
                }
                return found
            },
            localVersion: { path in
                let url = URL(fileURLWithPath: worktree).appendingPathComponent(path)
                guard let data = FileManager.default.contents(atPath: url.path) else { return .absent }
                return .present(
                    digest: HydrangeaLaneKey.digest(data), executable: false, symlink: false)
            },
            store: ParkedEditStore(directory: shared.parkedStore))
    }

    /// One life of the owner: a mesh whose worktree holds `files`, gated by `authority`, with
    /// the follower's copy at `shared.copy`.
    private func life(
        authority: Authority, files: [String: Data], shared: Shared
    ) async throws -> Mesh {
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let box = LocksBox()
        let mesh = try await Mesh.make(
            files: files, ownerImplicitLocks: { _ in box.locks }, clock: clock,
            standbyFollowerPolicy: .destructive)
        box.locks = Self.locks(
            authority: authority, clock: clock, worktree: mesh.worktree, shared: shared)
        let namespace = Mesh.projectUUID
        mesh.ownerDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "origin", name: "P", projectUUID: namespace, rootPath: mesh.worktree)])
        mesh.standbyDelegate.setCandidates([])
        mesh.standbyDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "copy", name: "P", projectUUID: UUID(), rootPath: shared.copy,
            sourceNamespaces: [namespace], rootSourceDeviceID: Mesh.ownerID)])
        mesh.standbyDelegate.setFollowsRootLanes(true)
        return mesh
    }

    private static let subject = LaneSubject.projectRoot(
        projectUUID: Mesh.projectUUID, writerDeviceID: Mesh.ownerID)

    private static func bytes(_ text: String) -> Data { Data(text.utf8) }

    @Test func aParkedEditDoesNotReachAFollowerWhenTheOwnerComesBackFromAKill() async throws {
        let shared = try Shared()
        defer { shared.cleanup() }
        let namespace = Mesh.projectUUID
        let laneVersion = Self.bytes("lane version\n")

        // First life: doc.txt is the lane's; someone else then takes its lock, and the owner's user
        // edits it and creates made.txt. Both are parked.
        let authority = Authority()
        await authority.block(["doc.txt", "made.txt"])
        let first = try await life(
            authority: authority,
            files: ["doc.txt": laneVersion, "keep.txt": Self.bytes("kept\n")], shared: shared)
        await first.advance(0)
        #expect(Mesh.files(under: shared.copy)["doc.txt"] == laneVersion)
        try first.write("doc.txt", "edited while parked\n")
        try first.write("made.txt", "created while parked\n")
        await first.advance(2)
        #expect(
            try #require(await first.owner.implicitLockStatus(namespace)).parked
                == ["doc.txt", "made.txt"])
        #expect(Mesh.files(under: shared.copy)["doc.txt"] == laneVersion)
        #expect(Mesh.files(under: shared.copy)["made.txt"] == nil)
        let store = ParkedEditStore(directory: shared.parkedStore)
        #expect(Set(store.load().records.map(\.path)) == ["doc.txt", "made.txt"])
        // SIGKILL: no release, no teardown, nothing more is asked of the first owner. The follower's
        // copy and the owner's stores stay; the worktree is as the user left it.
        first.cleanup()

        // Second life: a new process over the same disk. The edits are still there and still
        // not the lane's; the other holder still has the locks.
        let again = Authority()
        await again.block(["doc.txt", "made.txt"])
        let second = try await life(
            authority: again,
            files: ["doc.txt": Self.bytes("edited while parked\n"), "keep.txt": Self.bytes("kept\n")],
            shared: shared)
        defer { second.cleanup() }
        try second.write("made.txt", "created while parked\n")
        await second.advance(0)

        // The first reset carries the lane's version of doc.txt, not the edit, and has no made.txt.
        let replica = try #require(await second.standby.replica(Self.subject))
        #expect(replica.cursor != nil)
        #expect(replica.state.entries["doc.txt"]?.digest == HydrangeaLaneKey.digest(laneVersion))
        #expect(replica.state.entries["made.txt"] == nil)
        #expect(replica.state.entries["keep.txt"] != nil)
        #expect(await second.owner.servedTreeID(Self.subject) == replica.treeID)
        // The follower's copy was not touched.
        #expect(Mesh.files(under: shared.copy)["doc.txt"] == laneVersion)
        #expect(Mesh.files(under: shared.copy)["made.txt"] == nil)
        // The owner's own files are exactly as the user left them.
        #expect(Mesh.files(under: second.worktree)["doc.txt"] == Self.bytes("edited while parked\n"))
        #expect(
            try #require(await second.owner.implicitLockStatus(namespace)).parked
                == ["doc.txt", "made.txt"])

        // A capture finds the edits again and still withholds them.
        await second.advance(2)
        await second.advance(2)
        #expect(Mesh.files(under: shared.copy)["doc.txt"] == laneVersion)
        #expect(Mesh.files(under: shared.copy)["made.txt"] == nil)
        #expect(await second.standby.replica(Self.subject)?.state.entries["made.txt"] == nil)

        // The other holder lets go: the edits stream, and the record goes.
        await again.unblock(["doc.txt", "made.txt"])
        #expect(await second.owner.retryParkedEdits(namespace))
        await second.settle()
        await second.advance(1)
        #expect(Mesh.files(under: shared.copy)["doc.txt"] == Self.bytes("edited while parked\n"))
        #expect(Mesh.files(under: shared.copy)["made.txt"] == Self.bytes("created while parked\n"))
        #expect(await second.owner.parkedEditStates()[namespace] == nil)
        #expect(store.load().records.isEmpty)
        #expect(Mesh.files(under: shared.copy) == Mesh.files(under: second.worktree))
        #expect(
            await second.standby.replica(Self.subject)?.treeID
                == (await second.owner.servedTreeID(Self.subject)))
    }

    @Test func anEditTheUserRevertedWhileTheOwnerWasDownIsNotParkedAfterTheRestart() async throws {
        let shared = try Shared()
        defer { shared.cleanup() }
        let namespace = Mesh.projectUUID
        let laneVersion = Self.bytes("lane version\n")

        let authority = Authority()
        await authority.block(["doc.txt"])
        let first = try await life(authority: authority, files: ["doc.txt": laneVersion], shared: shared)
        await first.advance(0)
        try first.write("doc.txt", "edited while parked\n")
        await first.advance(2)
        #expect(try #require(await first.owner.implicitLockStatus(namespace)).parked == ["doc.txt"])
        first.cleanup()

        // The user put the lane's version back (a `git checkout`) before the owner came back.
        let again = Authority()
        await again.block(["doc.txt"])
        let second = try await life(authority: again, files: ["doc.txt": laneVersion], shared: shared)
        defer { second.cleanup() }
        await second.advance(0)
        #expect(await second.owner.parkedEditStates()[namespace] == nil)
        #expect(
            await second.standby.replica(Self.subject)?.state.entries["doc.txt"]?.digest
                == HydrangeaLaneKey.digest(laneVersion))
        #expect(Mesh.files(under: shared.copy)["doc.txt"] == laneVersion)
        #expect(ParkedEditStore(directory: shared.parkedStore).load().records.isEmpty)

        // A later edit is an ordinary new one: parked afresh against the other holder.
        try second.write("doc.txt", "edited again\n")
        await second.advance(2)
        #expect(try #require(await second.owner.implicitLockStatus(namespace)).parked == ["doc.txt"])
        #expect(Mesh.files(under: shared.copy)["doc.txt"] == laneVersion)
    }
}
