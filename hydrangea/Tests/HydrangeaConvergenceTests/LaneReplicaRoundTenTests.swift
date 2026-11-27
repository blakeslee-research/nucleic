import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

private typealias R10Bench = LaneReplicaContainmentTests.Bench

/// A throwaway folder `nucleic-tests-r10-<8 hex>` under the temporary directory.
private func r10Scratch() throws -> URL {
    let hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-r10-\(hex)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// h3-sdk-fix-10 (R9-1 H3-D234, R9-7 H3-D237, P10-4 H3-D235): the lane replica after a failed undo, `LaneGitSeeder.export`'s
/// bound and the folder `LaneFolder` writes through. Made-up values only; every folder is under the test's own scratch
/// folder (the place a planted link points to included).
@Suite("Host git (SDK): round ten, the lane replica", .serialized)
struct LaneReplicaRoundTenTests {
    // MARK: R9-1: what the disk holds after a failed undo

    /// A rollback put the checkpoint's `f` back; then `f` became a folder holding a file, so the undo cannot put the
    /// tip's `f` back (a rename onto a folder fails, for root too). The undone state records, at `f`, the entry the
    /// ROLLBACK left (the checkpoint's: what the disk held before the folder), not the tip's, and names `f` as "not
    /// restored". Fails with the line `for (path, outcome) in left where outcome == .leftInPlace { state.entries[path] =
    /// rolledBack[path] }` deleted from `LaneReplica.undo` (the entry is the tip's).
    @Test(.timeLimit(.minutes(2)))
    func anUndoLeftInPlaceRecordsTheRolledBackEntry() throws {
        let bench = try R10Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        let (first, firstData) = LaneReplicaContainmentTests.write("f", "checkpoint\n")
        try bench.send([first], bytes: [firstData])
        let checkpointEntry = bench.replica.state.entries["f"]
        bench.fence()
        let (second, secondData) = LaneReplicaContainmentTests.write("f", "tip\n")
        try bench.send([second], bytes: [secondData])
        let tipEntry = bench.replica.state.entries["f"]
        #expect(checkpointEntry != nil)
        #expect(tipEntry != nil)
        #expect(tipEntry != checkpointEntry)

        let rollback = try #require(bench.replica.rollBack())
        #expect(rollback.restored.contains("f"))
        #expect(bench.replica.state.entries["f"] == checkpointEntry)
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("f"))
        try fm.createDirectory(atPath: bench.path("f"), withIntermediateDirectories: false)
        try Data("agent\n".utf8).write(to: URL(fileURLWithPath: bench.path("f/inner.txt")))

        bench.replica.undo(rollback)

        #expect(bench.replica.state.entries["f"] == checkpointEntry, "the state claims the tip where the disk lacks it")
        #expect(bench.replica.state.entries["f"] != tipEntry)
        #expect(bench.replica.state.partialPaths == ["f"])
        #expect(bench.replica.state.partialReasons["f"] == "not restored")
        #expect(fm.contents(atPath: bench.path("f/inner.txt")) == Data("agent\n".utf8))
    }

    /// As the test above, up to the failed undo: the state claims the checkpoint's `f` (the entry the rollback left) and
    /// names `f` "not restored", while the disk holds a folder. The folder is then removed by hand (the disk holds
    /// nothing at `f`), and a reset whose listing is the checkpoint's `f` arrives: the listing's entry equals the entry
    /// the state holds, but `f` is "not restored", so the reset writes it: the disk holds "checkpoint" and `f` leaves
    /// `partialPaths`. Fails with the line `if notRestored.contains(path) { return true }` deleted from `finishReset`'s
    /// `writes` filter (the reset sees an equal entry and skips `f`: the disk lacks it).
    @Test(.timeLimit(.minutes(2)))
    func aResetRewritesAPathNotRestored() throws {
        let bench = try R10Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        let (first, firstData) = LaneReplicaContainmentTests.write("f", "checkpoint\n")
        try bench.send([first], bytes: [firstData])
        let checkpointEntry = try #require(bench.replica.state.entries["f"])
        bench.fence()
        let (second, secondData) = LaneReplicaContainmentTests.write("f", "tip\n")
        try bench.send([second], bytes: [secondData])
        let rollback = try #require(bench.replica.rollBack())
        #expect(rollback.restored.contains("f"))
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("f"))
        try fm.createDirectory(atPath: bench.path("f"), withIntermediateDirectories: false)
        try Data("agent\n".utf8).write(to: URL(fileURLWithPath: bench.path("f/inner.txt")))
        bench.replica.undo(rollback)
        #expect(bench.replica.state.partialReasons["f"] == "not restored")
        #expect(bench.replica.state.entries["f"] == checkpointEntry)
        try fm.removeItem(atPath: bench.path("f"))
        #expect(!fm.fileExists(atPath: bench.path("f")))

        let receipt = try bench.reset(["f": checkpointEntry], bytes: [firstData])

        #expect(receipt.completedReset)
        #expect(
            fm.contents(atPath: bench.path("f")) == Data("checkpoint\n".utf8), "the reset skipped a path not restored")
        #expect(!bench.replica.state.partialPaths.contains("f"))
        #expect(bench.replica.state.partialReasons["f"] == nil)
        #expect(bench.replica.state.entries["f"] == checkpointEntry)
    }

    // MARK: R9-7: export is bounded by its entries' sizes

    /// `LaneGitSeeder.export` passes the entries' sizes plus 128 bytes each as the limit of git's output file. A
    /// repository holds a 64 KiB blob; an entry that names it with the size 10 is refused (the call returns false and
    /// leaves no file), and the same entry with the blob's true size is written. Fails with the `outputLimit:` argument
    /// dropped from `export` (the 16 GiB default writes the whole blob: the first call returns true).
    @Test(.timeLimit(.minutes(2)))
    func anExportLargerThanItsEntriesIsRefused() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try repo.write("big.bin", String(repeating: "0123456789abcdef", count: 4096))
        try await repo.git.checked(["add", "-A"], in: repo.root)
        try await repo.git.checked(["commit", "--allow-empty", "-q", "-m", "big"], in: repo.root)
        let oid = try await repo.revParse("HEAD:big.bin")
        let file = URL(fileURLWithPath: repo.container).appendingPathComponent("seed/out.blobs")
        let fm = FileManager.default

        let refused = await LaneGitSeeder.export(
            [LaneGitBlob(oid: oid, size: 10, paths: ["a"])], repo: repo.root, to: file, git: repo.git)
        #expect(refused == false)
        #expect(!fm.fileExists(atPath: file.path), "a refused export left its file")

        let honest = await LaneGitSeeder.export(
            [LaneGitBlob(oid: oid, size: 65536, paths: ["a"])], repo: repo.root, to: file, git: repo.git)
        #expect(honest)
        #expect(fm.fileExists(atPath: file.path))
        #expect((fm.contents(atPath: file.path)?.count ?? 0) >= 65536)
    }

    /// An EMPTY batch behaves as it did before the bound: git is given the one input line `\n`, prints its short
    /// `missing` line (a few bytes) and exits 0, and the export returns true and leaves that file. The bound of an empty
    /// batch is one object's header allowance, not 0 bytes. Fails with `blobs.isEmpty ? 128 :` deleted from `export`'s
    /// `outputLimit:` expression (the limit is 0, git's few bytes overflow it and the export returns false).
    @Test(.timeLimit(.minutes(2)))
    func anEmptyExportSucceedsAsItDidBeforeTheBound() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let file = URL(fileURLWithPath: repo.container).appendingPathComponent("seed/empty.blobs")
        let fm = FileManager.default

        let written = await LaneGitSeeder.export([], repo: repo.root, to: file, git: repo.git)

        #expect(written, "an empty batch was refused by the bound")
        #expect(fm.fileExists(atPath: file.path))
        #expect((fm.contents(atPath: file.path)?.count ?? 0) < 128)
    }

    // MARK: P10-4: LaneFolder writes only through its walk

    #if !os(Windows)
    /// A folder `R` holds a link `d` to a folder outside it. `writeFile`, `createSymbolicLink` and `removeItem` at a
    /// path below `d` each throw, and the outside folder is unchanged (no file, no link, no temp file, `x` still
    /// there). `writeFile("e/f", …)` makes `e` and writes `f` with the mode asked for, exactly (0644, then 0755, whatever
    /// the umask), leaving no temp file; a link planted at `R/e/f` is replaced as an object, and the file it pointed at
    /// is unchanged. `kind(at:)` says what stands where, a link as itself, nothing as nil, and refuses a path below a
    /// link. `removeItem` removes a folder with what is in it, and nothing there is not a failure. Fails with
    /// `LaneFolder.writeFile`'s body replaced by `try contents.write(to: root.appendingPathComponent(path))` (the write
    /// goes through `d`: the outside folder gains `f`).
    @Test(.timeLimit(.minutes(2)))
    func aLaneFolderWritesOnlyThroughItsWalk() throws {
        let scratch = try r10Scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fm = FileManager.default
        let outside = scratch.appendingPathComponent("outside")
        let root = scratch.appendingPathComponent("R")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("kept\n".utf8).write(to: outside.appendingPathComponent("x"))
        try Data("target\n".utf8).write(to: outside.appendingPathComponent("target.txt"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("d").path, withDestinationPath: outside.path)
        let before = LaneReplicaContainmentTests.snapshot(outside)
        let folder = LaneFolder(root: root, anchor: nil)

        #expect(throws: (any Error).self) {
            try folder.writeFile("d/f", contents: Data("planted\n".utf8), permissions: 0o644)
        }
        #expect(throws: (any Error).self) { try folder.createSymbolicLink("d/l", target: "elsewhere") }
        #expect(throws: (any Error).self) { try folder.removeItem("d/x") }
        #expect(LaneReplicaContainmentTests.snapshot(outside) == before, "something outside was changed")
        #expect(throws: (any Error).self) { _ = try folder.kind(at: "d/x") }
        #expect(try folder.kind(at: "d") == .symlink)

        try folder.writeFile("e/f", contents: Data("one\n".utf8), permissions: 0o644)
        try folder.writeFile("e/g", contents: Data("two\n".utf8), permissions: 0o755)
        func mode(_ name: String) -> Int {
            ((try? fm.attributesOfItem(atPath: root.appendingPathComponent(name).path))?[.posixPermissions] as? NSNumber)?
                .intValue ?? -1
        }
        #expect(mode("e/f") == 0o644)
        #expect(mode("e/g") == 0o755)
        #expect(fm.contents(atPath: root.appendingPathComponent("e/f").path) == Data("one\n".utf8))
        #expect(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("e").path).sorted() == ["f", "g"])
        #expect(try folder.kind(at: "e") == .directory)
        #expect(try folder.kind(at: "e/f") == .regular)
        #expect(try folder.kind(at: "e/missing") == nil)
        #expect(try folder.kind(at: "nothing/below") == nil)

        // A link planted where the file goes is replaced as an object; its target is not written.
        try fm.removeItem(atPath: root.appendingPathComponent("e/f").path)
        try fm.createSymbolicLink(
            atPath: root.appendingPathComponent("e/f").path,
            withDestinationPath: outside.appendingPathComponent("target.txt").path)
        try folder.writeFile("e/f", contents: Data("three\n".utf8), permissions: 0o644)
        let attributes = try fm.attributesOfItem(atPath: root.appendingPathComponent("e/f").path)
        #expect(attributes[.type] as? FileAttributeType == .typeRegular, "the link was written through")
        #expect(fm.contents(atPath: root.appendingPathComponent("e/f").path) == Data("three\n".utf8))
        #expect(fm.contents(atPath: outside.appendingPathComponent("target.txt").path) == Data("target\n".utf8))

        // A link is made as an object too, over a file, and removed as itself.
        try folder.createSymbolicLink("e/g", target: "f")
        #expect(try folder.kind(at: "e/g") == .symlink)
        #expect(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("e/g").path) == "f")
        try folder.removeItem("e/g")
        #expect(try folder.kind(at: "e/g") == nil)
        try folder.removeItem("e")
        #expect(try folder.kind(at: "e") == nil)
        try folder.removeItem("e")
        #expect(LaneReplicaContainmentTests.snapshot(outside) == before)
    }
    #endif
}

