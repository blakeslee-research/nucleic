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

    @Test(arguments: policies)
    func anOwnerRestartedOverADegradedListingServesNothingAndTheFollowerKeepsEveryFile(
        policy: LaneFollowerPolicy
    ) async throws {
        let shared = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("gate-restart-\(UUID().uuidString)")
        let copy = (shared as NSString).appendingPathComponent("copy")
        defer { try? FileManager.default.removeItem(atPath: shared) }

        // First life: the follower holds a, b and c.
        let first = try await Gate.make(
            policy: policy, files: Self.data(["a.txt": "A\n", "b.txt": "B\n", "c.txt": "C\n"]),
            copy: copy)
        await first.mesh.advance(0)
        let held = ["a.txt": "A\n", "b.txt": "B\n", "c.txt": "C\n"]
        #expect(first.copyFiles() == held)
        // SIGKILL: no teardown. The follower's checkout stays; the owner's worktree is rebuilt
        // below as the user left it (c deleted while the owner was down).
        first.cleanup()

        // Second life: a new process whose first listing is degraded.
        let second = try await Gate.make(
            policy: policy, files: Self.data(["a.txt": "A\n", "b.txt": "B\n"]), copy: copy)
        defer { second.cleanup() }
        try second.corruptIndex()
        await second.mesh.advance(0)
        await second.advance(8, seconds: 5)

        // The seed was refused: nothing is served, nothing reached the follower, and the follower
        // changed not one byte of its checkout.
        #expect(await second.mesh.owner.servedSubjects.isEmpty)
        #expect(second.copyFiles() == held)
        let replica = await second.replica()
        #expect(replica?.cursor == nil)
        #expect(await second.pending().isEmpty)
        #expect(replica?.state.blocked == nil)
        #expect(await second.backups().isEmpty)

        // Readable again: the owner seeds, and only what it truly lacks is the follower's to drop.
        second.repairIndex()
        let settled = await second.advance(until: { await second.caughtUp() })
        #expect(settled)
        let after = second.copyFiles()
        #expect(after["a.txt"] == "A\n" && after["b.txt"] == "B\n")
        let landed = try #require(await second.replica())
        if second.destructive {
            // c was really removed: the reset applied it, with its pre-image kept.
            #expect(after["c.txt"] == nil)
            #expect(await second.backups().contains("C\n"))
            #expect(await second.pending().isEmpty)
            #expect(landed.treeID == (await second.ownerTree()))
        } else {
            #expect(after["c.txt"] == "C\n")
            let held = try #require(await second.pending()["c.txt"])
            #expect(held.operation == .resetOmission)
            #expect(await second.pending().count == 1)
        }
    }

    // MARK: - D4/D6: a seed that dropped files

    @Test(arguments: policies)
    func aSeedThatDroppedFilesCannotMakeAFollowersDeleteLookSafe(
        policy: LaneFollowerPolicy
    ) async throws {
        // The follower already holds the owner's files and two of its own; its own seed read none
        // of them (an empty replica state, as after a lost lane.json), so a reset that omits
        // them has nothing in its baseline to say they were there.
        let owned = ["a.txt": "A\n", "b.txt": "B\n"]
        let mine = ["keep.txt": "mine\n", "deep/er/keep2.txt": "mine too\n"]
        let gate = try await Gate.make(
            policy: policy, files: Self.data(owned), local: Self.data(owned.merging(mine) { $1 }))
        defer { gate.cleanup() }
        await gate.mesh.advance(0)
        let settled = await gate.advance(until: { await gate.caughtUp() })
        #expect(settled)
        let after = gate.copyFiles()
        if gate.destructive {
            // The reset deletes only what the owner lacks, each with a verified backup.
            #expect(after == owned)
            let backups = await gate.backups()
            #expect(backups.contains("mine\n") && backups.contains("mine too\n"))
        } else {
            // Nothing the owner never mentioned is touched; each omission is on record.
            #expect(after == owned.merging(mine) { $1 })
            let pending = await gate.pending()
            #expect(Set(pending.keys) == ["keep.txt", "deep/er/keep2.txt"])
            #expect(pending.values.allSatisfy { $0.operation == .resetOmission })
            #expect(await gate.backups().isEmpty)
        }
    }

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
    func aResetMissingAPartDeletesNothingAndIsRequestedAgain(policy: LaneFollowerPolicy) async throws {
        try await tamperedReset(policy, .dropPart("b.txt"))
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

    @Test func aLocalEditParkedAtTheFirstResetStaysParkedWhenTheOwnerEditsThePathLater() async throws {
        let gate = try await Gate.make(
            policy: .nonDestructive, files: Self.data(["doc.txt": "lane v1\n"]),
            local: Self.data(["doc.txt": "my edit\n"]))
        defer { gate.cleanup() }
        await gate.mesh.advance(0)
        let settled = await gate.advance(until: { await gate.caughtUp() }, rounds: 12, seconds: 2)
        #expect(settled)
        #expect(gate.copyFiles()["doc.txt"] == "my edit\n")
        #expect(await gate.pending()["doc.txt"]?.cause == .localEdit)

        // The owner edits the same path again. The follower's file was never the lane's, so it
        // is still somebody's edit: held, not overwritten.
        try gate.mesh.write("doc.txt", "lane v2\n")
        await gate.advance(3)
        // Whatever happens, the follower's version is recoverable: on disk or in a backup.
        let backups = await gate.backups()
        #expect(gate.copyFiles()["doc.txt"] == "my edit\n" || backups.contains("my edit\n"))
        #expect(gate.copyFiles()["doc.txt"] == "my edit\n")
        let record = await gate.pending()["doc.txt"]
        #expect(record?.cause == .localEdit)
        #expect(record?.intendedDigest == HydrangeaLaneKey.digest(Data("lane v2\n".utf8)))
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

    @Test(arguments: policies)
    func anOversizedDigestOnlyFileDoesNotRemoveTheFollowersCopy(policy: LaneFollowerPolicy) async throws {
        let gate = try await Gate.make(
            policy: policy, files: Self.data(["small.txt": "ok\n"]),
            local: Self.data(["big.bin": "mine, kept\n"]))
        defer { gate.cleanup() }
        // Just over the size cap, with no bytes on disk (a hole).
        let big = (gate.mesh.worktree as NSString).appendingPathComponent("big.bin")
        try Self.sparse(big, size: LaneCapturer.defaultMaxFileBytes + 1)
        await gate.mesh.advance(0)
        let settled = await gate.advance(until: { await gate.caughtUp() }, rounds: 12, seconds: 2)
        #expect(settled)

        let replica = try #require(await gate.replica())
        var copy = gate.copyFiles()
        #expect(copy["big.bin"] == "mine, kept\n")
        #expect(copy["small.txt"] == "ok\n")
        #expect(replica.state.partialPaths == ["big.bin"])
        #expect(replica.state.partialReasons == ["big.bin": "oversized"])
        #expect(await gate.backups().isEmpty)
        if gate.destructive {
            #expect(replica.state.entries["big.bin"]?.chunks == nil)
            #expect(await gate.pending().isEmpty)
            #expect(replica.treeID == (await gate.ownerTree()))
        } else {
            #expect(await gate.pending()["big.bin"]?.operation == .digestOnly)
        }

        // The owner changes it again (a new digest, still digest-only): the bytes still stay.
        try Self.sparse(big, size: LaneCapturer.defaultMaxFileBytes + 2)
        await gate.advance(3)
        copy = gate.copyFiles()
        #expect(copy["big.bin"] == "mine, kept\n")
        #expect(replica.state.partialPaths == ["big.bin"])
        #expect(await gate.backups().isEmpty)
        if gate.destructive { #expect(replica.treeID == (await gate.ownerTree())) }

        // Removed on the owner, it is an ordinary delete: it is the follower's own copy that
        // decides (applied with a backup when destructive, held otherwise).
        try gate.mesh.remove("big.bin")
        await gate.advance(3)
        if gate.destructive {
            #expect(gate.copyFiles()["big.bin"] == nil)
            #expect(await gate.backups().contains("mine, kept\n"))
        } else {
            #expect(gate.copyFiles()["big.bin"] == "mine, kept\n")
            #expect(await gate.pending()["big.bin"] != nil)
        }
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

    /// A file or a directory the owner's process cannot read: a real EACCES. Skipped as root,
    /// which ignores permission bits.
    @Test(arguments: policies)
    func aFileOrDirectoryTheOwnerCannotReadDeletesNothingOnTheFollower(
        policy: LaneFollowerPolicy
    ) async throws {
        guard getuid() != 0 else { return }
        let gate = try await Gate.make(
            policy: policy,
            files: Self.data(["a.txt": "A\n", "secret.txt": "S\n", "dir/c.txt": "C\n"]))
        let secret = (gate.mesh.worktree as NSString).appendingPathComponent("secret.txt")
        let dir = (gate.mesh.worktree as NSString).appendingPathComponent("dir")
        func mode(_ path: String, _ value: Int) {
            try? FileManager.default.setAttributes([.posixPermissions: value], ofItemAtPath: path)
        }
        defer {
            mode(dir, 0o755)
            mode(secret, 0o644)
            gate.cleanup()
        }
        await gate.mesh.advance(0)
        let converged = gate.copyFiles()
        #expect(converged == ["a.txt": "A\n", "secret.txt": "S\n", "dir/c.txt": "C\n"])

        // A file that cannot be read keeps its entry: nothing is deleted or rewritten for it,
        // and the paths that can be read stream.
        mode(secret, 0)
        try gate.mesh.write("a.txt", "A, edited\n")
        await gate.advance(3)
        #expect(gate.copyFiles()["secret.txt"] == "S\n")
        #expect(gate.copyFiles()["a.txt"] == "A, edited\n")

        // A directory that cannot be listed degrades the listing: the follower loses nothing.
        mode(secret, 0o644)
        mode(dir, 0)
        try gate.mesh.write("a.txt", "A, edited twice\n")
        await gate.advance(4)
        #expect(gate.copyFiles()["dir/c.txt"] == "C\n")
        #expect(gate.copyFiles()["secret.txt"] == "S\n")
        #expect(await gate.backups().allSatisfy { $0 != "C\n" && $0 != "S\n" })

        // Readable again: it converges, and no deletes ever went out.
        mode(dir, 0o755)
        await gate.advance(4)
        #expect(gate.copyFiles()["a.txt"] == "A, edited twice\n")
        #expect(gate.copyFiles()["dir/c.txt"] == "C\n" && gate.copyFiles()["secret.txt"] == "S\n")
        #expect(await gate.pending().isEmpty)
    }
}

/// A 1021-style run, apart from the rest so its load stays its own: many captures against a
/// follower whose link drains slowly, on a private small outbound budget. The owner stays within
/// the budget, a fast sibling is not held back, the slow follower is reset explicitly rather than
/// given a hole, and every follower ends on the owner's tip with its own files accounted for.
@Suite(.serialized) struct RootLaneDestructiveGate1021Tests {
    typealias Owner = HydrangeaNodeLanesOutboxTests.Owner
    static let subject = HydrangeaNodeLanesOutboxTests.subject
    static let MiB = HydrangeaNodeLanesOutboxTests.MiB

    /// A root-lane follower on a real checkout that already holds files of its own, at the end
    /// of a link that holds whatever it was handed until `drain` writes it (each frame is
    /// charged to its peer's account as in flight while queued).
    actor Follower {
        let peer: String
        let owner: HydrangeaNodeLanes
        let account: OutboundByteAccount
        let replica: LaneReplica
        private let sealer = LaneSealer(key: LaneTestMesh.key)
        private var link: [(frame: LaneFrame, size: Int)] = []
        private var credit = 0
        private(set) var resets = 0
        private(set) var violations: [String] = []
        private var lastCursor: LaneCursor?

        static func make(
            peer: String, owner: Owner, policy: LaneFollowerPolicy, local: [String: Data]
        ) async throws -> Follower {
            let root = URL(fileURLWithPath: owner.container).appendingPathComponent("follower-\(peer)")
            let tree = root.appendingPathComponent("tree")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
            for (path, data) in local { try data.write(to: tree.appendingPathComponent(path)) }
            let replica = LaneReplica(
                subject: subject, treeRoot: tree, stateRoot: root.appendingPathComponent("state"),
                cache: LaneChunkCache(directory: root.appendingPathComponent("chunks")),
                options: LaneReplicaOptions(
                    backupRoot: root.appendingPathComponent("state/backup"), followerPolicy: policy))
            var capturer = LaneCapturer(root: tree.path, key: LaneTestMesh.key)
            if case .seeded = capturer.seed(await LaneCapturer.list(root: tree.path)) {
                replica.seed(capturer.entries)
            }
            return Follower(peer: peer, owner: owner, replica: replica)
        }

        private init(peer: String, owner: Owner, replica: LaneReplica) {
            self.peer = peer
            self.owner = owner.lanes
            account = owner.budget.account(peer: peer)
            self.replica = replica
        }

        func accept(_ frame: LaneFrame) -> Bool {
            let size = (frame.sealedOps?.count ?? 0) + (frame.traceTail?.count ?? 0) + 1024
            account.addInFlight(size)
            link.append((frame, size))
            return true
        }

        func attach() async {
            await owner.serve(
                LaneFollowRequest(subject: subject, cursor: replica.cursor),
                from: SyncLanePeer(deviceID: peer, grantedScope: .control),
                sink: { [weak self] frame in await self?.accept(frame) ?? false })
        }

        func drain(bytes: Int) async {
            credit = bytes == .max ? .max : credit + bytes
            while let next = link.first, next.size <= credit {
                link.removeFirst()
                if credit != .max { credit -= next.size }
                account.removeInFlight(next.size)
                await apply(next.frame)
            }
        }

        private func apply(_ frame: LaneFrame) async {
            if frame.reset != nil { resets += 1 }
            let receipt = replica.receive(frame, sealer: sealer)
            if let cursor = replica.cursor, let last = lastCursor, cursor.epoch == last.epoch,
                cursor.opSeq < last.opSeq
            {
                violations.append("applied op \(cursor.opSeq) after \(last.opSeq)")
            }
            if let cursor = replica.cursor { lastCursor = cursor }
            if let ack = receipt.ack {
                await owner.receiveAck(ack, from: SyncLanePeer(deviceID: peer, grantedScope: .control))
            }
            if receipt.reattach {
                if receipt.resetRequired { replica.dropCursor() }
                await attach()
            }
        }

        /// On the owner's tip, with no reset half applied.
        func caughtUp() async -> Bool {
            guard !replica.isResetting, let cursor = replica.cursor,
                let tip = await owner.servedCursor(subject)
            else { return false }
            return cursor == tip
        }

        func disk() -> [String: Data] { LaneTestMesh.files(under: replica.treeRoot.path) }
    }

    static func settle() async { await HydrangeaNodeLanesOutboxTests.settle() }

    static func converge(_ owner: Owner, _ followers: [Follower], rounds: Int = 400) async -> Bool {
        for _ in 0..<rounds {
            for follower in followers { await follower.drain(bytes: .max) }
            await settle()
            var all = true
            for follower in followers where !(await follower.caughtUp()) { all = false }
            if all { return true }
            owner.clock.advance(by: .seconds(1))
            await owner.lanes.tick()
        }
        return false
    }

    @Test(arguments: [LaneFollowerPolicy.destructive, .nonDestructive])
    func aThousandAndTwentyOneStyleRunStaysUnderBudgetAndEveryFollowerConverges(
        policy: LaneFollowerPolicy
    ) async throws {
        let budget = OutboundByteBudget(
            processLimit: 32 * Self.MiB, peerLimit: 12 * Self.MiB,
            processHeadroom: 9 * Self.MiB, peerHeadroom: 5 * Self.MiB)
        let owner = try await Owner.make(budget: budget, ringBytes: Self.MiB)
        defer { owner.cleanup() }
        // Each follower's own checkout: a README that differs from the owner's, and a file the
        // owner never had. A destructive follower may replace/remove them (with a backup); a
        // non-destructive one must not.
        let local = ["README.md": Data("# my readme\n".utf8), "mine.txt": Data("mine\n".utf8)]
        let fast = try await Follower.make(peer: "fast-mac", owner: owner, policy: policy, local: local)
        let slow = try await Follower.make(peer: "slow-mac", owner: owner, policy: policy, local: local)
        await fast.attach()
        await slow.attach()

        var removed: [String] = []
        for round in 0..<30 {
            try owner.write(
                "capture-\(round).bin", HydrangeaNodeLanesOutboxTests.blob(round, bytes: 512 * 1024))
            if round % 4 == 3 {
                let gone = "capture-\(round - 2).bin"
                try FileManager.default.removeItem(
                    atPath: (owner.worktree as NSString).appendingPathComponent(gone))
                removed.append(gone)
            }
            if round == 10 { try owner.write("README.md", Data("# outbox, edited\n".utf8)) }
            await owner.scan()
            await fast.drain(bytes: .max)
            await slow.drain(bytes: 64 * 1024)
            await Self.settle()
            await fast.drain(bytes: .max)
            let snapshot = budget.snapshot()
            #expect(snapshot.processCharged <= budget.processLimit)
            for peer in snapshot.peers { #expect(peer.charged <= budget.peerLimit) }
        }

        // The slow link did not stall its sibling: the fast follower is on the tip while the
        // slow one is still behind it (its explicit reset not yet written).
        #expect(await fast.caughtUp())
        #expect(!(await slow.caughtUp()))

        let converged = await Self.converge(owner, [fast, slow])
        #expect(converged)
        let snapshot = budget.snapshot()
        #expect(snapshot.processPeakCharged <= budget.processLimit)
        for peer in snapshot.peers { #expect(peer.peakCharged <= budget.peerLimit, "\(peer.peer ?? "?")") }
        #expect(snapshot.forcedGrowths == 0)
        #expect(await fast.violations.isEmpty)
        #expect(await slow.violations.isEmpty)
        #expect(await fast.resets == 1)
        #expect(await slow.resets >= 2)
        let stats = try #require(await owner.lanes.servedStats(Self.subject))
        #expect(stats.budgetResets >= 1)

        // Nothing in flight, nothing reserved.
        await Self.settle()
        #expect(await fast.account.charged == 0)
        #expect(await slow.account.charged == 0)

        // Each follower's DISK.
        let ownerDisk = LaneTestMesh.files(under: owner.worktree)
        for follower in [fast, slow] {
            let disk = await follower.disk()
            let replica = follower.replica
            let pending = replica.state.pendingReconcile?.records ?? [:]
            let backups = (replica.options.backupRoot.map { LaneTestMesh.files(under: $0.path) } ?? [:])
                .values.map { String(decoding: $0, as: UTF8.self) }
            // Every capture the owner still has is on the follower, byte for byte.
            for (path, data) in ownerDisk where path.hasPrefix("capture-") {
                #expect(disk[path] == data, "\(follower.peer) \(path)")
            }
            if policy == .destructive {
                // Exactly the owner's tree; what was replaced or removed is in a backup.
                #expect(disk == ownerDisk, "\(follower.peer)")
                #expect(replica.treeID == (await owner.lanes.servedTreeID(Self.subject)))
                #expect(pending.isEmpty)
                #expect(backups.contains("# my readme\n") && backups.contains("mine\n"))
            } else {
                // Nothing of the follower's own was replaced or removed; every file the lane
                // deleted is still on disk and on record.
                #expect(disk["mine.txt"] == Data("mine\n".utf8), "\(follower.peer)")
                #expect(pending["mine.txt"]?.operation == .resetOmission)
                // The follower's own README is never lost: it is on disk, or (if a later owner
                // edit replaced it) in a backup. See the focused test for the stricter rule.
                #expect(
                    disk["README.md"] == Data("# my readme\n".utf8)
                        || backups.contains("# my readme\n"), "\(follower.peer)")
                for gone in removed {
                    // The fast follower wrote every one of them before the owner removed it.
                    if follower.peer == "fast-mac" { #expect(disk[gone] != nil, "\(gone)") }
                    if disk[gone] != nil { #expect(pending[gone] != nil, "\(follower.peer) \(gone)") }
                }
                #expect(!disk.isEmpty && pending.count >= 2)
            }
        }
    }
}
