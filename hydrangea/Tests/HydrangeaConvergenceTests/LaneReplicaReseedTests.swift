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

}