/// h3-sdk-fix-10 (INT7-GUARD, owner's answer Q-D): the follower's marker size guard. Real git, through the production
/// runner, in throwaway repositories (`GitTestRepo`); the planted markers are 128 KiB at most.
@Suite("Host git (SDK): round ten, the follower's marker guard", .serialized, .localGitTransport)
struct ProjectConvergenceFollowerRoundTenTests {
    private let writer = "origin-device"

    /// A marker commit with HEAD's tree and a message of `messageBytes` bytes (`a`), planted at `ref`.
    private func r10Marker(_ repo: GitTestRepo, messageBytes: Int, ref: String) async throws -> String {
        let head = try await repo.revParse("HEAD")
        let tree = try await repo.revParse("HEAD^{tree}")
        let file = (repo.container as NSString).appendingPathComponent("r10-message-\(messageBytes)")
        try Data(repeating: 0x61, count: messageBytes).write(to: URL(fileURLWithPath: file))
        let commit = try await repo.git.checked(["commit-tree", tree, "-p", head, "-F", file], in: repo.root)
        try await repo.git.checked(["update-ref", "--no-deref", ref, commit], in: repo.root)
        return commit
    }

    private func r10Size(_ repo: GitTestRepo, _ object: String) async throws -> Int {
        let text = try await repo.git.checked(["cat-file", "-s", object], in: repo.root)
        return try #require(Int(text))
    }

