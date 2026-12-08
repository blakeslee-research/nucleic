import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// H3 (h3-lane-fix-1, review S2-2; h3-sdk-fix-4-p1, lane review 2 S2-B, S3-D): the order one capture batch's ops
/// travel in (`LaneCapturer.batchOrder`). An op that frees a name (a delete, a rename's source) travels before an op
/// that takes it, takes a name below it, or needs it as a directory, names compared as a folding follower compares
/// them; otherwise renames, then deletes, then writes, as before. `rm l; mkdir l; mv a l/a` used to reach a follower
/// as a rename into `l/a` while `l` was still a link there, which the follower's tree gate refuses and holds for good;
/// `rm -r d; mv y d`, `mv d/y e; rm -r d; mv f d` and `mv l m; mkdir l; mv a l/a` blocked it. Live disk under a
/// temporary directory; no git (the listings are built by hand, as the walk outside a repository would give them).
@Suite("Lane capturer, the order of one batch (H3)")
struct LaneCapturerOrderingTests {
    typealias Stream = LaneOpStreamTests

    final class Tree {
        let root: URL
        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("lane-capture-order-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        func write(_ path: String, _ text: String) throws {
            try FileManager.default.createDirectory(
                at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url(path))
        }
        func listing(_ paths: Set<String>) -> LaneListing {
            LaneListing(paths: paths, base: nil, scope: nil, completeness: .notRepository)
        }
    }

    // MARK: - h3-sdk-fix-4-p1: the general dependency order (lane review 2, S2-B, S3-D)

    /// Seeds a capturer over `tree` with `paths`, runs `change`, and captures `after`.
    private static func capture(
        _ tree: Tree, seeded paths: Set<String>, after: Set<String>, _ change: () throws -> Void
    ) throws -> (LaneCapturer, LaneCapture) {
        var capturer = LaneCapturer(root: tree.root.path, key: Stream.key)
        guard case .seeded = capturer.seed(tree.listing(paths)) else {
            throw CocoaError(.fileReadUnknown)
        }
        try change()
        let capture = capturer.capture(tree.listing(after))
        return (capturer, capture)
    }

    /// `rm -r d; mv y d` (S2-B a): the rename onto `d` waits for the delete that empties it. Protects the descendant
    /// edge of `batchOrder` (`freedBelow`). Fails before this round: `[rename(y → d), delete(d/x)]`, and the follower
    /// blocked on `directoryInTheWay`. End to end: the follower converges, nothing held or blocked.
    @Test func aRenameOntoADeletedFoldersNameWaitsForItsDelete() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let fm = FileManager.default
        try tree.write("d/x", "x\n")
        try tree.write("y", "y\n")
        let follower = try LaneReplicaContainmentTests.Bench()
        defer { follower.cleanup() }
        try follower.start()
        let (writeX, bytesX) = LaneReplicaContainmentTests.write("d/x", "x\n")
        let (writeY, bytesY) = LaneReplicaContainmentTests.write("y", "y\n")
        try follower.send([writeX, writeY], bytes: [bytesX, bytesY])

        let (_, capture) = try Self.capture(tree, seeded: ["d/x", "y"], after: ["d"]) {
            try fm.removeItem(at: tree.url("d"))
            try fm.moveItem(at: tree.url("y"), to: tree.url("d"))
        }
        #expect(capture.ops == [.delete(path: "d/x"), .rename(from: "y", to: "d")])

        let receipt = try follower.send(capture.ops)
        #expect(receipt.blocked == nil && receipt.reconciles.isEmpty)
        #expect(follower.replica.state.entries.keys.sorted() == ["d"])
        #expect(fm.contents(atPath: follower.path("d")) == bytesY)
    }

    /// `mv l m; mkdir l; mv a l/a` with `l` a file (S2-B c): the rename that frees `l` goes before the rename into
    /// `l/a`. Protects the ancestor edge for a rename's source. Fails before this round: `[rename(a → l/a),
    /// rename(l → m)]`, and the follower blocked on `ENOTDIR`. End to end: the follower converges.
    @Test func aRenameThatFreesAnAncestorGoesFirst() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let fm = FileManager.default
        try tree.write("l", "the file l\n")
        try tree.write("a", "A\n")
        let follower = try LaneReplicaContainmentTests.Bench()
        defer { follower.cleanup() }
        try follower.start()
        let (writeL, bytesL) = LaneReplicaContainmentTests.write("l", "the file l\n")
        let (writeA, bytesA) = LaneReplicaContainmentTests.write("a", "A\n")
        try follower.send([writeL, writeA], bytes: [bytesL, bytesA])

        let (_, capture) = try Self.capture(tree, seeded: ["l", "a"], after: ["m", "l/a"]) {
            try fm.moveItem(at: tree.url("l"), to: tree.url("m"))
            try fm.createDirectory(at: tree.url("l"), withIntermediateDirectories: false)
            try fm.moveItem(at: tree.url("a"), to: tree.url("l/a"))
        }
        #expect(capture.ops == [.rename(from: "l", to: "m"), .rename(from: "a", to: "l/a")])

        let receipt = try follower.send(capture.ops)
        #expect(receipt.blocked == nil && receipt.reconciles.isEmpty)
        #expect(follower.replica.state.entries.keys.sorted() == ["l/a", "m"])
        #expect(fm.contents(atPath: follower.path("l/a")) == bytesA)
        #expect(fm.contents(atPath: follower.path("m")) == bytesL)
    }

    /// The pure order: two renames that each take a name the other frees once folded (`mv x Y; mv y X` from a Linux
    /// writer) go through a temporary name in the source's folder, never one already taken. Protects the `.onStack`
    /// branch of `batchOrder`. Before this round there was no cycle handling: on a case-insensitive follower the first
    /// rename replaced the other file.
    @Test func aCycleThroughFoldedNamesGoesThroughAFreeTemporaryName() {
        let taken: Set<String> = ["dir/" + LaneCapturer.swapPrefix + "1"]
        let ops = LaneCapturer.batchOrder(
            renames: [(from: "dir/x", to: "dir/Y"), (from: "dir/y", to: "dir/X")], deletes: [],
            isTaken: { taken.contains($0) })
        let parked = "dir/" + LaneCapturer.swapPrefix + "2"
        #expect(ops == [
            .rename(from: "dir/y", to: parked), .rename(from: "dir/x", to: "dir/Y"), .rename(from: parked, to: "dir/X"),
        ])
    }

    // MARK: - h3-sdk-fix-5-q1: the cycle's temporary name under folding (review sdk-2, B-5)

}
