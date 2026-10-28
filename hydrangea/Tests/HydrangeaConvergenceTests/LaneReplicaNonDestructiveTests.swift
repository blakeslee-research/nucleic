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

        func removeLocal(_ path: String) throws {
            try FileManager.default.removeItem(at: tree.appendingPathComponent(path))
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

    @Test func anAddNextToHeldPathsStillApplies() async throws {
        var rig = try await Self.rig(
            policy: .nonDestructive, ownerFiles: ["a.txt": "owner\n"], localFiles: ["a.txt": "mine\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("a.txt") == "mine\n")
        try rig.repo.write("fresh.txt", "new\n")
        await rig.publish()
        #expect(rig.local("fresh.txt") == "new\n")
        #expect(rig.replica.pendingReconciles.map(\.path) == ["a.txt"])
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

    @Test func anOverwriteIsParkedWithThePreImageIntact() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        let receipts = await rig.publish()
        #expect(rig.local("a.txt") == "one\n")
        let held = try #require(rig.replica.pendingReconciles.first)
        #expect(held.operation == .overwrite && held.intendedDigest != nil)
        #expect(receipts.flatMap(\.reconciles).count == 1)
        #expect(rig.replica.cursor?.opSeq == rig.publisher.cursor.opSeq)
        // The owner changing it again replaces the record, it does not add one.
        try rig.repo.write("a.txt", "three\n")
        await rig.publish()
        #expect(rig.replica.pendingReconcileStatus.count == 1)
        #expect(rig.local("a.txt") == "one\n")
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

    @Test func aResetOverwriteOfALocalFileIsParkedAndAnEqualOneIsNot() async throws {
        var rig = try await Self.rig(
            policy: .nonDestructive, ownerFiles: ["a.txt": "owner\n", "same.txt": "same\n"],
            localFiles: ["a.txt": "mine\n", "same.txt": "same\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("a.txt") == "mine\n")
        #expect(rig.replica.pendingReconciles.map(\.path) == ["a.txt"])
        #expect(rig.replica.pendingReconciles.first?.operation == .overwrite)
    }

    @Test func anUnseededLocalFileTheResetOverwritesIsStillHeldByTheDisk() async throws {
        // D4: a seed that dropped the file. The replica's bookkeeping does not know it, the
        // disk does, and the disk decides.
        var rig = try await Self.rig(
            policy: .nonDestructive, ownerFiles: ["a.txt": "owner\n"], localFiles: ["a.txt": "mine\n"],
            seeded: false)
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("a.txt") == "mine\n")
        #expect(rig.replica.pendingReconciles.map(\.path) == ["a.txt"])
        // The held path keeps the replica's belief that it has nothing there.
        #expect(rig.replica.state.entries["a.txt"] == nil)
    }

    @Test func aDigestOnlyFileDoesNotRemoveTheLocalCopy() async throws {
        // D13: over the owner's size limit, the lane carries a digest and no bytes; a destructive
        // follower removes its copy.
        var rig = try await Self.rig(
            policy: .nonDestructive, ownerFiles: ["big.bin": String(repeating: "x", count: 64)],
            localFiles: ["big.bin": "local big\n"], maxFileBytes: 16)
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("big.bin") == "local big\n")
        #expect(rig.replica.pendingReconciles.map(\.operation) == [.digestOnly])
        // With no local copy the placeholder is a pure add.
        try rig.repo.write("big2.bin", String(repeating: "y", count: 64))
        await rig.publish()
        #expect(rig.local("big2.bin") == nil)
        #expect(rig.replica.state.entries["big2.bin"] != nil)
        #expect(rig.replica.pendingReconciles.map(\.path) == ["big.bin"])
    }

    @Test func aRenameOfAnExistingFileIsParkedWhole() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["old.txt": "body\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try FileManager.default.moveItem(
            atPath: rig.repo.root + "/old.txt", toPath: rig.repo.root + "/new.txt")
        await rig.publish()
        // Either the publisher sent a rename (parked source and target) or a delete + add (the
        // delete parked, the add applied): in no case is the old file gone.
        #expect(rig.local("old.txt") == "body\n")
        let operations = Set(rig.replica.pendingReconciles.map(\.operation))
        #expect(operations.contains(.renameSource) || operations.contains(.delete))
    }

    // MARK: - Later ops

    @Test func aPathTheUserClearedAcceptsALaterWriteAndTheRecordResolves() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        await rig.publish()
        #expect(rig.replica.pendingReconcileStatus.count == 1)

        try rig.removeLocal("a.txt")
        try rig.repo.write("a.txt", "three\n")
        await rig.publish()
        #expect(rig.local("a.txt") == "three\n")
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        #expect(rig.replica.state.pendingReconcile == nil)
    }

    @Test func aLocalFileAlreadyHoldingTheLanesVersionResolvesTheRecord() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        await rig.publish()
        #expect(rig.replica.pendingReconcileStatus.count == 1)
        // The user brings the file to what the lane wants; the next op for it finds nothing to do.
        try rig.writeLocal("a.txt", "three\n")
        try rig.repo.write("a.txt", "three\n")
        await rig.publish()
        #expect(rig.local("a.txt") == "three\n")
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
    }

    @Test func aNewResetRebuildsThePendingSetFromTheDisk() async throws {
        var rig = try await Self.rig(
            policy: .nonDestructive, ownerFiles: ["a.txt": "owner\n"], localFiles: ["a.txt": "mine\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.replica.pendingReconcileStatus.count == 1)
        try rig.writeLocal("a.txt", "owner\n")
        rig.replica.dropCursor()
        rig.attach()
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        #expect(rig.local("a.txt") == "owner\n")
    }

    @Test func theLogLineRedactsAPathToItsLastTwoComponents() {
        #expect(PendingReconcile.redacted("Users/me/proj/src/main.swift") == ".../src/main.swift")
        #expect(PendingReconcile.redacted("src/main.swift") == "src/main.swift")
        #expect(PendingReconcile.redacted("main.swift") == "main.swift")
        let item = PendingReconcile(
            path: "a/b/c/secret.txt", operation: .delete, reason: "r", epoch: 1,
            ownerGeneration: 2, opSeq: 3)
        #expect(item.logLine.contains(".../c/secret.txt") && !item.logLine.contains("a/b"))
    }

    @Test func theRecordsAreBoundedAndTheCountStaysExact() {
        var log = PendingReconcileLog()
        for index in 0..<(PendingReconcileLog.detailLimit + 25) {
            log.park(PendingReconcile(
                path: "f\(index)", operation: .delete, reason: "r", epoch: 1, ownerGeneration: nil,
                opSeq: 1))
        }
        #expect(log.records.count == PendingReconcileLog.detailLimit)
        #expect(log.count == PendingReconcileLog.detailLimit + 25)
        #expect(log.status.count == log.count && log.status.overflow == 25)
    }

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

    @Test func reopeningDestructiveDropsTheSetAndForcesAResetToReconcile() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        await rig.publish()
        #expect(rig.replica.cursor != nil)

        rig.replica = rig.reopen(policy: .destructive)
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        #expect(rig.replica.cursor == nil)
        rig.attach()
        #expect(rig.local("a.txt") == "two\n")
    }

    // MARK: - Destructive is unchanged

    @Test func aDestructiveReplicaDeletesOverwritesAndRemovesAsBefore() async throws {
        var rig = try await Self.rig(
            policy: .destructive, ownerFiles: ["a.txt": "owner\n", "gone.txt": "g\n"],
            localFiles: ["a.txt": "mine\n", "local.txt": "mine\n"])
        defer { rig.repo.cleanup() }
        let reset = rig.attach()
        #expect(rig.local("a.txt") == "owner\n")
        #expect(rig.local("local.txt") == nil)
        #expect(reset.allSatisfy { $0.reconciles.isEmpty })

        try rig.repo.write("a.txt", "again\n")
        try FileManager.default.removeItem(atPath: rig.repo.root + "/gone.txt")
        let receipts = await rig.publish()
        #expect(rig.local("a.txt") == "again\n")
        #expect(rig.local("gone.txt") == nil)
        #expect(receipts.reduce(0) { $0 + $1.filesWritten } == 2)
        #expect(receipts.allSatisfy { $0.reconciles.isEmpty })
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        #expect(rig.replica.treeID == rig.publisher.treeID)
        // `lane.json` carries no trace of the feature.
        let json = try String(contentsOf: rig.state.appendingPathComponent("lane.json"), encoding: .utf8)
        #expect(!json.contains("pendingReconcile"))
    }

    @Test func theDefaultPolicyPerSubjectIsNonDestructiveForRootsOnly() {
        #expect(LaneFollowerPolicy.default(for: Self.subject) == .nonDestructive)
        #expect(LaneFollowerPolicy.default(for: Stream.subject) == .destructive)
        #expect(LaneFollowerPolicy.default(for: .lease(leaseID: UUID())) == .destructive)
        #expect(LaneReplicaOptions().followerPolicy == .destructive)
    }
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

    @Test func aSecondOverwriteAfterTheFirstAppliedIsAppliedToo() async throws {
        var (rig, backup) = try await Self.backedRig(ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        await rig.publish()
        try rig.repo.write("a.txt", "three\n")
        await rig.publish()
        #expect(rig.local("a.txt") == "three\n")
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        // Both pre-images are kept, though they share a stamp.
        #expect(Self.backups(of: "a.txt", in: backup) == ["one\n", "two\n"])
    }

    @Test func anUntouchedCopyWhoseBackupFailsIsParkedAsBackupFailedAndLeftAlone() async throws {
        var (rig, backup) = try await Self.backedRig(ownerFiles: ["a.txt": "one\n"], blocked: true)
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        let receipts = await rig.publish()

        #expect(rig.local("a.txt") == "one\n")
        let held = try #require(rig.replica.pendingReconciles.first)
        #expect(held.path == "a.txt" && held.operation == .overwrite && held.cause == .backupFailed)
        #expect(held.intendedDigest != nil)
        #expect(receipts.flatMap(\.reconciles) == [held])
        #expect(receipts.allSatisfy { $0.backedUp.isEmpty })
        #expect(Self.backups(of: "a.txt", in: backup).isEmpty)
        // The op was consumed all the same, and the pre-image is still what the replica knows.
        #expect(rig.replica.cursor?.opSeq == rig.publisher.cursor.opSeq)
        #expect(rig.replica.state.entries["a.txt"]?.digest != held.intendedDigest)
    }

    @Test func aReplicaWithNoBackupRootNeverOverwritesAnExistingFile() async throws {
        var rig = try await Self.rig(policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        await rig.publish()
        #expect(rig.local("a.txt") == "one\n")
        #expect(rig.replica.pendingReconciles.first?.cause == .backupFailed)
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

    @Test func aFileTheReplicaNeverWroteIsALocalEditEvenWhenSeeded() async throws {
        // The follower's tree already held a.txt at seed time, different from the lane's: the reset
        // does not treat that read-off-the-disk entry as a copy the lane put there.
        var rig = try await Self.rig(
            policy: .nonDestructive, ownerFiles: ["a.txt": "one\n"], localFiles: ["a.txt": "mine\n"])
        defer { rig.repo.cleanup() }
        let backup = rig.tree.deletingLastPathComponent().appendingPathComponent("backup")
        rig.replica = LaneReplica(
            subject: Self.subject, treeRoot: rig.tree, stateRoot: rig.state,
            cache: LaneChunkCache(directory: rig.chunks),
            options: LaneReplicaOptions(backupRoot: backup, followerPolicy: .nonDestructive))
        var capturer = LaneCapturer(root: rig.tree.path, key: Stream.key)
        capturer.seed(await LaneCapturer.list(root: rig.tree.path))
        rig.replica.seed(capturer.entries)
        rig.attach()
        #expect(rig.local("a.txt") == "mine\n")
        #expect(rig.replica.pendingReconciles.first?.cause == .localEdit)
        #expect(!FileManager.default.fileExists(atPath: backup.path))
    }

    @Test func theCauseSurvivesARestartAndAPendingRecordWithoutOneStillDecodes() async throws {
        var (rig, _) = try await Self.backedRig(ownerFiles: ["a.txt": "one\n"], blocked: true)
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        await rig.publish()
        let reopened = rig.reopen(policy: .nonDestructive)
        #expect(reopened.pendingReconciles.first?.cause == .backupFailed)

        let bare = PendingReconcile(
            path: "x", operation: .delete, reason: "r", epoch: 1, ownerGeneration: 1, opSeq: 2)
        let json = try JSONEncoder().encode(bare)
        #expect(!String(decoding: json, as: UTF8.self).contains("cause"))
        #expect(try JSONDecoder().decode(PendingReconcile.self, from: json).cause == nil)
    }
}

/// A path the lane never wrote stays somebody's edit for every later op, not only at the reset that
/// found it: the replica remembers (`LaneReplicaState.unwrittenPaths`, persisted) that its
/// `entries` pre-image came off the disk, until the lane writes the path or the disk holds the
/// lane's newest version again.
extension LaneReplicaNonDestructiveTests {
    /// A follower tree whose `localFiles` differ from the owner's `ownerFiles`, seeded the way a
    /// root lane does, opened over a backup root.
    static func seededBackedRig(
        ownerFiles: [String: String], localFiles: [String: String]
    ) async throws -> (rig: Rig, backup: URL) {
        var rig = try await Self.rig(
            policy: .nonDestructive, ownerFiles: ownerFiles, localFiles: localFiles)
        let backup = rig.tree.deletingLastPathComponent().appendingPathComponent("backup")
        rig.replica = LaneReplica(
            subject: Self.subject, treeRoot: rig.tree, stateRoot: rig.state,
            cache: LaneChunkCache(directory: rig.chunks),
            options: LaneReplicaOptions(backupRoot: backup, followerPolicy: .nonDestructive))
        var capturer = LaneCapturer(root: rig.tree.path, key: Stream.key)
        capturer.seed(await LaneCapturer.list(root: rig.tree.path))
        rig.replica.seed(capturer.entries)
        return (rig, backup)
    }

    static func digest(_ text: String) -> String { HydrangeaLaneKey.digest(Data(text.utf8)) }

    @Test func aSeededLocalEditStaysHeldWhenTheOwnerEditsThePathLater() async throws {
        var (rig, backup) = try await Self.seededBackedRig(
            ownerFiles: ["doc.txt": "lane v1\n"], localFiles: ["doc.txt": "my edit\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("doc.txt") == "my edit\n")
        #expect(rig.replica.pendingReconciles.first?.cause == .localEdit)
        #expect(rig.replica.state.unwrittenPaths == ["doc.txt"])

        try rig.repo.write("doc.txt", "lane v2\n")
        let receipts = await rig.publish()
        #expect(rig.local("doc.txt") == "my edit\n")
        let held = try #require(rig.replica.pendingReconciles.first)
        #expect(held.path == "doc.txt" && held.operation == .overwrite && held.cause == .localEdit)
        #expect(held.intendedDigest == Self.digest("lane v2\n"))
        #expect(receipts.flatMap(\.reconciles) == [held])
        #expect(receipts.allSatisfy { $0.backedUp.isEmpty })
        #expect(!FileManager.default.fileExists(atPath: backup.path))
        #expect(rig.replica.cursor?.opSeq == rig.publisher.cursor.opSeq)

        // And a third version is held too: the path is still the follower's.
        try rig.repo.write("doc.txt", "lane v3\n")
        await rig.publish()
        #expect(rig.local("doc.txt") == "my edit\n")
        #expect(rig.replica.pendingReconciles.first?.intendedDigest == Self.digest("lane v3\n"))
        #expect(!FileManager.default.fileExists(atPath: backup.path))
    }

    @Test func aFollowerThatRevertsItsEditToTheLanesVersionGetsTheNextWriteApplied() async throws {
        var (rig, backup) = try await Self.seededBackedRig(
            ownerFiles: ["doc.txt": "lane v1\n"], localFiles: ["doc.txt": "my edit\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("doc.txt") == "my edit\n")

        // The follower puts the lane's version (what the reset wanted there) back.
        try rig.writeLocal("doc.txt", "lane v1\n")
        try rig.repo.write("doc.txt", "lane v2\n")
        let receipts = await rig.publish()
        #expect(rig.local("doc.txt") == "lane v2\n")
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        #expect(rig.replica.state.unwrittenPaths == nil)
        // The pre-image is backed up (twice: `entries` still holds the seed's pre-image, so the
        // write's own `prepare` sees a difference too; both copies are the lane's version).
        #expect(Set(receipts.flatMap(\.backedUp)) == ["doc.txt"])
        #expect(Set(Self.backups(of: "doc.txt", in: backup)) == ["lane v1\n"])

        // The lane wrote it now, so the next op is the ordinary unmodified-copy overwrite.
        try rig.repo.write("doc.txt", "lane v3\n")
        await rig.publish()
        #expect(rig.local("doc.txt") == "lane v3\n")
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
    }

    @Test func theLanesWriteOfAnAlreadyEqualFileClearsTheProvenanceAndTheRecord() async throws {
        var (rig, _) = try await Self.seededBackedRig(
            ownerFiles: ["doc.txt": "lane v1\n"], localFiles: ["doc.txt": "my edit\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.replica.state.unwrittenPaths == ["doc.txt"])
        // The follower adopts the owner's next version before it is sent: a no-op write.
        try rig.writeLocal("doc.txt", "lane v2\n")
        try rig.repo.write("doc.txt", "lane v2\n")
        await rig.publish()
        #expect(rig.local("doc.txt") == "lane v2\n")
        #expect(rig.replica.pendingReconcileStatus.isEmpty)
        #expect(rig.replica.state.unwrittenPaths == nil)
    }

    @Test func theProvenanceSurvivesAReplicaRestartAndStillHolds() async throws {
        var (rig, backup) = try await Self.seededBackedRig(
            ownerFiles: ["doc.txt": "lane v1\n"], localFiles: ["doc.txt": "my edit\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        let json = try Data(contentsOf: rig.state.appendingPathComponent("lane.json"))
        #expect(String(decoding: json, as: UTF8.self).contains("unwrittenPaths"))

        rig.replica = LaneReplica(
            subject: Self.subject, treeRoot: rig.tree, stateRoot: rig.state,
            cache: LaneChunkCache(directory: rig.chunks),
            options: LaneReplicaOptions(backupRoot: backup, followerPolicy: .nonDestructive))
        #expect(rig.replica.state.unwrittenPaths == ["doc.txt"])
        // The restarted replica resumes from its cursor.
        rig.attach()
        try rig.repo.write("doc.txt", "lane v2\n")
        await rig.publish()
        #expect(rig.local("doc.txt") == "my edit\n")
        #expect(rig.replica.pendingReconciles.first?.cause == .localEdit)
        #expect(rig.replica.pendingReconciles.first?.intendedDigest == Self.digest("lane v2\n"))
        #expect(!FileManager.default.fileExists(atPath: backup.path))
    }

    @Test func aPathTheLaneWroteAndTheUserNeverTouchedIsStillOverwrittenWithABackup() async throws {
        // Regression guard: the provenance set must not make ordinary lane-written files local edits.
        var (rig, backup) = try await Self.seededBackedRig(
            ownerFiles: ["a.txt": "one\n", "doc.txt": "lane v1\n"], localFiles: ["doc.txt": "my edit\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("a.txt") == "one\n")
        #expect(rig.replica.state.unwrittenPaths == ["doc.txt"])

        try rig.repo.write("a.txt", "two\n")
        let receipts = await rig.publish()
        #expect(rig.local("a.txt") == "two\n")
        #expect(receipts.flatMap(\.backedUp) == ["a.txt"])
        #expect(Self.backups(of: "a.txt", in: backup) == ["one\n"])
        #expect(rig.replica.pendingReconciles.map(\.path) == ["doc.txt"])
        #expect(rig.replica.state.unwrittenPaths == ["doc.txt"])
    }

    @Test func aReplicaThatParkedNothingWritesNoProvenance() async throws {
        var (rig, _) = try await Self.backedRig(ownerFiles: ["a.txt": "one\n"])
        defer { rig.repo.cleanup() }
        rig.attach()
        try rig.repo.write("a.txt", "two\n")
        await rig.publish()
        let json = try Data(contentsOf: rig.state.appendingPathComponent("lane.json"))
        #expect(!String(decoding: json, as: UTF8.self).contains("unwrittenPaths"))
        #expect(rig.replica.state.unwrittenPaths == nil)
    }
}
