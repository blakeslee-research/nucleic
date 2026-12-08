import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// The D4-D6 pause (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, owner decision 2026-10-25): a replica
/// opened `.nonDestructive` still receives and stages the lane and still writes paths that do not
/// exist locally, but a delete, an overwrite, a reset omission, a digest-only replacement or a rename
/// of something already on its disk is parked as pending reconcile with the pre-image untouched.
/// A `.destructive` replica (the default, and what session lanes use) behaves as before.
@Suite("Lane replica, non-destructive follower", .serialized)
struct LaneReplicaNonDestructiveTests {
    typealias Stream = LaneOpStreamTests
    static let subject = LaneSubject.projectRoot(
        projectUUID: UUID(uuidString: "00000000-0000-0000-0000-0000000000d4")!, writerDeviceID: "owner")

    struct Rig {
        let repo: GitTestRepo
        var publisher: LanePublisher
        var replica: LaneReplica
        let tree: URL
        let state: URL
        let chunks: URL

        func local(_ path: String) -> String? {
            FileManager.default.contents(atPath: tree.appendingPathComponent(path).path)
                .map { String(decoding: $0, as: UTF8.self) }
        }

        func writeLocal(_ path: String, _ text: String) throws {
            let url = tree.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func request() -> LaneFollowRequest {
            LaneFollowRequest(
                subject: LaneReplicaNonDestructiveTests.subject, ownerGeneration: 1,
                cursor: replica.cursor)
        }

        @discardableResult
        mutating func pump(_ frames: [LaneFrame]) -> [LaneReceipt] {
            var queue = frames
            var receipts: [LaneReceipt] = []
            var guardrail = 0
            while !queue.isEmpty, guardrail < 1_000 {
                guardrail += 1
                let receipt = replica.receive(queue.removeFirst(), sealer: Stream.sealer)
                receipts.append(receipt)
                if let ack = receipt.ack { queue += publisher.receive(ack, from: "peer", now: Stream.at) }
                if receipt.reattach {
                    if receipt.resetRequired { replica.dropCursor() }
                    queue += publisher.attach(peer: "peer", request: request(), now: Stream.at)
                }
            }
            return receipts
        }

        @discardableResult
        mutating func attach() -> [LaneReceipt] {
            pump(publisher.attach(peer: "peer", request: request(), now: Stream.at))
        }

        @discardableResult
        mutating func publish() async -> [LaneReceipt] {
            pump(publisher.publish(await LaneCapturer.list(root: repo.root), now: Stream.at)["peer"] ?? [])
        }

        func reopen(policy: LaneFollowerPolicy) -> LaneReplica {
            LaneReplica(
                subject: LaneReplicaNonDestructiveTests.subject, treeRoot: tree, stateRoot: state,
                cache: LaneChunkCache(directory: chunks),
                options: LaneReplicaOptions(followerPolicy: policy))
        }
    }

    /// The owner's checkout (`ownerFiles`, besides the repo's README) and a follower tree that
    /// already holds `localFiles`. `seeded`: the follower read its tree the way a root lane does
    /// before its first reset; unseeded models a seed that dropped files (D4).
    static func rig(
        policy: LaneFollowerPolicy, ownerFiles: [String: String] = [:],
        localFiles: [String: String] = [:], seeded: Bool = true, maxFileBytes: UInt64 = 256 << 20
    ) async throws -> Rig {
        let repo = try await GitTestRepo()
        for (path, text) in ownerFiles { try repo.write(path, text) }
        let container = URL(fileURLWithPath: repo.container)
        let tree = container.appendingPathComponent("follower")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        for (path, text) in localFiles { try repo.write(path, text, in: tree.path) }
        var publisher = LanePublisher(
            subject: subject, writerDeviceID: "owner", ownerGeneration: 1, sealer: Stream.sealer,
            capturer: LaneCapturer(root: repo.root, key: Stream.key, maxFileBytes: maxFileBytes),
            log: LaneOpLog(epoch: 400))
        publisher.seed(await LaneCapturer.list(root: repo.root))
        let state = container.appendingPathComponent("state")
        let chunks = container.appendingPathComponent("chunks")
        let replica = LaneReplica(
            subject: subject, treeRoot: tree, stateRoot: state, cache: LaneChunkCache(directory: chunks),
            options: LaneReplicaOptions(followerPolicy: policy))
        if seeded {
            var capturer = LaneCapturer(root: tree.path, key: Stream.key)
            capturer.seed(await LaneCapturer.list(root: tree.path))
            replica.seed(capturer.entries)
        }
        return Rig(
            repo: repo, publisher: publisher, replica: replica, tree: tree, state: state, chunks: chunks)
    }

