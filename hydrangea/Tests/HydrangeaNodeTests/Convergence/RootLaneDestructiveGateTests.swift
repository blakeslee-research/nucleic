import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// The acceptance gate for turning destructive mode back on for root lanes (Canary 1021 incident,
/// findings D4-D6, D13-D15). A real owner node and a real root-lane follower node on the lane
/// test mesh, over real directories; every row runs with the follower `.destructive` (what the
/// owner wants back) and `.nonDestructive` (what ships now), and asserts what is on the
/// follower's DISK and in its pending-reconcile records, not only counters. The owner's faults
/// are real ones the node can reach (a corrupt git index, a sparse file over the size cap, a file
/// the process cannot read) and the follower's are a missing backup root and a tampered wire.
/// `LaneFileSystem` injection (EACCES/EMFILE/dataless at a chosen call) is covered below the node
/// (`LaneCapturerDegradedTests`, `LaneReplicaBackupTests`): the node builds both ends on the live
/// file system.
@Suite(.serialized) struct RootLaneDestructiveGateTests {
    typealias Mesh = LaneTestMesh
    static let subject = LaneSubject.projectRoot(
        projectUUID: Mesh.projectUUID, writerDeviceID: Mesh.ownerID)
    static let policies: [LaneFollowerPolicy] = [.destructive, .nonDestructive]

    // MARK: - Support

    /// An owner and its root-lane follower: the follower's checkout is `copy`.
    struct Gate {
        let mesh: Mesh
        let copy: String
        let policy: LaneFollowerPolicy

        static func make(
            policy: LaneFollowerPolicy, files: [String: Data], local: [String: Data] = [:],
            copy given: String? = nil,
            ownerImplicitLocks: (@Sendable (UUID) async -> ImplicitPathLocks?)? = nil
        ) async throws -> Gate {
            let mesh = try await Mesh.make(
                files: files, ownerImplicitLocks: ownerImplicitLocks,
                standbyFollowerPolicy: policy)
            let copy = given ?? (mesh.container as NSString).appendingPathComponent("copy")
            try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
            for (path, data) in local {
                let url = URL(fileURLWithPath: copy).appendingPathComponent(path)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            }
            mesh.ownerDelegate.setProjects([HydrangeaConvergenceProject(
                projectID: "origin", name: "P", projectUUID: Mesh.projectUUID,
                rootPath: mesh.worktree)])
            mesh.standbyDelegate.setCandidates([])
            mesh.standbyDelegate.setProjects([HydrangeaConvergenceProject(
                projectID: "copy", name: "P", projectUUID: UUID(), rootPath: copy,
                sourceNamespaces: [Mesh.projectUUID], rootSourceDeviceID: Mesh.ownerID)])
            mesh.standbyDelegate.setFollowsRootLanes(true)
            return Gate(mesh: mesh, copy: copy, policy: policy)
        }

        func cleanup() { mesh.cleanup() }

        var destructive: Bool { policy == .destructive }
        var index: String { (mesh.worktree as NSString).appendingPathComponent(".git/index") }

        func replica() async -> LaneReplica? { await mesh.standby.replica(RootLaneDestructiveGateTests.subject) }
        func pending() async -> [String: PendingReconcile] {
            await replica()?.state.pendingReconcile?.records ?? [:]
        }
        func copyFiles() -> [String: String] { RootLaneDestructiveGateTests.texts(Mesh.files(under: copy)) }
        func ownerFiles() -> [String: String] {
            RootLaneDestructiveGateTests.texts(Mesh.files(under: mesh.worktree))
        }
        func ownerCursor() async -> LaneCursor? {
            await mesh.owner.servedCursor(RootLaneDestructiveGateTests.subject)
        }
        func ownerTree() async -> String? {
            await mesh.owner.servedTreeID(RootLaneDestructiveGateTests.subject)
        }
        /// Every file the follower moved aside before it changed one, by content.
        func backups() async -> [String] {
            guard let root = await replica()?.options.backupRoot else { return [] }
            return Array(RootLaneDestructiveGateTests.texts(Mesh.files(under: root.path)).values)
        }
        /// The follower finished a reset and holds the owner's tip.
        func caughtUp() async -> Bool {
            guard let replica = await replica(), !replica.isResetting, let cursor = replica.cursor,
                let owner = await ownerCursor()
            else { return false }
            return cursor == owner
        }

