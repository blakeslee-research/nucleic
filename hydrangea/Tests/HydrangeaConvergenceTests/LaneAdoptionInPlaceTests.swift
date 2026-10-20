import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// B6 slice 2 in `HydrangeaLaneAdoption`: a lane staged at the destination already is adopted in
/// place (nothing moves, there or back on abort), and a native file already at its placement byte
/// for byte is left alone, so a process holding it keeps the same file.
@Suite("Lane adoption in place", .serialized)
struct LaneAdoptionInPlaceTests {
    private typealias Stream = LaneOpStreamTests

    private static func journaledPair() async throws -> Stream.Pair {
        let base = try await Stream.pair()
        let laneBase = URL(fileURLWithPath: base.repo.container).appendingPathComponent("staged")
        let replica = LaneReplica(
            subject: Stream.subject, treeRoot: laneBase.appendingPathComponent("worktrees/s"),
            stateRoot: laneBase.appendingPathComponent("state"),
            cache: LaneChunkCache(directory: laneBase.appendingPathComponent("chunks")),
            options: LaneReplicaOptions(journal: true))
        var pair = Stream.Pair(
            repo: base.repo, publisher: base.publisher, replica: replica,
            laneRoot: laneBase.appendingPathComponent("worktrees/s"))
        Stream.pump(
            pair.publisher.attach(peer: "standby", request: Stream.request(cursor: nil), now: Stream.at),
            &pair)
        return pair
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

    private static func inode(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let number = attributes?[.systemFileNumber] as? NSNumber { return number.uint64Value }
        return attributes?[.systemFileNumber] as? UInt64
    }

    @Test func aLaneAtTheDestinationIsAdoptedInPlaceAndAnAbortLeavesItThere() async throws {
        var pair = try await Self.journaledPair()
        defer { pair.repo.cleanup() }
        let repo = pair.repo
        let base = try await repo.revParse("HEAD")
        try repo.write("step-1.txt", "one\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        let frames = pair.publisher.fence(
            stepIndex: 1, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0,
                sha256: "", stepIndex: 1),
            now: Stream.at)["standby"] ?? []
        Stream.pump(frames, &pair)
        let atCheckpoint = Self.files(pair.laneRoot)
        try repo.write("partial.txt", "half\n")
        Stream.pump(await Stream.publish(&pair), &pair)
        let tip = Self.files(pair.laneRoot)
        let directory = try #require(Self.inode(pair.laneRoot))

        let adoption = HydrangeaLaneAdoption()
        let adopted = try await adoption.adopt(HydrangeaLaneAdoption.Request(
            replica: pair.replica, repoPath: repo.root, destination: pair.laneRoot,
            branch: "nucleic/s", ownerDeviceID: "owner", worktreeName: "s"))
        #expect(adopted.inPlace)
        #expect(adopted.rolledBack)
        #expect(adopted.worktree.standardizedFileURL.path == pair.laneRoot.standardizedFileURL.path)
        #expect(Self.inode(pair.laneRoot) == directory)
        #expect(Self.files(pair.laneRoot) == atCheckpoint)
        #expect(try await repo.git.checked(["symbolic-ref", "HEAD"], in: pair.laneRoot.path)
            == "refs/heads/nucleic/s")
        #expect(try await repo.revParse("refs/heads/nucleic/s") == base)

        await adoption.abort(adopted, replica: pair.replica, repoPath: repo.root)
        #expect(FileManager.default.fileExists(atPath: pair.laneRoot.path))
        #expect(Self.inode(pair.laneRoot) == directory)
        #expect(Self.files(pair.laneRoot) == tip)
        let branch = try await repo.run(["rev-parse", "--verify", "-q", "refs/heads/nucleic/s"])
        #expect(!branch.ok)
    }

    @Test func aNativeFileAlreadyAtItsPlacementIsLeftAloneAndADifferentOneIsReplaced() async throws {
        var pair = try await Self.journaledPair()
        defer { pair.repo.cleanup() }
        let repo = pair.repo
        let nativeSource = pair.replica.stateRoot.appendingPathComponent("native/r.jsonl")
        try FileManager.default.createDirectory(
            at: nativeSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data("{\"type\":\"user\"}\n".utf8)
        try bytes.write(to: nativeSource)
        let placement = URL(fileURLWithPath: repo.container).appendingPathComponent("native/s.jsonl")
        try FileManager.default.createDirectory(
            at: placement.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: placement)
        let placed = try #require(Self.inode(placement))

        // Moved (not in place), at its tip: the identical copy at the placement stays as it is.
        let destination = URL(fileURLWithPath: repo.container).appendingPathComponent("moved/s")
        let adoption = HydrangeaLaneAdoption()
        let adopted = try await adoption.adopt(HydrangeaLaneAdoption.Request(
            replica: pair.replica, repoPath: repo.root, destination: destination,
            branch: "nucleic/s", ownerDeviceID: "owner", rollBackToCheckpoint: false,
            nativePlacement: placement, nativeRelativePath: "r.jsonl", worktreeName: "s"))
        #expect(!adopted.inPlace)
        #expect(adopted.nativeTranscript == placement)
        #expect(Self.inode(placement) == placed)
        #expect(FileManager.default.contents(atPath: placement.path) == bytes)
        await adoption.abort(adopted, replica: pair.replica, repoPath: repo.root)

        // A placement holding something else is replaced with the lane's copy.
        try Data("stale\n".utf8).write(to: placement)
        let again = try await adoption.adopt(HydrangeaLaneAdoption.Request(
            replica: pair.replica, repoPath: repo.root, destination: destination,
            branch: "nucleic/s", ownerDeviceID: "owner", rollBackToCheckpoint: false,
            nativePlacement: placement, nativeRelativePath: "r.jsonl", worktreeName: "s"))
        #expect(FileManager.default.contents(atPath: placement.path) == bytes)
        #expect(again.nativeTranscript == placement)
        await adoption.abort(again, replica: pair.replica, repoPath: repo.root)
    }
}
