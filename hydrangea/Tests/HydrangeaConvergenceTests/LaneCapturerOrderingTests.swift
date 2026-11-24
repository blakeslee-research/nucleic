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

    /// Protects the ancestor edge of `batchOrder` (`freedAt[ancestor]`). Without it the ops are
    /// `[rename(a → l/a), delete(l)]`.
    @Test func theDeleteOfALinkReplacedByTheRenamesDirectoryTravelsFirst() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: tree.url("l").path, withDestinationPath: "elsewhere")
        try tree.write("a", "A\n")
        var capturer = LaneCapturer(root: tree.root.path, key: Stream.key)
        guard case .seeded = capturer.seed(tree.listing(["l", "a"])) else {
            Issue.record("the seed was refused")
            return
        }

        try fm.removeItem(at: tree.url("l"))
        try fm.createDirectory(at: tree.url("l"), withIntermediateDirectories: false)
        try fm.moveItem(at: tree.url("a"), to: tree.url("l/a"))
        let capture = capturer.capture(tree.listing(["l/a"]))

        #expect(capture.ops == [.delete(path: "l"), .rename(from: "a", to: "l/a")])
    }

    /// The case renames-first serves stays as it was: a rename into a directory that stays a directory, beside a
    /// delete in that same directory, still travels before the delete (so the follower never prunes `d` between the
    /// two only to make it again). Protects the default order of `batchOrder` (renames by destination, then the
    /// deletes nothing waits on): a sibling's delete is no prerequisite.
    @Test func everyOtherDeleteStillFollowsTheRenames() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let fm = FileManager.default
        try tree.write("d/old", "old\n")
        try tree.write("x", "moved\n")
        try tree.write("z", "gone\n")
        var capturer = LaneCapturer(root: tree.root.path, key: Stream.key)
        guard case .seeded = capturer.seed(tree.listing(["d/old", "x", "z"])) else {
            Issue.record("the seed was refused")
            return
        }

        try fm.removeItem(at: tree.url("d/old"))
        try fm.removeItem(at: tree.url("z"))
        try fm.moveItem(at: tree.url("x"), to: tree.url("d/new"))
        try tree.write("w", "written\n")
        let capture = capturer.capture(tree.listing(["d/new", "w"]))

        #expect(capture.ops.count == 4)
        #expect(Array(capture.ops.prefix(3))
            == [.rename(from: "x", to: "d/new"), .delete(path: "d/old"), .delete(path: "z")])
        if case .write(let path, _, _, _, _)? = capture.ops.last {
            #expect(path == "w")
        } else {
            Issue.record("the last op is not the write: \(String(describing: capture.ops.last))")
        }
    }

    /// Review missing test 12: end to end, the captured batch applied on a follower converges, with nothing held.
    /// Fails without the hoisting: the follower holds the rename (`l` is still a link there) and keeps `a`.
    @Test func aRenameIntoADirectoryReplacingALinkConvergesOnAFollower() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: tree.url("l").path, withDestinationPath: "elsewhere")
        try tree.write("a", "A\n")
        var capturer = LaneCapturer(root: tree.root.path, key: Stream.key)
        guard case .seeded = capturer.seed(tree.listing(["l", "a"])) else {
            Issue.record("the seed was refused")
            return
        }
        let follower = try LaneReplicaContainmentTests.Bench()
        defer { follower.cleanup() }
        try follower.start()
        let (writeA, bytesA) = LaneReplicaContainmentTests.write("a", "A\n")
        try follower.send([.symlink(path: "l", target: "elsewhere"), writeA], bytes: [bytesA])

        try fm.removeItem(at: tree.url("l"))
        try fm.createDirectory(at: tree.url("l"), withIntermediateDirectories: false)
        try fm.moveItem(at: tree.url("a"), to: tree.url("l/a"))
        let capture = capturer.capture(tree.listing(["l/a"]))
        let receipt = try follower.send(capture.ops)

        #expect(receipt.blocked == nil && receipt.reconciles.isEmpty)
        #expect(follower.replica.pendingReconciles.isEmpty)
        #expect(follower.replica.state.entries.keys.sorted() == ["l/a"])
        #expect(follower.replica.state.entries["l/a"]?.digest == capturer.entries["l/a"]?.digest)
        #expect(fm.contents(atPath: follower.path("l/a")) == bytesA)
        let kind = try fm.attributesOfItem(atPath: follower.path("l"))[.type] as? FileAttributeType
        #expect(kind == .typeDirectory)
        #expect(!fm.fileExists(atPath: follower.path("a")))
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

    /// The ops that are not writes or links, in order.
    private static func moves(_ ops: [LaneOp]) -> [LaneOp] {
        ops.filter {
            switch $0 {
            case .rename, .delete: return true
            default: return false
            }
        }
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

    /// `mv d/y e; rm -r d; mv f d` (S2-B b): the rename out of `d` and the delete in it both go before the rename onto
    /// `d`. Protects the descendant edge for a rename's SOURCE. Fails before this round:
    /// `[rename(f → d), rename(d/y → e), delete(d/x)]`.
    @Test func aRenameOutOfAFolderAndItsDeleteGoBeforeTheRenameOntoItsName() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let fm = FileManager.default
        try tree.write("d/x", "x\n")
        try tree.write("d/y", "y\n")
        try tree.write("f", "f\n")

        let (_, capture) = try Self.capture(tree, seeded: ["d/x", "d/y", "f"], after: ["d", "e"]) {
            try fm.moveItem(at: tree.url("d/y"), to: tree.url("e"))
            try fm.removeItem(at: tree.url("d"))
            try fm.moveItem(at: tree.url("f"), to: tree.url("d"))
        }

        #expect(capture.ops == [
            .delete(path: "d/x"), .rename(from: "d/y", to: "e"), .rename(from: "f", to: "d"),
        ])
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

    /// `rm l; mkdir L; mv a L/a` (S3-D): an ancestor that differs only in case is the same name for a folding
    /// follower, so the delete of the link `l` goes first. Protects `foldKey` in `batchOrder`. Fails before this round:
    /// `L` was not found among the removals, and `[rename(a → L/a), delete(l)]` was held for good on APFS.
    @Test func aCaseVariantAncestorIsOrderedAsTheSameName() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: tree.url("l").path, withDestinationPath: "elsewhere")
        try tree.write("a", "A\n")

        let (_, capture) = try Self.capture(tree, seeded: ["l", "a"], after: ["L/a"]) {
            try fm.removeItem(at: tree.url("l"))
            try fm.createDirectory(at: tree.url("L"), withIntermediateDirectories: false)
            try fm.moveItem(at: tree.url("a"), to: tree.url("L/a"))
        }

        #expect(Self.moves(capture.ops) == [.delete(path: "l"), .rename(from: "a", to: "L/a")])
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

    /// The pure order keeps the old order where nothing requires another: renames by destination, then deletes
    /// sorted; a case-only rename of one name (`a → A`) waits on nothing.
    @Test func withoutDependenciesTheOldOrderHolds() {
        let ops = LaneCapturer.batchOrder(
            renames: [(from: "q", to: "z/new"), (from: "a", to: "A"), (from: "p", to: "b/new")],
            deletes: ["b/old", "c"], isTaken: { _ in false })
        #expect(ops == [
            .rename(from: "a", to: "A"), .rename(from: "p", to: "b/new"), .rename(from: "q", to: "z/new"),
            .delete(path: "b/old"), .delete(path: "c"),
        ])
    }

    // MARK: - h3-sdk-fix-5-q1: the cycle's temporary name under folding (review sdk-2, B-5)

    /// The pure order: a cycle's temporary name is never one the SAME batch frees or takes once folded (here the batch
    /// deletes `dir/.HYDRANGEA-SWAP-1`, which a folding follower still holds when the cycle parks a source). Protects
    /// `batchKeys` in `LaneCapturer.batchOrder`. Fails on the code before this round: `swapName` asked only `isTaken`,
    /// by exact string, and parked the source at `dir/.hydrangea-swap-1`, which an APFS follower's rename replaced.
    @Test func aCyclesTemporaryNameIsNoNameTheBatchFreesOnceFolded() {
        let ops = LaneCapturer.batchOrder(
            renames: [(from: "dir/x", to: "dir/Y"), (from: "dir/y", to: "dir/X")],
            deletes: ["dir/" + ".HYDRANGEA-SWAP-1"], isTaken: { _ in false })
        let parked = "dir/" + LaneCapturer.swapPrefix + "2"
        #expect(ops == [
            .rename(from: "dir/y", to: parked), .rename(from: "dir/x", to: "dir/Y"), .rename(from: parked, to: "dir/X"),
            .delete(path: "dir/.HYDRANGEA-SWAP-1"),
        ])
    }

    /// A case-SENSITIVE view of a real folder, whatever volume runs the test: below `root`, an upper-case ASCII letter
    /// `X` is stored as `^x`, so `X` and `x` are two files on APFS too (a Linux writer's tree, read on a Mac). Reads
    /// only (`lstat`, `open`, `readlink`); every change is refused.
    struct CaseKeepingFileSystem: LaneFileSystem {
        let root: String
        let live = LiveLaneFileSystem()

        static func stored(_ name: String) -> String {
            var out = String.UnicodeScalarView()
            for scalar in name.unicodeScalars {
                if scalar.value >= 0x41, scalar.value <= 0x5A {
                    out.append("^")
                    out.append(Unicode.Scalar(UInt8(scalar.value + 0x20)))
                } else {
                    out.append(scalar)
                }
            }
            return String(out)
        }

        func real(_ path: String) -> String {
            let prefix = root + "/"
            guard path.utf8.starts(with: prefix.utf8) else { return path }
            return prefix + Self.stored(String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self))
        }

        func lstat(_ path: String) throws -> LaneFileStatus { try live.lstat(real(path)) }
        func open(_ path: String) throws -> any LaneFileReader { try live.open(real(path)) }
        func readlink(_ path: String) throws -> String { try live.readlink(real(path)) }
        func rename(_ from: String, to: String) throws { throw LaneFileError(code: EPERM, operation: "rename", path: from) }
        func remove(_ path: String) throws { throw LaneFileError(code: EPERM, operation: "unlink", path: path) }
        func createFile(_ path: String, contents: Data, permissions: UInt16, exclusive: Bool) throws {
            throw LaneFileError(code: EPERM, operation: "open", path: path)
        }
        func createSymbolicLink(_ path: String, target: String) throws {
            throw LaneFileError(code: EPERM, operation: "symlink", path: path)
        }
        func createDirectory(_ path: String) throws { throw LaneFileError(code: EPERM, operation: "mkdir", path: path) }
    }

    /// End to end through `capture`: a Linux writer holds a lane file `dir/.HYDRANGEA-SWAP-1` and, in one capture,
    /// does the folding cycle `mv x Y; mv y X`. The temporary name is chosen against the tree's FOLDED names, so it is
    /// `.hydrangea-swap-2`, never `.hydrangea-swap-1` (which an APFS follower's rename would make replace the lane
    /// file). Protects the folded `isTaken` the capture hands `batchOrder`. Fails on the code before this round: the
    /// capture's `isTaken` compared exact strings and chose `dir/.hydrangea-swap-1`.
    @Test func aCyclesTemporaryNameNeverFoldsOntoALaneFile() throws {
        let tree = try Tree()
        defer { tree.cleanup() }
        let fm = FileManager.default
        let view = CaseKeepingFileSystem(root: tree.root.path)
        let swapFile = "dir/.HYDRANGEA-SWAP-1"
        try tree.write("dir/x", "first\n")
        try tree.write("dir/y", "second\n")
        try tree.write(CaseKeepingFileSystem.stored(swapFile), "a lane file\n")
        var capturer = LaneCapturer(root: tree.root.path, key: Stream.key, fileSystem: view)
        guard case .seeded = capturer.seed(tree.listing(["dir/x", "dir/y", swapFile])) else {
            Issue.record("the seed was refused")
            return
        }
        #expect(capturer.entries[swapFile] != nil)

        // `mv x Y; mv y X`, as the case-sensitive view shows it.
        try fm.moveItem(at: tree.url("dir/x"), to: tree.url(CaseKeepingFileSystem.stored("dir/Y")))
        try fm.moveItem(at: tree.url("dir/y"), to: tree.url(CaseKeepingFileSystem.stored("dir/X")))
        let capture = capturer.capture(tree.listing(["dir/X", "dir/Y", swapFile]))

        let parked = "dir/" + LaneCapturer.swapPrefix + "2"
        #expect(capture.ops == [
            .rename(from: "dir/y", to: parked), .rename(from: "dir/x", to: "dir/Y"), .rename(from: parked, to: "dir/X"),
        ])
    }
}