        func advance(_ rounds: Int, seconds: Double = 2) async {
            for _ in 0..<rounds { await mesh.advance(seconds) }
        }

        @discardableResult
        func advance(
            until condition: () async -> Bool, rounds: Int = 40, seconds: Double = 5
        ) async -> Bool {
            for _ in 0..<rounds {
                if await condition() { return true }
                await mesh.advance(seconds)
            }
            return await condition()
        }

        func corruptIndex() throws {
            try Data("not a git index".utf8).write(to: URL(fileURLWithPath: index))
        }
        func repairIndex() { try? FileManager.default.removeItem(atPath: index) }
    }

    static func data(_ files: [String: String]) -> [String: Data] { files.mapValues { Data($0.utf8) } }
    static func texts(_ files: [String: Data]) -> [String: String] {
        files.mapValues { String(decoding: $0.prefix(256), as: UTF8.self) }
    }

    /// `lane.json` as a relaunch would find it.
    static func epochOnDisk(_ replica: LaneReplica) -> UInt64? {
        guard let data = try? Data(contentsOf: replica.stateRoot.appendingPathComponent("lane.json")),
            let state = try? JSONDecoder().decode(LaneReplicaState.self, from: data)
        else { return nil }
        return state.epoch
    }

    // MARK: - D4: a degraded owner listing

    @Test(arguments: policies)
    func aDegradedOwnerListingNeverDeletesOrOverwritesOnTheFollower(
        policy: LaneFollowerPolicy
    ) async throws {
        let gate = try await Gate.make(
            policy: policy, files: Self.data(["a.txt": "A\n", "b.txt": "B\n", "dir/c.txt": "C\n"]))
        defer { gate.cleanup() }
        await gate.mesh.advance(0)
        let converged = gate.copyFiles()
        #expect(converged == ["a.txt": "A\n", "b.txt": "B\n", "dir/c.txt": "C\n"])
        let replica = try #require(await gate.replica())
        #expect(replica.cursor != nil)
        #expect(replica.treeID == (await gate.ownerTree()))
        let cursor = await gate.ownerCursor()
        let tree = await gate.ownerTree()

        // The owner's git cannot read its index: every listing now fails inside a repository. The
        // user deletes a file, edits one and adds one meanwhile.
        try gate.corruptIndex()
        try gate.mesh.remove("b.txt")
        try gate.mesh.write("a.txt", "A, edited\n")
        try gate.mesh.write("new.txt", "N\n")
        await gate.advance(5)

        // Nothing was captured, so nothing streamed: no delete, no overwrite, no add.
        #expect(gate.copyFiles() == converged)
        #expect(await gate.ownerCursor() == cursor)
        #expect(await gate.ownerTree() == tree)
        #expect(await gate.pending().isEmpty)
        #expect(replica.state.blocked == nil)
        #expect(await gate.backups().isEmpty)

        // The index is readable again: the real changes stream.
        gate.repairIndex()
        await gate.advance(3)
        #expect(await gate.ownerCursor() != cursor)
        let after = gate.copyFiles()
        #expect(after["new.txt"] == "N\n")
        #expect(after["a.txt"] == "A, edited\n")
        if gate.destructive {
            // Copies the lane itself wrote are replaced and removed as the owner did (a backup is
            // made only of a version the lane did not put there).
            #expect(after == gate.ownerFiles())
            #expect(after["b.txt"] == nil)
            #expect(await gate.pending().isEmpty)
            #expect(replica.treeID == (await gate.ownerTree()))
        } else {
            // The overwrite of an untouched copy keeps its pre-image; the delete is held, not
            // applied: the file stays and the record names it.
            #expect(await gate.backups().contains("A\n"))
            #expect(after["b.txt"] == "B\n")
            let held = try #require(await gate.pending()["b.txt"])
            #expect(held.operation == .delete)
            #expect(await gate.pending().count == 1)
        }
    }

    // MARK: - D4/D6: an owner that restarts over a degraded listing

    // MARK: - D4/D6: a seed that dropped files

    // MARK: - D15: a reset whose parts fail verification

    /// Replaces each reset's listing with one part per path, dropping one or forging the tree
    /// ID, for as long as it is armed.
    final class ResetTamper: @unchecked Sendable {
        enum Mode: Sendable { case dropPart(String), forgeTreeID }
        let mode: Mode
        private let lock = NSLock()
        private var tamperedCount = 0
        private let sealer = LaneSealer(key: Mesh.key)
        init(_ mode: Mode) { self.mode = mode }
        var tampered: Int { lock.withLock { tamperedCount } }