    // MARK: - Adds apply

    @Test func aPureAddAppliesAndNothingIsPending() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        let receipts = rig.attach()
        #expect(receipts.contains { $0.completedReset })
        #expect(rig.local("a.txt") == "one\n")
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        #expect(receipts.allSatisfy { $0.reconciles.isEmpty })

        try rig.repo.write("b/c.txt", "two\n")
        let later = await rig.publish()
        #expect(rig.local("b/c.txt") == "two\n")
        #expect(later.reduce(0) { $0 + $1.filesWritten } == 1)
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
    }

    // MARK: - Deletes and overwrites are parked

    @Test func aDeleteIsParkedWithThePreImageIntactAndTheCursorMovesOn() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["a.txt": "one\n", "keep.txt": "k\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try FileManager.default.removeItem(atPath: rig.repo.root + "/a.txt")
        let receipts = await rig.publish()

        #expect(rig.local("a.txt") == "one\n")
        let held = try #require(rig.replica.pendingReconciles.first)
        #expect(held.path == "a.txt" && held.operation == .delete && held.intendedDigest == nil)
        #expect(held.epoch == 400)
        #expect(receipts.flatMap(\.reconciles) == [held])
        #expect(receipts.reduce(0) { $0 + $1.filesWritten } == 0)
        // The op was consumed: the cursor is the owner's, so a resume does not replay it.
        #expect(rig.replica.cursor?.opSeq == rig.publisher.cursor.opSeq)
        // ... and the replica still knows the file it left alone.
        #expect(rig.replica.state.entries["a.txt"] != nil)
        #expect(rig.replica.pendingReconcileStatus.count == 1)
    }

    @Test func aResetOmissionIsParkedAndTheLocalFileSurvives() async throws {
        // The owner has no `local.txt`; the follower's seed read it, so a destructive reset
        // removes it.
        var rig = try await Self.rig(
            policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"],
            localFiles: ["local.txt": "mine\n", "deep/nested/work.txt": "work\n"])
        defer { rig.repo.cleanup() }
        let receipts = rig.attach()
        #expect(receipts.contains { $0.completedReset })
        #expect(rig.local("local.txt") == "mine\n")
        #expect(rig.local("deep/nested/work.txt") == "work\n")
        #expect(rig.local("a.txt") == "one\n")
        let held = rig.replica.pendingReconciles
        #expect(held.map(\.path) == ["deep/nested/work.txt", "local.txt"])
        #expect(held.allSatisfy { $0.operation == .resetOmission })
        #expect(receipts.flatMap(\.reconciles).count == 2)
        #expect(rig.replica.cursor == LaneCursor(epoch: 400, opSeq: 0))
        // The held pre-images are still what the replica believes is on disk.
        #expect(rig.replica.state.entries["local.txt"] != nil)
    }

    // MARK: - Later ops

    // MARK: - Persistence

    @Test func thePendingSetSurvivesAReplicaRestart() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        await rig.publish()
        let before = rig.replica.pendingReconciles
        #expect(before.count == 1)

        let reopened = rig.reopen(policy: .nonDestructive)
        #expect(reopened.pendingReconciles == before)
        #expect(reopened.cursor == rig.replica.cursor)
        #expect(reopened.pendingReconcileStatus.count == 1)
    }

    // MARK: - Destructive is unchanged

}

