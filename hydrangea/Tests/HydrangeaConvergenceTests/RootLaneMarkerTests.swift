import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaConvergence

/// B5 root lanes: phase 1's applied marker moves with the lane, so a replay after the lane
/// detaches neither backs lane-applied files up as local work nor replays an older pin over them.
@Suite("Root lane applied marker", .serialized, .localGitTransport)
struct RootLaneMarkerTests {
    private let writer = "origin-device"

    /// The origin's root checkout as a pin at `seq`, with its objects fetched into `holder`.
    private func snapshot(
        of origin: GitTestRepo, into holder: GitTestRepo, seq: UInt64, generation: UInt64 = 1
    ) async throws -> (HydrangeaMaterializationPin, HydrangeaPinnedCheckoutObjects) {
        let tip = try await origin.revParse("HEAD")
        let scratch = (origin.container as NSString).appendingPathComponent("scratch-\(seq).index")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let env = ["GIT_INDEX_FILE": scratch]
        try await origin.git.checked(["read-tree", "HEAD"], in: origin.root, env: env)
        try await origin.git.checked(["add", "-A"], in: origin.root, env: env)
        let wtTree = try await origin.git.checked(["write-tree"], in: origin.root, env: env)
        let idxTree = try await origin.git.checked(["write-tree"], in: origin.root)
        let wtCommit = try await origin.git.checked(
            ["commit-tree", wtTree, "-p", tip, "-m", "wt"], in: origin.root)
        let carrier = try await origin.git.checked(
            ["commit-tree", idxTree, "-p", wtCommit, "-m", "idx"], in: origin.root)
        try await origin.git.checked(["update-ref", "refs/test/carrier-\(seq)", carrier], in: origin.root)
        try await holder.git.checked(
            ["fetch", "--quiet", origin.root, "refs/test/carrier-\(seq):refs/test/carrier-\(seq)"],
            in: holder.root)
        let uuid = UUID()
        let history = HydrangeaPinnedHead(
            projectUUID: uuid, stream: .history, writerDeviceID: writer, manifestID: "h\(seq)",
            ownerGeneration: generation, snapshotSeq: seq)
        let root = HydrangeaPinnedHead(
            projectUUID: uuid, stream: .worktreeSnapshot, writerDeviceID: writer,
            manifestID: "r\(seq)", ownerGeneration: generation, snapshotSeq: seq)
        let pin = HydrangeaMaterializationPin(
            sourceDeviceID: writer, projectUUID: uuid, history: history, rootCheckout: root,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: tip)],
            headBranch: "main", headTipSHA: tip)
        return (pin, HydrangeaPinnedCheckoutObjects(
            branchTipSHA: tip, worktreeTreeSHA: wtTree, indexTreeSHA: idxTree))
    }

    private func holder(of origin: GitTestRepo) async throws -> GitTestRepo {
        let holder = try await GitTestRepo()
        try await holder.git.checked(
            ["fetch", "--quiet", origin.root, "main:refs/test/origin-main"], in: holder.root)
        try await holder.git.checked(["reset", "--hard", "refs/test/origin-main"], in: holder.root)
        return holder
    }

    private func backupRefs(_ repo: GitTestRepo) async throws -> [String] {
        try await repo.git.checked(
            ["for-each-ref", "--format=%(refname)", ProjectConvergenceFollower.backupRefPrefix],
            in: repo.root
        ).split(separator: "\n").map(String.init)
    }

    @Test("a pin older than the lane's state is skipped, not replayed over lane-applied edits")
    func olderPinIsSkipped() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }
        let follower = ProjectConvergenceFollower()

        // Pin 5: the origin edited README. Phase 1 replays it.
        try origin.write("README.md", "# five\n")
        let (pin5, objects5) = try await snapshot(of: origin, into: holder, seq: 5)
        let first = try await follower.follow(pin5, objects: objects5, repoPath: holder.root, followRoot: true)
        #expect(first.root == .replayed(backupRef: nil))

        // The root lane then applies later edits straight into the root: a changed file, a new
        // one and a removal. The marker follows them.
        try holder.write("README.md", "# six, from the lane\n")
        try holder.write("lane-new.txt", "new\n")
        try await follower.recordLaneApplied(
            writer: writer, repoPath: holder.root, floor: .init(generation: 1, seq: 5),
            touched: ["README.md": "d1", "lane-new.txt": "d2"])

        // The lane goes away. Pin 5 is older than what it applied: nothing is replayed, and the
        // lane's files are not backed up as if they were local work.
        let again = try await follower.follow(pin5, objects: objects5, repoPath: holder.root, followRoot: true)
        #expect(again.root == .supersededByLane)
        #expect(holder.read("README.md") == "# six, from the lane\n")
        #expect(holder.read("lane-new.txt") == "new\n")
        #expect(try await backupRefs(holder).isEmpty)

        // Pin 6 is newer: it replays, and the lane's own files still are not local work.
        try origin.write("README.md", "# six, from the lane\n")
        try origin.write("lane-new.txt", "new\n")
        try origin.write("later.txt", "later\n")
        let (pin6, objects6) = try await snapshot(of: origin, into: holder, seq: 6)
        let next = try await follower.follow(pin6, objects: objects6, repoPath: holder.root, followRoot: true)
        #expect(next.root == .replayed(backupRef: nil))
        #expect(holder.read("later.txt") == "later\n")
        #expect(try await backupRefs(holder).isEmpty)

        // Replaying it dropped the floor: the marker is the pin's own again.
        let settled = try await follower.follow(pin6, objects: objects6, repoPath: holder.root, followRoot: true)
        #expect(settled.root == .alreadyConverged)
    }

    @Test("without the marker, the same replay backs up the lane's files and steps the root back")
    func theHazardTheMarkerCloses() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }
        try origin.write("README.md", "# five\n")
        let (pin5, objects5) = try await snapshot(of: origin, into: holder, seq: 5)
        try holder.write("README.md", "# six, from the lane\n")
        let report = try await ProjectConvergenceFollower().follow(
            pin5, objects: objects5, repoPath: holder.root, followRoot: true)
        // What the closed hazard looks like: the older pin wins and the lane's edit is only a backup.
        guard case .replayed(let backup?) = report.root else {
            Issue.record("expected a replay with a backup, got \(report.root)")
            return
        }
        #expect(!backup.isEmpty)
        #expect(holder.read("README.md") == "# five\n")
    }

    @Test("local edits made on top of lane-applied files are still backed up by a newer pin")
    func localWorkOnTopOfTheLaneIsStillBackedUp() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }
        let follower = ProjectConvergenceFollower()
        try holder.write("lane-new.txt", "new\n")
        try await follower.recordLaneApplied(
            writer: writer, repoPath: holder.root, floor: .init(generation: 1, seq: 5),
            touched: ["lane-new.txt": "d"])
        // The user then edits another file here.
        try holder.write("mine.txt", "local\n")
        try origin.write("lane-new.txt", "new\n")
        try origin.write("elsewhere.txt", "x\n")
        let (pin6, objects6) = try await snapshot(of: origin, into: holder, seq: 6)
        let report = try await follower.follow(pin6, objects: objects6, repoPath: holder.root, followRoot: true)
        guard case .replayed(let backup?) = report.root else {
            Issue.record("expected a backup, got \(report.root)")
            return
        }
        let backedUp = try await holder.git.checked(["ls-tree", "-r", "--name-only", backup], in: holder.root)
        #expect(backedUp.contains("mine.txt"))
    }

    @Test("a full marker names the whole root, and a removal leaves it")
    func fullMarkerAndRemovals() async throws {
        let origin = try await GitTestRepo()
        defer { origin.cleanup() }
        let holder = try await holder(of: origin)
        defer { holder.cleanup() }
        let follower = ProjectConvergenceFollower()
        try holder.write("a.txt", "a\n")
        try holder.write("b.txt", "b\n")
        let moved = try await follower.recordLaneApplied(
            writer: writer, repoPath: holder.root, floor: .init(generation: 1, seq: 3), touched: nil)
        #expect(moved)
        let marker = ProjectConvergenceFollower.appliedRefPrefix + "origin-device"
        var names = try await holder.git.checked(["ls-tree", "-r", "--name-only", marker], in: holder.root)
        #expect(names.contains("a.txt") && names.contains("b.txt"))
        // The same state again moves nothing.
        let same = try await follower.recordLaneApplied(
            writer: writer, repoPath: holder.root, floor: .init(generation: 1, seq: 3), touched: nil)
        #expect(!same)
        try FileManager.default.removeItem(atPath: (holder.root as NSString).appendingPathComponent("b.txt"))
        try await follower.recordLaneApplied(
            writer: writer, repoPath: holder.root, floor: .init(generation: 1, seq: 4),
            touched: ["b.txt": nil])
        names = try await holder.git.checked(["ls-tree", "-r", "--name-only", marker], in: holder.root)
        #expect(names.contains("a.txt") && !names.contains("b.txt"))
    }

    @Test("a pin of a newer owner generation is never older than the floor")
    func generationsOrderBeforeSequences() {
        let floor = ProjectConvergenceFollower.LaneFloor(generation: 2, seq: 10)
        func head(_ generation: UInt64, _ seq: UInt64) -> HydrangeaPinnedHead {
            HydrangeaPinnedHead(
                projectUUID: UUID(), stream: .worktreeSnapshot, writerDeviceID: "w", manifestID: "m",
                ownerGeneration: generation, snapshotSeq: seq)
        }
        #expect(ProjectConvergenceFollower.pin(head(2, 10), isNoNewerThan: floor))
        #expect(ProjectConvergenceFollower.pin(head(1, 99), isNoNewerThan: floor))
        #expect(!ProjectConvergenceFollower.pin(head(2, 11), isNoNewerThan: floor))
        #expect(!ProjectConvergenceFollower.pin(head(3, 1), isNoNewerThan: floor))
    }
}
