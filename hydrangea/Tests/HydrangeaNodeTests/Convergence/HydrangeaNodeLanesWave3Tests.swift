import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaMirror
import HydrangeaProtocol

@testable import HydrangeaNode

/// B5 wave 3 in the node: git-worktree lanes, the transcript and native file on the stream, the
/// mirror exclusion, coverage at a finished reset, promotion and its abort, the root-lane
/// follower and key generations, over the lane fake mesh on virtual time.
@Suite(.serialized, .localGitTransport) struct HydrangeaNodeLanesWave3Tests {
    private typealias Mesh = LaneTestMesh

    private func git(_ args: [String], in path: String) async throws -> String {
        try await GitRunner().checked(args, in: path).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A step's native cut with no bytes: it carries the step index, and the backend resumes from
    /// it, so a lane rolls back to it on promotion.
    static func cut(_ step: Int) -> NativeCut {
        NativeCut(
            backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0,
            sha256: "", stepIndex: step)
    }

    private func commit(_ path: String, _ message: String) async throws {
        _ = try await GitRunner().checked(["add", "-A"], in: path)
        _ = try await GitRunner().checked(
            ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", message], in: path)
    }

    // MARK: - Git-worktree lanes

    // MARK: - Transcript, mirror exclusion

    // MARK: - Native file

    @Test func nativeBytesStreamAndANativeCutIsAcceptedOnlyWithItsBytes() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("native.jsonl")
        let first = Data((0..<100).map { UInt8($0) })
        try first.write(to: native)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: native, backendSessionID: "backend-1", relativePath: "lane-chat.jsonl"),
            for: Mesh.session)
        await mesh.advance(0)
        await mesh.advance(1)
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        let copy = try #require(replica.nativeFile("lane-chat.jsonl"))
        #expect(FileManager.default.contents(atPath: copy.path) == first)

        var whole = first
        whole.append(Data(repeating: 7, count: 50))
        try whole.write(to: native)
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 3, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .claudeCode, backendSessionID: "backend-1",
                relativePath: "lane-chat.jsonl", byteLength: 150,
                sha256: HydrangeaLaneKey.digest(whole), stepIndex: 3))
        await mesh.settle()
        #expect(FileManager.default.contents(atPath: copy.path) == whole)
        #expect(replica.state.checkpoint?.stepIndex == 3)
        #expect(replica.state.checkpoint?.nativeCut?.byteLength == 150)

        // A cut whose digest the copy does not have is never accepted.
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 4, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .claudeCode, backendSessionID: "backend-1",
                relativePath: "lane-chat.jsonl", byteLength: 150,
                sha256: String(repeating: "0", count: 64), stepIndex: 4))
        await mesh.settle()
        #expect(replica.state.checkpoint?.stepIndex == 3)

        // Rewritten from scratch (a new backend session): reset, then the new bytes.
        let other = Data("{\"fresh\":true}\n".utf8)
        try other.write(to: native)
        await mesh.advance(1)
        #expect(FileManager.default.contents(atPath: copy.path) == other)
    }

    // MARK: - Coverage

    // MARK: - Promotion

    @Test func promotionRollsBackToTheCheckpointAdoptsTheLaneAndAnAbortPutsItBack() async throws {
        let mesh = try await Mesh.make(committed: true)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        await mesh.advance(0)
        let branchRef = "refs/heads/nucleic/lane-chat"
        let base = try await git(["rev-parse", "HEAD"], in: mesh.worktree)

        // Step 1 completes (a native cut, so the backend resumes from it).
        try mesh.write("step-1.txt", "one\n")
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0,
                sha256: "", stepIndex: 1))
        await mesh.settle()
        let atStep1 = Mesh.files(under: mesh.worktree)
        // Step 2 is half done when the owner dies: one new file, one edit, one removal.
        try mesh.write("partial.txt", "half\n")
        try mesh.write("README.md", "# edited mid-step\n")
        try mesh.remove("step-1.txt")
        await mesh.advance(2)
        #expect(await mesh.standbyMatchesOwner())
        let tip = Mesh.files(under: mesh.worktree)

        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        let lane = replica.treeRoot
        let destination = URL(fileURLWithPath: mesh.container).appendingPathComponent("adopted")
        let promoted = await mesh.standby.promote(
            Mesh.session, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/lane-chat", rollBackToCheckpoint: true, nativePlacement: nil)
        guard case .success(let promotion) = promoted else {
            Issue.record("not promoted: \(promoted)")
            return
        }
        #expect(promotion.adopted.rolledBack)
        #expect(promotion.adopted.cut?.stepIndex == 1)
        #expect(Mesh.files(under: destination.path) == atStep1)
        #expect(!FileManager.default.fileExists(atPath: lane.path))
        #expect(try await git(["symbolic-ref", "HEAD"], in: destination.path) == branchRef)
        #expect(try await git(["rev-parse", branchRef], in: repo) == base)
        // The index is HEAD's tree: step 1's file is untracked, nothing else differs.
        #expect(try await git(["status", "--porcelain"], in: destination.path) == "?? step-1.txt")

        // Frozen: the owner's next change does not reach it.
        try mesh.write("after.txt", "late\n")
        await mesh.advance(2)
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("after.txt").path))

        // The activation failed: everything goes back, and the lane follows again.
        await mesh.standby.finishPromotion(Mesh.session, committed: false)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(Mesh.files(under: lane.path) == tip)
        #expect(LaneWorktree.isAttached(lane))
        #expect((try? await git(["symbolic-ref", "-q", "HEAD"], in: lane.path)) == nil)
        #expect(try await git(["rev-parse", branchRef], in: repo) == base)
        await mesh.advance(1)
        await mesh.advance(2)
        #expect(await mesh.standbyMatchesOwner())

        // A diverged local branch is parked, and a committed promotion forgets the lane.
        let stray = try await git(
            ["-c", "user.name=t", "-c", "user.email=t@t", "commit-tree", "-m", "stray",
             "\(base)^{tree}", "-p", base], in: repo)
        _ = try await git(["update-ref", branchRef, stray], in: repo)
        let again = await mesh.standby.promote(
            Mesh.session, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/lane-chat", rollBackToCheckpoint: false, nativePlacement: nil)
        guard case .success(let second) = again else {
            Issue.record("not promoted again: \(again)")
            return
        }
        #expect(!second.adopted.rolledBack)
        #expect(Mesh.files(under: destination.path) == Mesh.files(under: mesh.worktree))
        let parked = "refs/nucleic/convergence/incoming/\(Mesh.ownerID)/nucleic/lane-chat"
        #expect(second.adopted.parkedRef == parked)
        #expect(try await git(["rev-parse", parked], in: repo) == stray)
        #expect(try await git(["rev-parse", branchRef], in: repo) == base)
        await mesh.standby.finishPromotion(Mesh.session, committed: true)
        #expect(await mesh.standby.replica(Mesh.subject) == nil)
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: - Root lanes

    // MARK: - Key generations

    // MARK: - The summary stamp

}

