import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// B9 W4 (plan §3.1): `LaneReplica.reseed` re-derives a lane's entries from the disk and a listing
/// without touching a file, so a tree that was a mirror can become a standby's baseline (or a tree
/// the node adopts can become a lane's) with no copy. A path whose disk version is not the lane's
/// is parked: left as it is and dropped from the entries, so the next reset backs it up before it
/// writes the owner's (`backupRoot`), where `adoptBaseline(replacing:)` would take it as the lane's.
@Suite("Lane replica, re-seed from the disk", .serialized)
struct LaneReplicaReseedTests {
    typealias Stream = LaneOpStreamTests
    typealias Backup = LaneReplicaBackupTests
    typealias Peer = LaneReplicaNonDestructiveTests

    static let owner = ["a.txt": "one\n", "d/b.txt": "two\n"]

    /// A protected destructive follower (a mirror's policy) that completed its first reset.
    static func synced() async throws -> Backup.Setup {
        var setup = try await Backup.setup(ownerFiles: owner)
        setup.rig.attach()
        #expect(setup.rig.replica.cursor != nil)
        #expect(setup.rig.local("a.txt") == "one\n")
        return setup
    }

    static func listing(_ root: String) async -> [String: LaneEntry] {
        var capturer = LaneCapturer(root: root, key: Stream.key)
        capturer.seed(await LaneCapturer.list(root: root))
        return capturer.entries
    }

    @Test func overAnUntouchedTreeItIsWhatAdoptBaselineMakesOfIt() async throws {
        let setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        let replica = setup.rig.replica
        let entries = replica.state.entries
        let before = replica.cursor
        // The same tree adopted as a baseline, on a second replica over a copy of the state.
        let other = try Self.copyState(setup)

        let survey = replica.survey(entries)
        let report = replica.reseed(entries)
        #expect(survey.adopted == report.adopted)
        #expect(report.adopted == entries.keys.sorted())
        #expect(report.isClean && report.parked.isEmpty && report.missing.isEmpty && report.stale.isEmpty)
        #expect(report.protected)
        #expect(!report.cursorKept && replica.cursor == nil && before != nil)

        other.adoptBaseline(entries.mapValues { Optional($0) }, replacing: true)
        #expect(replica.state.entries == other.state.entries)
        #expect(replica.state.seededPaths == other.state.seededPaths)
        #expect(replica.state.seededPaths == nil)
        #expect(replica.treeID == other.treeID)
        #expect(replica.state.partialPaths == other.state.partialPaths)
        // Nothing on disk changed.
        #expect(setup.rig.local("a.txt") == "one\n" && setup.rig.local("d/b.txt") == "two\n")
    }

    @Test func aLocallyEditedPathParksAndTheNextResetBacksItUpBeforeRewritingIt() async throws {
        var setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        try setup.rig.writeLocal("a.txt", "mine\n")

        let report = setup.rig.replica.reseed(setup.rig.replica.state.entries)
        #expect(report.parked == ["a.txt"])
        #expect(report.adopted.contains("d/b.txt") && !report.adopted.contains("a.txt"))
        #expect(setup.rig.replica.state.entries["a.txt"] == nil)
        #expect(setup.rig.replica.cursor == nil)
        #expect(setup.rig.local("a.txt") == "mine\n")
        #expect(setup.rig.replica.state.pendingReconcile == nil)

        let receipts = setup.rig.attach()
        #expect(receipts.contains { $0.completedReset })
        #expect(setup.rig.local("a.txt") == "one\n")
        #expect(Backup.backups("a.txt", setup) == ["mine\n"])
        // An untouched path keeps no pre-image.
        #expect(Backup.backups("d/b.txt", setup).isEmpty)
        #expect(setup.rig.replica.treeID == setup.rig.publisher.treeID)
    }

    @Test func adoptBaselineInsteadLeavesTheEditUnseenUnderAnOwnerTreeID() async throws {
        var setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        try setup.rig.writeLocal("a.txt", "mine\n")
        let replica = setup.rig.replica
        replica.adoptBaseline(replica.state.entries.mapValues { Optional($0) }, replacing: true)
        replica.dropCursor()
        setup.rig.attach()
        // The lane says it holds the owner's tree; the disk holds the edit, and no backup exists.
        #expect(setup.rig.replica.treeID == setup.rig.publisher.treeID)
        #expect(setup.rig.local("a.txt") == "mine\n")
        #expect(Backup.backups("a.txt", setup).isEmpty)
    }

    @Test func aMissingPathIsReportedAndTheNextResetWritesIt() async throws {
        var setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        try setup.rig.removeLocal("d/b.txt")

        let report = setup.rig.replica.reseed(setup.rig.replica.state.entries)
        #expect(report.missing == ["d/b.txt"])
        #expect(report.parked.isEmpty && !report.isClean)
        #expect(setup.rig.replica.state.entries["d/b.txt"] == nil)

        setup.rig.attach()
        #expect(setup.rig.local("d/b.txt") == "two\n")
        #expect(Backup.backups("d/b.txt", setup).isEmpty)
    }