        func apply(_ frame: LaneFrame) -> [LaneFrame] {
            guard frame.reset != nil, let sealed = frame.sealedOps,
                let whole = try? sealer.open(sealed, keyGeneration: frame.keyGeneration).snapshot
            else { return [frame] }
            lock.withLock { tamperedCount += 1 }
            let paths = whole.entries.keys.sorted()
            var treeID = whole.treeID
            if case .forgeTreeID = mode { treeID = "lane-tree:forged" }
            var parts = paths.enumerated().map { index, path in
                LaneSnapshotPart(
                    entries: [path: whole.entries[path]!], base: whole.base, part: index,
                    last: index == paths.count - 1, treeID: treeID)
            }
            if case .dropPart(let path) = mode, let drop = paths.firstIndex(of: path) {
                parts.remove(at: drop)
            }
            return parts.compactMap { part in
                (try? sealer.seal(LaneBatch(snapshot: part))).map {
                    LaneFrame(
                        subject: frame.subject, epoch: frame.epoch, frameSeq: frame.frameSeq,
                        ownerGeneration: frame.ownerGeneration, sealedOps: $0,
                        keyGeneration: frame.keyGeneration,
                        reset: part.part == 0 ? frame.reset : nil)
                }
            }
        }
    }

    /// The follower holds the owner's files plus `keep.txt`; the wire tampers with every reset.
    private func tamperedReset(_ policy: LaneFollowerPolicy, _ mode: ResetTamper.Mode) async throws {
        let owned = ["a.txt": "A\n", "b.txt": "B\n", "c.txt": "C\n"]
        let local = owned.merging(["keep.txt": "mine\n"]) { $1 }
        let gate = try await Gate.make(
            policy: policy, files: Self.data(owned), local: Self.data(local))
        defer { gate.cleanup() }
        let tamper = ResetTamper(mode)
        await gate.mesh.link.setFrameFilter { tamper.apply($0) }
        await gate.mesh.advance(0)
        await gate.advance(8, seconds: 5)

        // Refused, over and over: the checkout is exactly as it was, nothing was moved aside,
        // and the follower's persisted lane never advanced.
        let replica = try #require(await gate.replica())
        #expect(tamper.tampered >= 2)
        #expect(replica.resetsRejected >= 2)
        #expect(gate.copyFiles() == local)
        #expect(replica.cursor == nil && !replica.isResetting)
        #expect(Self.epochOnDisk(replica) == nil)
        #expect(replica.state.epoch == nil && replica.state.blocked == nil)
        #expect(await gate.pending().isEmpty)
        #expect(await gate.backups().isEmpty)

        // The wire heals: the re-requested reset is verified and applied.
        await gate.mesh.link.setFrameFilter(nil)
        let settled = await gate.advance(until: { await gate.caughtUp() })
        #expect(settled)
        #expect(Self.epochOnDisk(replica) != nil)
        if gate.destructive {
            #expect(gate.copyFiles() == owned)
            #expect(await gate.backups().contains("mine\n"))
            #expect(replica.treeID == (await gate.ownerTree()))
        } else {
            #expect(gate.copyFiles() == local)
            #expect(await gate.pending()["keep.txt"]?.operation == .resetOmission)
        }
        #expect(replica.resetsRejected >= 2)
    }

    @Test(arguments: policies)
    func aResetWithAForgedTreeIDChangesNothingAndLeavesTheEpochWhereItWas(
        policy: LaneFollowerPolicy
    ) async throws {
        try await tamperedReset(policy, .forgeTreeID)
    }

    // MARK: - D6: a failed backup