    /// A marker commit with a 128 KiB message is refused with `.repositoryStateTooLarge` before git inflates it (the
    /// guard reads the object's size from its header); the marker is not moved. An honest marker follows as before.
    /// Fails with the body of `ProjectConvergenceFollower.refuseHugeMarker` replaced by `return` (the call then fails
    /// later, with `.readOutputTooLarge` from `laneFloor`).
    @Test(.timeLimit(.minutes(2)))
    func aHugeMarkerIsRefusedBeforeItIsInflated() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let head = try await repo.revParse("HEAD")
        let tree = try await repo.revParse("HEAD^{tree}")
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer

        let huge = try await r10Marker(repo, messageBytes: 128 << 10, ref: markerRef)
        await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
            try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
        }
        #expect(try await repo.revParse(markerRef) == huge, "the refused call moved the marker")

        let honest = try await repo.git.checked(
            ["commit-tree", tree, "-p", head, "-m", "Nucleic convergence marker\n\nlane-floor=1.5"], in: repo.root)
        try await repo.git.checked(["update-ref", "--no-deref", markerRef, honest], in: repo.root)
        let moved = try await follower.recordLaneApplied(
            writer: writer, repoPath: repo.root, floor: .init(generation: 1, seq: 5))
        #expect(moved == false)
        #expect(try await repo.revParse(markerRef) == honest)
    }

    /// The boundary: a marker whose object is exactly 64 KiB (65536 bytes) is accepted by the guard, one byte more is
    /// refused. Fails with the guard's `(0...(64 << 10)).contains(size)` made `(0..<(64 << 10)).contains(size)`
    /// (the first marker is refused) or `(0...(65 << 10)).contains(size)` (the second is accepted).
    @Test(.timeLimit(.minutes(2)))
    func aMarkerOfExactly64KiBPassesAndOneByteMoreIsRefused() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer

        let probe = try await r10Marker(repo, messageBytes: 1000, ref: markerRef)
        let probeSize = try await r10Size(repo, probe)
        let exact = 1000 + (65536 - probeSize)
        let atLimit = try await r10Marker(repo, messageBytes: exact, ref: markerRef)
        let atLimitSize = try await r10Size(repo, atLimit)
        try #require(atLimitSize == 65536, "the object is \(atLimitSize) bytes")
        let moved = try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
        #expect(moved == false)
        #expect(try await repo.revParse(markerRef) == atLimit)

        let over = try await r10Marker(repo, messageBytes: exact + 1, ref: markerRef)
        let overSize = try await r10Size(repo, over)
        try #require(overSize == 65537, "the object is \(overSize) bytes")
        await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
            try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
        }
        #expect(try await repo.revParse(markerRef) == over)
    }

    /// The second line of defence stays proven: a marker commit that passes the guard (its object is about 40 KB) but
    /// whose message is longer once git writes it out (the commit says `encoding ISO-8859-1`, and 40000 bytes of
    /// U+00E9 become 80000 bytes of UTF-8 in `log --format=%B`) is still refused by `laneFloor`'s own 64 KiB limit,
    /// with `.readOutputTooLarge`. Fails with `outputLimit: 64 << 10` removed from `laneFloor` (the runner's default
    /// reads the 80 KB and the call returns false).
    @Test(.timeLimit(.minutes(2)))
    func aMarkerThatPassesTheGuardIsStillBoundByLaneFloorsOwnLimit() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let head = try await repo.revParse("HEAD")
        let tree = try await repo.revParse("HEAD^{tree}")
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer

        var object = Data(
            ("tree \(tree)\nparent \(head)\nauthor Hydrangea Test <test@hydrangea.invalid> 1700000000 +0000\n"
                + "committer Hydrangea Test <test@hydrangea.invalid> 1700000000 +0000\nencoding ISO-8859-1\n\n").utf8)
        object.append(Data(repeating: 0xE9, count: 40_000))
        object.append(0x0A)
        let file = (repo.container as NSString).appendingPathComponent("r10-latin1-commit")
        try object.write(to: URL(fileURLWithPath: file))
        let commit = try await repo.git.checked(["hash-object", "-t", "commit", "-w", file], in: repo.root)
        try await repo.git.checked(["update-ref", "--no-deref", markerRef, commit], in: repo.root)
        let commitSize = try await r10Size(repo, commit)
        try #require(commitSize < 65536, "the guard would refuse this marker (\(commitSize) bytes)")

        await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
            try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
        }
        #expect(try await repo.revParse(markerRef) == commit)
    }

    /// A pin that names `repo`'s own HEAD and trees: following it from a clean checkout of that repository reaches the
    /// root replay (`replayRoot`) and, finding nothing to replay, `recordApplied`.
    private func r10SelfPin(_ repo: GitTestRepo) async throws -> (HydrangeaMaterializationPin, HydrangeaPinnedCheckoutObjects) {
        let tip = try await repo.revParse("HEAD")
        let tree = try await repo.revParse("HEAD^{tree}")
        let uuid = UUID()
        let history = HydrangeaPinnedHead(
            projectUUID: uuid, stream: .history, writerDeviceID: writer, manifestID: "h1",
            ownerGeneration: 1, snapshotSeq: 1)
        let root = HydrangeaPinnedHead(
            projectUUID: uuid, stream: .worktreeSnapshot, writerDeviceID: writer, manifestID: "r1",
            ownerGeneration: 1, snapshotSeq: 1)
        let pin = HydrangeaMaterializationPin(
            sourceDeviceID: writer, projectUUID: uuid, history: history, rootCheckout: root,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: tip)],
            headBranch: "main", headTipSHA: tip)
        return (pin, HydrangeaPinnedCheckoutObjects(branchTipSHA: tip, worktreeTreeSHA: tree, indexTreeSHA: tree))
    }

    /// No marker yet is nothing to guard: the first follow of a fresh repository writes its first marker, at all three
    /// sites. (1) `recordLaneApplied` with a floor returns true and the marker ref then resolves to a commit whose tree is
    /// HEAD's. (2) In a second fresh repository `follow` with the root runs `replayRoot`, then `recordApplied`: the
    /// report is `.alreadyConverged` and the marker ref resolves too. Fails with the guard's call in
    /// `ProjectConvergenceFollower.refuseHugeMarker` replaced by `git.run(["cat-file", "-s", markerRef], in: rootPath,
    /// outputLimit: 64)` (git's error line for a missing ref is longer than 64 bytes: `.readOutputTooLarge` from every
    /// site; one edit of that one statement).
    @Test(.timeLimit(.minutes(2)))
    func aMissingMarkerIsNotRefusedByTheGuard() async throws {
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer
        let follower = ProjectConvergenceFollower()

        let lane = try await GitTestRepo()
        defer { lane.cleanup() }
        let laneTree = try await lane.revParse("HEAD^{tree}")
        #expect(try await lane.run(["rev-parse", "--verify", "-q", markerRef]).ok == false)
        let moved = try await follower.recordLaneApplied(
            writer: writer, repoPath: lane.root, floor: .init(generation: 1, seq: 1))
        #expect(moved, "the first marker was not written")
        #expect(try await lane.revParse("\(markerRef)^{tree}") == laneTree)

        let root = try await GitTestRepo()
        defer { root.cleanup() }
        let rootTree = try await root.revParse("HEAD^{tree}")
        let (pin, objects) = try await r10SelfPin(root)
        let report = try await follower.follow(pin, objects: objects, repoPath: root.root, followRoot: true)
        #expect(report.root == .alreadyConverged)
        #expect(try await root.revParse("\(markerRef)^{tree}") == rootTree, "the root replay wrote no marker")
    }

    /// A marker ref that names an ANNOTATED TAG on a commit with a 128 KiB message is refused with
    /// `.repositoryStateTooLarge` at `recordLaneApplied` and at the root replay, and the marker is not moved: the tag
    /// object is tiny (a size check of the ref's own object passes), so the guard must look at the TYPE. Fails with
    /// `marker.type == "commit", ` removed from the final `guard` of `refuseHugeMarker` (the tag's size passes, and
    /// `rev-parse <marker>^{tree}` then reads the huge commit: the calls return or fail some other way).
    @Test(.timeLimit(.minutes(2)))
    func aTaggedHugeMarkerIsRefused() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer

        let huge = try await r10Marker(repo, messageBytes: 128 << 10, ref: "refs/test/r10-huge")
        let tagText = "object \(huge)\ntype commit\ntag r10tag\n"
            + "tagger Hydrangea Test <test@hydrangea.invalid> 1700000000 +0000\n\nr10\n"
        let tagFile = (repo.container as NSString).appendingPathComponent("r10-tag-object")
        try Data(tagText.utf8).write(to: URL(fileURLWithPath: tagFile))
        let tag = try await repo.git.checked(["hash-object", "-t", "tag", "-w", tagFile], in: repo.root)
        try await repo.git.checked(["update-ref", "--no-deref", markerRef, tag], in: repo.root)
        let tagType = try await repo.git.checked(["cat-file", "-t", markerRef], in: repo.root)
        try #require(tagType == "tag")
        let tagSize = try await r10Size(repo, tag)
        let hugeSize = try await r10Size(repo, huge)
        try #require(tagSize < 1024, "the tag is \(tagSize) bytes")
        try #require(hugeSize > 65536, "the commit is \(hugeSize) bytes")

        await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
            try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
        }
        let (pin, objects) = try await r10SelfPin(repo)
        await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
            try await follower.follow(pin, objects: objects, repoPath: repo.root, followRoot: true)
        }
        #expect(try await repo.revParse(markerRef) == tag, "a refused call moved the marker")
    }

    /// A marker ref that names a tree or a blob (small objects, so only the TYPE can refuse them) is refused with
    /// `.repositoryStateTooLarge`; the follower only ever writes commits there. Fails with the same edit as the test
    /// above (`marker.type == "commit", ` removed from the final `guard` of `refuseHugeMarker`).
    @Test(.timeLimit(.minutes(2)))
    func aMarkerThatIsNotACommitIsRefused() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer
        let tree = try await repo.revParse("HEAD^{tree}")
        let blob = try await repo.revParse("HEAD:README.md")

        for (kind, object) in [("tree", tree), ("blob", blob)] {
            try await repo.git.checked(["update-ref", "--no-deref", markerRef, object], in: repo.root)
            await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge, "a \(kind) was accepted as a marker") {
                try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
            }
            #expect(try await repo.revParse(markerRef) == object, "a refused call moved the marker (\(kind))")
        }
    }

    /// A ref can exist BELOW the marker's name only while the marker itself does not (a ref and a folder of refs cannot
    /// share a name), and `for-each-ref <name>` lists the refs below it too. A ref `<marker>/below` on a 128 KiB commit
    /// is therefore listed for the guard's pattern, but it is not the marker: the guard ignores that line and does not
    /// refuse. (What follows is whatever the site did before the guard with no marker: here `update-ref` cannot make
    /// the marker where a folder of refs stands, a git failure; never `.repositoryStateTooLarge`.) Fails with
    /// `guard fields[0] == markerRef else { continue }` deleted from `refuseHugeMarker` (the sub-ref's 128 KiB commit is
    /// taken for the marker and refused).
    @Test(.timeLimit(.minutes(2)))
    func aRefBelowTheMarkersNameDoesNotConfuseTheGuard() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer
        let below = markerRef + "/below"
        let huge = try await r10Marker(repo, messageBytes: 128 << 10, ref: below)
        #expect(try await repo.revParse(below) == huge)
        #expect(try await repo.run(["rev-parse", "--verify", "-q", markerRef]).ok == false)

        var refusal: HostGitSDKRefusal?
        do {
            _ = try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
        } catch {
            refusal = error as? HostGitSDKRefusal
        }
        #expect(refusal != .repositoryStateTooLarge, "a ref below the marker's name was read as the marker")
        #expect(try await repo.revParse(below) == huge)
    }

    /// Row r10-fd-1 (RR4-1): the guard fails CLOSED when its own `for-each-ref` cannot answer. The marker names a commit
    /// with a 128 KiB message; `.git/packed-refs` (header line as git writes it, sorted) also lists `<oid> <marker>/x`
    /// where `.git/objects/aa/<38 hex>` is a file of garbage bytes. The ASSUMPTION about git is that it lists the ref
    /// below the marker's name and then dies on the object, so the test first runs the guard's own call through the
    /// runner and branches on what git really does:
    /// - the call exits non-zero (the plant works): `recordLaneApplied` must throw `.repositoryStateTooLarge` from the
    ///   guard's non-zero-exit refusal, never go on to read the marker (`laneFloor` would throw `.readOutputTooLarge`);
    /// - the call exits zero ("plant not effective on this git": git tolerates the plant): only the follow's refusal to
    ///   inflate the huge commit is asserted (the guard's size rule answers with the same error).
    /// In both branches the marker is not moved. Fails (in the first branch) with the guard's `guard result.ok else {
    /// throw HostGitSDKRefusal.repositoryStateTooLarge }` in `refuseHugeMarker` made `... else { return }`: the follow
    /// then reads the marker and throws `.readOutputTooLarge`, the wrong error. The second branch does not bite on that
    /// revert.
    @Test(.timeLimit(.minutes(2)))
    func aMarkerGuardGitCannotAnswerRefuses() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer
        let head = try await repo.revParse("HEAD")
        let huge = try await r10Marker(repo, messageBytes: 128 << 10, ref: markerRef)

        let planted = "aa" + String(repeating: "b", count: 38)
        let dotGit = (repo.root as NSString).appendingPathComponent(".git")
        let objectFolder = (dotGit as NSString).appendingPathComponent("objects/aa")
        try FileManager.default.createDirectory(atPath: objectFolder, withIntermediateDirectories: true)
        try Data("these bytes are not a git object".utf8).write(
            to: URL(fileURLWithPath: (objectFolder as NSString).appendingPathComponent(String(planted.dropFirst(2)))))
        let packed = "# pack-refs with: peeled fully-peeled sorted \n"
            + "\(head) refs/heads/main\n\(huge) \(markerRef)\n\(planted) \(markerRef)/x\n"
        try Data(packed.utf8).write(to: URL(fileURLWithPath: (dotGit as NSString).appendingPathComponent("packed-refs")))

        let probe = try await repo.run(
            ["for-each-ref", "--format=%(refname) %(objecttype) %(objectsize)", markerRef])
        if probe.ok {
            // Plant not effective on this git: the follow must still not inflate the huge commit.
            await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
                try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
            }
        } else {
            await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
                try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
            }
        }
        #expect(try await repo.revParse(markerRef) == huge, "the refused call moved the marker")
    }
}
