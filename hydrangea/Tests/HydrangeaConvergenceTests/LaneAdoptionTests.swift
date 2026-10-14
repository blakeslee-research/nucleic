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

    @Test func theJournalKeepsTheFirstPreImagePerSegmentAndDropsAcceptedHistory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        let journal = LaneUndoJournal(directory: root.appendingPathComponent("undo"))
        func entry(_ text: String) -> LaneEntry {
            LaneEntry(kind: .file, size: UInt64(text.utf8.count),
                      digest: HydrangeaLaneKey.digest(Data(text.utf8)), chunks: ["c"])
        }
        try Data("v1".utf8).write(to: tree.appendingPathComponent("a"))
        journal.preserve("a", entry: entry("v1"), root: tree)
        try Data("v2".utf8).write(to: tree.appendingPathComponent("a"))
        journal.preserve("a", entry: entry("v2"), root: tree)    // same segment: ignored
        let second = journal.boundary()
        journal.preserve("a", entry: entry("v2"), root: tree)
        journal.preserve("b", entry: nil, root: tree)
        #expect(journal.records.count == 3)
        // Back to the start of the second segment: a was v2, b did not exist.
        let plan = journal.restorePlan(to: second)
        #expect(plan.map(\.path) == ["a", "b"])
        #expect(plan.first.flatMap { journal.bytes(of: $0) } == Data("v2".utf8))
        #expect(plan.last?.entry == nil)
        // Back to the very start: a was v1.
        #expect(journal.restorePlan(to: 0).first.flatMap { journal.bytes(of: $0) } == Data("v1".utf8))
        // Accepting the second segment's fence drops the first.
        journal.accept(segment: second)
        #expect(journal.records.allSatisfy { $0.segment >= second })
        // It survives a relaunch.
        let reopened = LaneUndoJournal(directory: root.appendingPathComponent("undo"))
        #expect(reopened.records == journal.records)
        #expect(reopened.segment == second)
    }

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

    @Test func aFenceAcceptedLateStillRollsBackOnlyWhatFollowedIt() async throws {
        var pair = try await Self.journaledPair()
        defer { pair.repo.cleanup() }
        try pair.repo.write("a.txt", "a1\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        // The fence waits on a transcript that has not arrived.
        let fence = pair.publisher.fence(
            stepIndex: 1, transcriptSeq: 5, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0,
                sha256: "", stepIndex: 1),
            now: Stream.at)["standby"] ?? []
        for frame in fence {
            _ = pair.replica.receive(frame, sealer: Stream.sealer) { ($0.transcriptSeq ?? 0) <= 0 }
        }
        #expect(pair.replica.state.checkpoint == nil)
        let atFence = Self.files(pair.laneRoot)
        // Ops after the fence apply before it is accepted.
        try pair.repo.write("a.txt", "a2\n")
        try pair.repo.write("b.txt", "b\n")
        for frame in await Stream.publish(&pair) {
            _ = pair.replica.receive(frame, sealer: Stream.sealer) { _ in false }
        }
        #expect(pair.replica.retryFences { _ in true }?.stepIndex == 1)
        _ = try #require(pair.replica.rollBack())
        #expect(Self.files(pair.laneRoot) == atFence)
    }

    // MARK: - Worktree

    @Test func attachingAWorktreeLeavesTheLanesFilesAlone() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let base = try await repo.revParse("HEAD")
        let lane = URL(fileURLWithPath: repo.container).appendingPathComponent("lanes/one")
        try FileManager.default.createDirectory(at: lane, withIntermediateDirectories: true)
        try repo.write("README.md", "# lane edit\n", in: lane.path)
        try repo.write("new.txt", "untracked\n", in: lane.path)
        let before = Self.files(lane)
        let worktree = LaneWorktree()
        #expect(!LaneWorktree.isAttached(lane))
        #expect(await worktree.attach(lane, repo: repo.root, base: base, name: "one"))
        #expect(LaneWorktree.isAttached(lane))
        #expect(Self.files(lane) == before)
        #expect(try await repo.revParse("HEAD", in: lane.path) == base)
        let status = try await repo.run(["status", "--porcelain"], in: lane.path).stdout
        #expect(status.split(separator: "\n").sorted() == [" M README.md", "?? new.txt"])
        // Moving it keeps git's link valid.
        let moved = URL(fileURLWithPath: repo.container).appendingPathComponent("moved/one")
        try worktree.move(lane, to: moved)
        #expect(try await repo.revParse("HEAD", in: moved.path) == base)
        let list = try await repo.git.checked(["worktree", "list", "--porcelain"], in: repo.root)
        #expect(list.contains(moved.standardizedFileURL.path))
        await worktree.remove(moved, repo: repo.root)
        #expect(!FileManager.default.fileExists(atPath: moved.path))
        // A base that is not here is refused, and the directory stays plain.
        let other = URL(fileURLWithPath: repo.container).appendingPathComponent("lanes/two")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        #expect(!(await worktree.attach(
            other, repo: repo.root, base: String(repeating: "a", count: 40), name: "two")))
        #expect(!LaneWorktree.isAttached(other))
    }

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

    @Test func theNativeTailAppendsAndResetsOnARewrite() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let location = HydrangeaNativeTranscriptLocation(
            url: file, backendSessionID: "b", relativePath: "r.jsonl")
        var tail = LaneNativeTail()
        #expect(tail.poll(location).isEmpty)                      // no file yet
        try Data("abc".utf8).write(to: file)
        #expect(tail.poll(location) == [.nativeAppend(
            backendSessionID: "b", relativePath: "r.jsonl", offset: 0, bytes: Data("abc".utf8))])
        try Data("abcdef".utf8).write(to: file)
        #expect(tail.poll(location) == [.nativeAppend(
            backendSessionID: "b", relativePath: "r.jsonl", offset: 3, bytes: Data("def".utf8))])
        #expect(tail.poll(location).isEmpty)
        try Data("xyzdefg".utf8).write(to: file)                  // replaced in place
        #expect(tail.poll(location) == [
            .nativeReset(backendSessionID: "b", relativePath: "r.jsonl"),
            .nativeAppend(
                backendSessionID: "b", relativePath: "r.jsonl", offset: 0,
                bytes: Data("xyzdefg".utf8)),
        ])
    }

    @Test func appliedWritesAndRemovalsAreNotStreamedBack() async throws {
        var pair = try await Stream.pair()
        defer { pair.repo.cleanup() }
        try pair.repo.write("applied.txt", "from another writer\n")
        try FileManager.default.removeItem(atPath: pair.repo.root + "/README.md")
        let touched: [String: String?] = [
            "applied.txt": HydrangeaLaneKey.digest(Data("from another writer\n".utf8)),
            "README.md": String?.none,
        ]
        pair.publisher.noteApplied(touched)
        let before = pair.publisher.cursor.opSeq
        let listing = await LaneCapturer.list(root: pair.repo.root)
        _ = pair.publisher.publish(listing, now: Stream.at)
        #expect(pair.publisher.cursor.opSeq == before)
        #expect(pair.publisher.capturer.entries["applied.txt"] != nil)
        #expect(pair.publisher.capturer.entries["README.md"] == nil)
        // A real edit after the echo still streams.
        try pair.repo.write("applied.txt", "edited here\n")
        _ = pair.publisher.publish(await LaneCapturer.list(root: pair.repo.root), now: Stream.at)
        #expect(pair.publisher.cursor.opSeq == before + 1)
    }

    @Test func aSealerOpensEveryGenerationItHoldsAndNoOther() throws {
        let one = HydrangeaLaneKey(projectKey: try .init(bytes: Data(repeating: 1, count: 32)))
        let two = HydrangeaLaneKey(
            projectKey: try .init(bytes: Data(repeating: 2, count: 32)), generation: 2)
        let batch = LaneBatch(ops: [LaneOpRecord(opSeq: 1, op: .delete(path: "x"))])
        let sealedOne = try LaneSealer(key: one).seal(batch)
        let sealedTwo = try LaneSealer(key: two).seal(batch)
        let follower = LaneSealer(key: two)
        #expect(follower.wireKeyGeneration == 2)
        #expect(throws: LaneBatchError.keyGeneration(frame: 1, held: 2)) {
            try follower.open(sealedOne, keyGeneration: nil)
        }
        let both = follower.adding(one)
        #expect(both.holds(generation: 1) && both.holds(generation: 2))
        #expect(try both.open(sealedOne, keyGeneration: nil) == batch)
        #expect(try both.open(sealedTwo, keyGeneration: 2) == batch)
        #expect(!both.holds(generation: 3))
    }
}