    @Test(arguments: policies)
    func aFailedBackupLeavesTheFollowersFileUntouched(policy: LaneFollowerPolicy) async throws {
        let gate = try await Gate.make(
            policy: policy, files: Self.data(["a.txt": "A v1\n", "other.txt": "O\n"]))
        defer { gate.cleanup() }
        await gate.mesh.advance(0)
        #expect(gate.copyFiles() == ["a.txt": "A v1\n", "other.txt": "O\n"])
        let replica = try #require(await gate.replica())
        let backupRoot = try #require(replica.options.backupRoot)

        // What the follower's a.txt holds when the owner overwrites it. A destructive follower
        // backs up only a version the lane did not put there, so its user edited the file; a
        // non-destructive one backs up an untouched copy it is about to overwrite.
        let held = gate.destructive ? "A v1, edited here\n" : "A v1\n"
        if gate.destructive {
            try Data(held.utf8).write(to: URL(fileURLWithPath: gate.copy).appendingPathComponent("a.txt"))
        }

        // The backup root is gone and something that is not a directory sits in its place.
        try? FileManager.default.removeItem(at: backupRoot)
        try Data("in the way".utf8).write(to: backupRoot)
        try gate.mesh.write("a.txt", "A v2\n")
        try gate.mesh.write("b.txt", "B\n")
        await gate.advance(4)

        // The overwrite did not happen: a.txt is exactly the follower's.
        #expect(gate.copyFiles()["a.txt"] == held)
        #expect(await gate.backups().isEmpty)
        if gate.destructive {
            // The lane is stopped at that op: blocked, cursor held, visible to an operator.
            let block = try #require(replica.state.blocked)
            #expect(block.path == "a.txt")
            #expect(!block.reset)
            let reported = await gate.mesh.standby.laneApplyBlocks()
            #expect(reported.contains { $0.path == "a.txt" })
            let owner = try #require(await gate.ownerCursor())
            #expect(try #require(replica.cursor).opSeq < owner.opSeq)
            #expect(await gate.pending().isEmpty)
        } else {
            // Parked: the lane's intent is on record with its structural cause.
            let record = try #require(await gate.pending()["a.txt"])
            #expect(record.operation == .overwrite)
            #expect(record.cause == .backupFailed)
            #expect(replica.state.blocked == nil)
            // An add next to it still applies.
            #expect(gate.copyFiles()["b.txt"] == "B\n")
        }

        // The backup root works again.
        try FileManager.default.removeItem(at: backupRoot)
        try FileManager.default.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        if gate.destructive {
            let unblocked = await gate.advance(until: { replica.state.blocked == nil }, rounds: 12)
            #expect(unblocked)
            let settled = await gate.advance(until: { await gate.caughtUp() })
            #expect(settled)
            #expect(gate.copyFiles() == gate.ownerFiles())
            #expect(await gate.backups().contains(held))
            #expect(replica.treeID == (await gate.ownerTree()))
        } else {
            // Nothing re-executes a parked op by itself; the next change to the path is judged
            // against the disk again and applies, with the pre-image kept.
            #expect(gate.copyFiles()["a.txt"] == held)
            try gate.mesh.write("a.txt", "A v3\n")
            await gate.advance(3)
            #expect(gate.copyFiles()["a.txt"] == "A v3\n")
            #expect(await gate.backups().contains("A v1\n"))
            #expect(await gate.pending()["a.txt"] == nil)
        }
    }

    // MARK: - D13: an oversized, digest-only file

    private static func sparse(_ path: String, size: UInt64) throws {
        if !FileManager.default.fileExists(atPath: path) {
            #expect(FileManager.default.createFile(atPath: path, contents: nil))
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: size)
        try handle.close()
    }

    // MARK: - D14: a parked edit across an owner kill, a new follower

