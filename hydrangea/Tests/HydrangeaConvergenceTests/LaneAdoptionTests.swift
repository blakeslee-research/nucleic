import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// B5 wave 3 in the convergence target, against real git: the undo journal and rollback, a lane
/// attached as a git worktree without touching its files, adoption with its branch rules and
/// abort, the native-file tail, removal echoes, and the sealer's key generations.
@Suite("Lane adoption", .serialized)
struct LaneAdoptionTests {
    private typealias Stream = LaneOpStreamTests

    /// A publisher/replica pair whose replica keeps an undo journal, attached and reset.
    private static func journaledPair() async throws -> Stream.Pair {
        let base = try await Stream.pair()
        let laneBase = URL(fileURLWithPath: base.repo.container).appendingPathComponent("journaled")
        let replica = LaneReplica(
            subject: Stream.subject, treeRoot: laneBase.appendingPathComponent("tree"),
            stateRoot: laneBase.appendingPathComponent("state"),
            cache: LaneChunkCache(directory: laneBase.appendingPathComponent("chunks")),
            options: LaneReplicaOptions(journal: true))
        var pair = Stream.Pair(
            repo: base.repo, publisher: base.publisher, replica: replica,
            laneRoot: laneBase.appendingPathComponent("tree"))
        Stream.pump(
            pair.publisher.attach(peer: "standby", request: Stream.request(cursor: nil), now: Stream.at),
            &pair)
        return pair
    }