    @Test func anUnknownLocalFileTheListingNamesIsBackedUpByTheNextReset() async throws {
        var setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        try setup.rig.repo.write("c.txt", "owner\n")
        try setup.rig.writeLocal("c.txt", "mine\n")
        let listing = await Self.listing(setup.rig.repo.root)
        #expect(listing["c.txt"] != nil)

        let report = setup.rig.replica.reseed(listing)
        #expect(report.parked == ["c.txt"])
        #expect(setup.rig.local("c.txt") == "mine\n")

        // The owner's lane takes `c.txt` too (its frames to the old attach are dropped: the
        // re-seed dropped the cursor, so the next attach is a reset).
        _ = setup.rig.publisher.publish(await LaneCapturer.list(root: setup.rig.repo.root), now: Stream.at)
        setup.rig.attach()
        #expect(setup.rig.local("c.txt") == "owner\n")
        #expect(Backup.backups("c.txt", setup) == ["mine\n"])
    }

    @Test func aLocalFileTheListingDoesNotNameIsLeftAloneUnlessAskedAbout() async throws {
        let setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        try setup.rig.writeLocal(".DS_Store", "finder\n")
        let entries = setup.rig.replica.state.entries

        #expect(setup.rig.replica.survey(entries).isClean)
        let asked = setup.rig.replica.survey(entries, paths: [".DS_Store"])
        #expect(asked.parked == [".DS_Store"] && asked.adopted.isEmpty)
        // The survey changed nothing.
        #expect(setup.rig.replica.cursor != nil)
        #expect(setup.rig.replica.state.entries == entries)
    }

    @Test func keepingTheCursorKeepsItOnlyWhenTheTreeIsClean() async throws {
        let setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        let replica = setup.rig.replica
        let cursor = replica.cursor

        let clean = replica.reseed(replica.state.entries, keepingCursor: true)
        #expect(clean.cursorKept && replica.cursor == cursor)

        try setup.rig.writeLocal("a.txt", "mine\n")
        let edited = replica.reseed(replica.state.entries, paths: ["a.txt"], keepingCursor: true)
        #expect(edited.parked == ["a.txt"] && !edited.cursorKept)
        #expect(replica.cursor == nil)
        // Out of scope, untouched.
        #expect(replica.state.entries["d/b.txt"] != nil)
    }

    @Test func aDiskOriginTakesEveryAdoptedPathAsALocalVersion() async throws {
        let setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        let replica = setup.rig.replica
        let entries = replica.state.entries
        let report = replica.reseed(entries, origin: .disk)
        #expect(report.adopted == entries.keys.sorted())
        #expect(replica.state.seededPaths == entries.keys.sorted())
    }

    @Test func aPathTheListingDropsThatStillHoldsTheLanesWriteIsStale() async throws {
        let setup = try await Self.synced()
        defer { setup.rig.repo.cleanup() }
        let replica = setup.rig.replica
        var listing = replica.state.entries
        let removed = listing.removeValue(forKey: "a.txt")
        let kept = try #require(removed)

        let report = replica.reseed(listing)
        #expect(report.stale == ["a.txt"])
        #expect(replica.state.entries["a.txt"] == kept)
    }

    @Test func aNonDestructiveReplicaHoldsAParkedPathAsPendingAndUnwritten() async throws {
        var rig = try await Peer.rig(policy: .nonDestructive, ownerFiles: Self.owner, seeded: false)
        defer { rig.repo.cleanup() }
        rig.attach()
        #expect(rig.local("a.txt") == "one\n")
        try rig.writeLocal("a.txt", "mine\n")

        let report = rig.replica.reseed(rig.replica.state.entries)
        #expect(report.parked == ["a.txt"] && report.protected)
        let held = try #require(rig.replica.pendingReconciles.first)
        #expect(held.path == "a.txt" && held.operation == .overwrite && held.cause == .localEdit)
        #expect(rig.replica.state.unwrittenPaths == ["a.txt"])

        rig.attach()
        #expect(rig.local("a.txt") == "mine\n")
        #expect(rig.replica.pendingReconciles.map(\.path) == ["a.txt"])
    }

    @Test func anUnprotectedReplicaSaysSo() async throws {
        var setup = try await Backup.setup(ownerFiles: Self.owner, protected: false)
        defer { setup.rig.repo.cleanup() }
        setup.rig.attach()
        let report = setup.rig.replica.survey(setup.rig.replica.state.entries)
        #expect(!report.protected)
    }

    /// A replica over a copy of `setup`'s state directory, the same tree.
    static func copyState(_ setup: Backup.Setup) throws -> LaneReplica {
        let copy = setup.rig.state.deletingLastPathComponent()
            .appendingPathComponent("state-copy-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: setup.rig.state, to: copy)
        return LaneReplica(
            subject: Peer.subject, treeRoot: setup.rig.tree, stateRoot: copy,
            cache: LaneChunkCache(directory: setup.rig.chunks),
            options: LaneReplicaOptions(backupRoot: setup.backup))
    }
}