// MARK: - The unmodified-copy overwrite rule (owner decision 2026-10-25)

/// An overwrite of a local file is applied when the follower's copy is untouched (its digest is the
/// last one the lane put there) and the pre-image backup is in hand; a locally edited copy, or an
/// untouched one whose backup is unavailable, is parked and left as it is.
extension LaneReplicaNonDestructiveTests {
    /// `rig` with its replica opened over a backup root. `blocked`: a root that cannot be created
    /// (a regular file stands where its parent directory would be).
    static func backedRig(
        ownerFiles: [String: String], blocked: Bool = false
    ) async throws -> (rig: Rig, backup: URL) {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ownerFiles)
        let container = rig.tree.deletingLastPathComponent()
        var backup = container.appendingPathComponent("backup")
        if blocked {
            let blocker = container.appendingPathComponent("blocker")
            try Data("file".utf8).write(to: blocker)
            backup = blocker.appendingPathComponent("backup")
        }
        rig.replica = LaneReplica(
            subject: Self.subject, treeRoot: rig.tree, stateRoot: rig.state,
            cache: LaneChunkCache(directory: rig.chunks),
            options: LaneReplicaOptions(backupRoot: backup, followerPolicy: .nonDestructive))
        return (rig, backup)
    }

    /// Every backed-up copy of `name`, by content, whatever stamp directory holds it.
    static func backups(of name: String, in backup: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: backup.path) else { return [] }
        return (walker.allObjects as? [String] ?? []).filter { $0.hasSuffix("/" + name) }.sorted()
            .compactMap { FileManager.default.contents(atPath: backup.appendingPathComponent($0).path) }
            .map { String(decoding: $0, as: UTF8.self) }.sorted()
    }

    @Test func anUnmodifiedCopyIsOverwrittenAndItsPreImageIsBackedUp() async throws {
        var (rig, backup) = try await Self.backedRig(ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("a.txt") == "one\n")

        try rig.repo.write("a.txt", "two\n")
        let receipts = await rig.publish()
        #expect(rig.local("a.txt") == "two\n")
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        #expect(receipts.allSatisfy { $0.reconciles.isEmpty })
        #expect(receipts.reduce(0) { $0 + $1.filesWritten } == 1)
        #expect(receipts.flatMap(\.backedUp) == ["a.txt"])
        #expect(Self.backups(of: "a.txt", in: backup) == ["one\n"])
        #expect(rig.replica.cursor?.opSeq == rig.publisher.cursor.opSeq)
    }

    @Test func aLocallyEditedCopyIsParkedAsLocalEditWhateverItsSize() async throws {
        for edit in ["mine, edited\n", "uno\n"] {
            var (rig, backup) = try await Self.backedRig(ownerFiles: ["a.txt": "one\n"])
            defer { rig.repo.cleanup() }
            rig.attach()
            try rig.writeLocal("a.txt", edit)
            try rig.repo.write("a.txt", "two\n")
            let receipts = await rig.publish()

            #expect(rig.local("a.txt") == edit)
            let held = try #require(rig.replica.pendingReconciles.first)
            #expect(held.operation == .overwrite && held.cause == .localEdit)
            #expect(receipts.flatMap(\.reconciles) == [held])
            // A held path makes no backup: nothing was touched.
            #expect(Self.backups(of: "a.txt", in: backup).isEmpty)
            #expect(rig.replica.cursor?.opSeq == rig.publisher.cursor.opSeq)
        }
    }

}

/// A path the lane never wrote stays somebody's edit for every later op, not only at the reset that
/// found it: the replica remembers (`LaneReplicaState.unwrittenPaths`, persisted) that its
/// `entries` pre-image came off the disk, until the lane writes the path or the disk holds the
/// lane's newest version again.
extension LaneReplicaNonDestructiveTests {

    static func digest(_ text: String) -> String { HydrangeaLaneKey.digest(Data(text.utf8)) }

}