    private static func fence(_ pair: inout Stream.Pair, step: Int) {
        let frames = pair.publisher.fence(
            stepIndex: step, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0,
                sha256: "", stepIndex: step),
            now: Stream.at)["standby"] ?? []
        Stream.pump(frames, &pair)
    }

    private static func files(_ root: URL) -> [String: Data] {
        var result: [String: Data] = [:]
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: root.path) else { return result }
        while let next = enumerator.nextObject() as? String {
            if next == ".git" || next.hasPrefix(".git/") {
                enumerator.skipDescendants()
                continue
            }
            var directory: ObjCBool = false
            let full = root.appendingPathComponent(next).path
            guard fm.fileExists(atPath: full, isDirectory: &directory), !directory.boolValue
            else { continue }
            result[next] = fm.contents(atPath: full)
        }
        return result
    }

    // MARK: - Journal

    @Test func rollingBackRestoresTheCheckpointTreeExactlyAndUndoPutsTheTipBack() async throws {
        var pair = try await Self.journaledPair()
        defer { pair.repo.cleanup() }
        try pair.repo.write("step-1.txt", "one\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        Self.fence(&pair, step: 1)
        #expect(pair.replica.state.checkpoint?.stepIndex == 1)
        let atCheckpoint = Self.files(pair.laneRoot)
        let checkpointTree = pair.replica.treeID

        // Mid step 2: a write, an edit, a removal, and a rename.
        try pair.repo.write("partial.txt", "half\n")
        try pair.repo.write("README.md", "# changed\n")
        try FileManager.default.removeItem(atPath: pair.repo.root + "/step-1.txt")
        try pair.repo.write("dir/nested.txt", "deep\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        Stream.expectSameTree(pair)
        let tip = Self.files(pair.laneRoot)
        let tipTree = pair.replica.treeID
        #expect(tip != atCheckpoint)

        let rollback = try #require(pair.replica.rollBack())
        #expect(Self.files(pair.laneRoot) == atCheckpoint)
        #expect(pair.replica.treeID == checkpointTree)
        #expect(!FileManager.default.fileExists(atPath: pair.laneRoot.appendingPathComponent("dir").path))

        pair.replica.undo(rollback)
        #expect(Self.files(pair.laneRoot) == tip)
        #expect(pair.replica.treeID == tipTree)
    }

    // MARK: - Worktree

    // MARK: - Adoption

    @Test func adoptionMovesTheLaneAttachesTheBranchAndAbortRestoresEverything() async throws {
        var pair = try await Self.journaledPair()
        defer { pair.repo.cleanup() }
        let repo = pair.repo
        let base = try await repo.revParse("HEAD")
        try repo.write("step-1.txt", "one\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        Self.fence(&pair, step: 1)
        let atCheckpoint = Self.files(pair.laneRoot)
        try repo.write("partial.txt", "half\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        let tip = Self.files(pair.laneRoot)
        // The lane is still a plain directory: adoption attaches it.
        #expect(!LaneWorktree.isAttached(pair.laneRoot))
        // A stray local tip of the session branch, to be parked.
        _ = try await repo.git.checked(["branch", "nucleic/s", base], in: repo.root)
        let stray = try await repo.git.checked(
            ["commit-tree", "-m", "stray", "\(base)^{tree}", "-p", base], in: repo.root)
        _ = try await repo.git.checked(["update-ref", "refs/heads/nucleic/s", stray], in: repo.root)

        // The native copy, and where the backend wants it.
        let nativeSource = pair.replica.stateRoot.appendingPathComponent("native/r.jsonl")
        try FileManager.default.createDirectory(
            at: nativeSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("native-bytes".utf8).write(to: nativeSource)
        let placement = URL(fileURLWithPath: repo.container).appendingPathComponent("native/s.jsonl")

        let destination = URL(fileURLWithPath: repo.container).appendingPathComponent("worktrees/s")
        let adoption = HydrangeaLaneAdoption()
        let adopted = try await adoption.adopt(HydrangeaLaneAdoption.Request(
            replica: pair.replica, repoPath: repo.root, destination: destination,
            branch: "nucleic/s", ownerDeviceID: "owner", nativePlacement: placement,
            nativeRelativePath: "r.jsonl", worktreeName: "s"))
        #expect(adopted.rolledBack)
        #expect(Self.files(destination) == atCheckpoint)
        #expect(try await repo.git.checked(["symbolic-ref", "HEAD"], in: destination.path)
            == "refs/heads/nucleic/s")
        #expect(try await repo.revParse("refs/heads/nucleic/s") == base)
        #expect(adopted.parkedRef == "refs/nucleic/convergence/incoming/owner/nucleic/s")
        #expect(try await repo.revParse(adopted.parkedRef!) == stray)
        #expect(FileManager.default.contents(atPath: placement.path) == Data("native-bytes".utf8))

        await adoption.abort(adopted, replica: pair.replica, repoPath: repo.root)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!FileManager.default.fileExists(atPath: placement.path))
        #expect(Self.files(pair.laneRoot) == tip)
        #expect(!LaneWorktree.isAttached(pair.laneRoot))
        #expect(try await repo.revParse("refs/heads/nucleic/s") == stray)
        let parked = try await repo.run(["rev-parse", "--verify", "-q",
                                         "refs/nucleic/convergence/incoming/owner/nucleic/s"])
        #expect(!parked.ok)
        let list = try await repo.git.checked(["worktree", "list", "--porcelain"], in: repo.root)
        #expect(!list.contains(destination.path))
    }

    @Test func adoptionRefusesPartialPathsAndABranchCheckedOutElsewhere() async throws {
        var pair = try await Self.journaledPair()
        defer { pair.repo.cleanup() }
        let repo = pair.repo
        let destination = URL(fileURLWithPath: repo.container).appendingPathComponent("worktrees/s")
        let adoption = HydrangeaLaneAdoption()
        // The repository's own checkout holds `main`.
        do {
            _ = try await adoption.adopt(HydrangeaLaneAdoption.Request(
                replica: pair.replica, repoPath: repo.root, destination: destination,
                branch: "main", ownerDeviceID: "owner", worktreeName: "s"))
            Issue.record("adopted onto a branch checked out elsewhere")
        } catch let failure as HydrangeaLaneAdoption.Failure {
            guard case .branchCheckedOutElsewhere = failure else {
                Issue.record("unexpected \(failure)")
                return
            }
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))

        // A file over the size limit is a partial path: shards must restore the session.
        var capturer = pair.publisher.capturer
        capturer.maxFileBytes = 4
        var small = Stream.Pair(
            repo: repo,
            publisher: LanePublisher(
                subject: Stream.subject, writerDeviceID: "owner", ownerGeneration: 1,
                sealer: Stream.sealer, capturer: capturer, log: LaneOpLog(epoch: 300)),
            replica: pair.replica, laneRoot: pair.laneRoot)
        small.publisher.seed(await LaneCapturer.list(root: repo.root))
        Stream.pump(
            small.publisher.attach(peer: "standby", request: Stream.request(cursor: nil), now: Stream.at),
            &small)
        #expect(!pair.replica.state.partialPaths.isEmpty)
        do {
            _ = try await adoption.adopt(HydrangeaLaneAdoption.Request(
                replica: pair.replica, repoPath: repo.root, destination: destination,
                branch: "nucleic/s", ownerDeviceID: "owner", worktreeName: "s"))
            Issue.record("adopted a lane with partial paths")
        } catch let failure as HydrangeaLaneAdoption.Failure {
            guard case .partialPaths = failure else {
                Issue.record("unexpected \(failure)")
                return
            }
        }
    }

    // MARK: - Native tail, echoes, keys

}