    private final class LocksBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ImplicitPathLocks?
        var locks: ImplicitPathLocks? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private static func locks(
        authority: HydrangeaNodeLanesL1Tests.FakeAuthority, clock: HydrangeaDrillVirtualClock,
        worktree: String, parked: URL, aside: URL
    ) -> ImplicitPathLocks {
        ImplicitPathLocks(
            port: authority, now: { clock.nodeClock.now() },
            aside: { paths in
                var found: [String: ParkedAside] = [:]
                for path in paths {
                    do {
                        let record = try LaneBackup.preserve(
                            path: path, from: URL(fileURLWithPath: worktree), into: aside, opSeq: 0)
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
                return .present(digest: HydrangeaLaneKey.digest(data), executable: false, symlink: false)
            },
            store: ParkedEditStore(directory: parked))
    }

    @Test(arguments: policies)
    func aParkedEditSurvivesAnOwnerKillAndTheLanesVersionIsWhatANewFollowerGets(
        policy: LaneFollowerPolicy
    ) async throws {
        let shared = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("gate-parked-\(UUID().uuidString)")
        let parkedStore = URL(fileURLWithPath: shared).appendingPathComponent("parked")
        let asideRoot = URL(fileURLWithPath: shared).appendingPathComponent("aside")
        defer { try? FileManager.default.removeItem(atPath: shared) }
        let lane = "lane version\n"
        let edit = "edited while parked\n"
        let created = "created while parked\n"

        /// One life of the owner over the same convergence-side stores, gated by a new authority.
        func life(
            files: [String: String], copy: String, block: Set<String>
        ) async throws -> (gate: Gate, authority: HydrangeaNodeLanesL1Tests.FakeAuthority) {
            let authority = HydrangeaNodeLanesL1Tests.FakeAuthority()
            await authority.block(block)
            let box = LocksBox()
            let gate = try await Gate.make(
                policy: policy, files: Self.data(files), copy: copy,
                ownerImplicitLocks: { _ in box.locks })
            box.locks = Self.locks(
                authority: authority, clock: gate.mesh.clock, worktree: gate.mesh.worktree,
                parked: parkedStore, aside: asideRoot)
            return (gate, authority)
        }

        // First life: doc.txt is the lane's, then another holder takes it and the owner's user
        // edits it and creates made.txt. Both are parked. The first follower holds the lane's.
        let (first, _) = try await life(
            files: ["doc.txt": lane, "keep.txt": "kept\n"],
            copy: (shared as NSString).appendingPathComponent("copy-1"), block: ["doc.txt", "made.txt"])
        await first.mesh.advance(0)
        try first.mesh.write("doc.txt", edit)
        try first.mesh.write("made.txt", created)
        await first.advance(2)
        #expect(
            try #require(await first.mesh.owner.implicitLockStatus(Mesh.projectUUID)).parked
                == ["doc.txt", "made.txt"])
        #expect(first.copyFiles()["doc.txt"] == lane && first.copyFiles()["made.txt"] == nil)
        #expect(Set(ParkedEditStore(directory: parkedStore).load().records.map(\.path))
            == ["doc.txt", "made.txt"])
        first.cleanup()   // SIGKILL

        // Second life, and a follower that has never seen this lane (an empty checkout).
        let (second, authority) = try await life(
            files: ["doc.txt": edit, "keep.txt": "kept\n"],
            copy: (shared as NSString).appendingPathComponent("copy-2"), block: ["doc.txt", "made.txt"])
        defer { second.cleanup() }
        try second.mesh.write("made.txt", created)
        await second.mesh.advance(0)
        let settled = await second.advance(until: { await second.caughtUp() }, rounds: 12, seconds: 2)
        #expect(settled)

        // The new follower got the lane's version of doc.txt in its listing, never the edit's
        // bytes, and nothing of made.txt; its disk holds none of the edit.
        let replica = try #require(await second.replica())
        #expect(replica.state.entries["doc.txt"]?.digest == HydrangeaLaneKey.digest(Data(lane.utf8)))
        #expect(replica.state.entries["made.txt"] == nil)
        #expect(replica.state.entries["keep.txt"] != nil)
        #expect(replica.treeID == (await second.ownerTree()))
        func neverTheEdit() {
            let files = second.copyFiles()
            #expect(files["doc.txt"] == nil || files["doc.txt"] == lane)
            #expect(files["made.txt"] == nil)
            #expect(!files.values.contains(edit) && !files.values.contains(created))
        }
        neverTheEdit()
        // The owner's own files are as the user left them, and still parked.
        #expect(second.ownerFiles()["doc.txt"] == edit)
        #expect(
            try #require(await second.mesh.owner.implicitLockStatus(Mesh.projectUUID)).parked
                == ["doc.txt", "made.txt"])
        // Later captures find the edits again and keep withholding them.
        await second.advance(3)
        neverTheEdit()
        #expect(replica.state.entries["made.txt"] == nil)

        // The other holder lets go: the edits stream, and the record goes.
        await authority.unblock(["doc.txt", "made.txt"])
        #expect(await second.mesh.owner.retryParkedEdits(Mesh.projectUUID))
        await second.mesh.settle()
        await second.advance(2)
        #expect(second.copyFiles()["doc.txt"] == edit)
        #expect(second.copyFiles()["made.txt"] == created)
        #expect(await second.mesh.owner.parkedEditStates()[Mesh.projectUUID] == nil)
        #expect(ParkedEditStore(directory: parkedStore).load().records.isEmpty)
        #expect(second.copyFiles() == second.ownerFiles())
    }

    // MARK: - Real permissions

}

