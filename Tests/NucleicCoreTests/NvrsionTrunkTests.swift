import Foundation
import Testing

@testable import NucleicCore

@Suite("NvrsionTrunk — real git on temp repos (NVRSION §2–3)")
struct NvrsionTrunkTests {
    let trunkBranch = "nucleic/trunk"

    /// Create a repo + ensure its trunk; returns (repo, trunk, trunkPath).
    func makeTrunk() async throws -> (GitTestRepo, NvrsionTrunk, String) {
        let repo = try await GitTestRepo()
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(
            root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        return (repo, trunk, trunkPath)
    }

    @Test func landsEditAsScopedCommitWithTrailer() async throws {
        let (repo, trunk, trunkPath) = try await makeTrunk()
        defer { repo.cleanup() }
        let session = SessionID.generate()

        // Agent "writes" a new file into the shared trunk dir; the host lands it.
        try repo.write("src/a.swift", "let a = 1\n", in: trunkPath)
        let before = try await repo.revParse("refs/heads/\(trunkBranch)")
        let result = await trunk.land(
            trunkPath: trunkPath, session: session, paths: ["src/a.swift"], message: "add a")

        guard case .landed = result else { Issue.record("expected .landed, got \(result)"); return }
        let after = try await repo.revParse("refs/heads/\(trunkBranch)")
        #expect(after != before)  // trunk advanced
        // The file is committed on the trunk branch...
        let names = try await repo.run(["show", "--name-only", "--format=", "HEAD"], in: trunkPath).stdout
        #expect(names.contains("src/a.swift"))
        // ...with the session attribution trailer (NVRSION §3).
        let body = try await repo.run(["log", "-1", "--format=%B", "HEAD"], in: trunkPath).stdout
        #expect(body.contains("Nucleic-Session: \(session.rawValue)"))
        // ...and Nucleic recorded as co-author (author/committer stay the human's git identity).
        #expect(body.contains(NvrsionTrunk.coauthorTrailer))
    }

    @Test func landIsPathScopedAndDoesNotSweepOtherSessionsFiles() async throws {
        let (repo, trunk, trunkPath) = try await makeTrunk()
        defer { repo.cleanup() }
        let a = SessionID.generate()
        let b = SessionID.generate()

        // Both sessions have in-flight writes in the one shared trunk dir at once.
        try repo.write("a.txt", "from A\n", in: trunkPath)
        try repo.write("b.txt", "from B\n", in: trunkPath)

        // A lands only a.txt — the commit must contain a.txt and NOT b.txt (b stays uncommitted).
        guard case .landed = await trunk.land(
            trunkPath: trunkPath, session: a, paths: ["a.txt"], message: "A") else {
            Issue.record("A land failed"); return
        }
        let firstNames = try await repo.run(["show", "--name-only", "--format=", "HEAD"], in: trunkPath).stdout
        #expect(firstNames.contains("a.txt"))
        #expect(!firstNames.contains("b.txt"))

        // B then lands b.txt as its own commit.
        guard case .landed = await trunk.land(
            trunkPath: trunkPath, session: b, paths: ["b.txt"], message: "B") else {
            Issue.record("B land failed"); return
        }
        let secondNames = try await repo.run(["show", "--name-only", "--format=", "HEAD"], in: trunkPath).stdout
        #expect(secondNames.contains("b.txt"))
        #expect(!secondNames.contains("a.txt"))
        // Both files now live in the trunk tree.
        #expect(repo.read("a.txt", in: trunkPath) == "from A\n")
        #expect(repo.read("b.txt", in: trunkPath) == "from B\n")
    }

    @Test func promoteSessionShipsOneChatAndLeavesSiblingsOnTrunk() async throws {
        let (repo, trunk, trunkPath) = try await makeTrunk()
        defer { repo.cleanup() }
        let a = SessionID.generate()
        let b = SessionID.generate()

        // Two chats land interleaved work on DISJOINT files (the common case): A edits a.txt twice,
        // B edits b.txt twice, in alternation — exactly the shared-trunk history per-session promote
        // must untangle by attribution trailer.
        try repo.write("a.txt", "a1\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: a, paths: ["a.txt"], message: "A1")
        try repo.write("b.txt", "b1\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: b, paths: ["b.txt"], message: "B1")
        try repo.write("a.txt", "a1\na2\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: a, paths: ["a.txt"], message: "A2")
        try repo.write("b.txt", "b1\nb2\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: b, paths: ["b.txt"], message: "B2")

        let baseBefore = try await repo.revParse("refs/heads/main")
        // Promote ONLY chat A — B is still "working".
        let result = await trunk.promoteSession(
            root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main",
            session: a, message: "promote A")
        guard case .promoted = result else { Issue.record("expected .promoted, got \(result)"); return }

        // Base advanced and carries A's *cumulative* work (its latest trunk content) and NOT B's.
        #expect(try await repo.revParse("refs/heads/main") != baseBefore)
        #expect(repo.read("a.txt", in: repo.root) == "a1\na2\n")
        #expect(repo.read("b.txt", in: repo.root) == nil)  // B's file never reached base
        // One commit, attributed to A and tagged as a promote (with the co-author trailer).
        let body = try await repo.run(["log", "-1", "--format=%B", "main"]).stdout
        #expect(body.contains("Nucleic-Promote: 1"))
        #expect(body.contains("Nucleic-Session: \(a.rawValue)"))
        #expect(body.contains(NvrsionTrunk.coauthorTrailer))

        // B's work is untouched — still on the trunk, ready to ship later.
        #expect(repo.read("b.txt", in: trunkPath) == "b1\nb2\n")
        // Re-promoting A is now a no-op (its files already match base), so it can't double-ship.
        #expect(await trunk.promoteSession(
            root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main",
            session: a, message: "promote A again") == .nothingToPromote)
        // And B can still be promoted independently afterwards.
        guard case .promoted = await trunk.promoteSession(
            root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main",
            session: b, message: "promote B") else {
            Issue.record("expected B to promote"); return
        }
        #expect(repo.read("b.txt", in: repo.root) == "b1\nb2\n")
    }

    @Test func promoteSessionDeclinesWhenBaseDivergedOutsideTheTrunk() async throws {
        let (repo, trunk, trunkPath) = try await makeTrunk()
        defer { repo.cleanup() }
        let a = SessionID.generate()

        // A lands an edit to f.txt on the trunk.
        try repo.write("f.txt", "L1\nfrom A\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: a, paths: ["f.txt"], message: "A")

        // Meanwhile the real branch grows a *different* f.txt — a hand commit made outside the trunk.
        // Overwriting it with the trunk's content would silently clobber that edit, so per-session
        // promote must decline, exactly like the whole-trunk promote's conflict guard.
        try repo.write("f.txt", "L1\nhand edit on base\n")
        try await repo.run(["add", "f.txt"])
        try await repo.run(["-c", "commit.gpgsign=false", "commit", "-m", "hand edit"])
        let baseBefore = try await repo.revParse("refs/heads/main")

        let result = await trunk.promoteSession(
            root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main",
            session: a, message: "promote A")
        guard case .conflicted(let files) = result else {
            Issue.record("expected .conflicted, got \(result)"); return
        }
        #expect(files == ["f.txt"])
        // Base is left exactly as it was (the hand edit survives) and nothing is staged or dirty.
        #expect(try await repo.revParse("refs/heads/main") == baseBefore)
        #expect(repo.read("f.txt", in: repo.root) == "L1\nhand edit on base\n")
        let dirty = try await repo.run(["status", "--porcelain", "--untracked-files=no"]).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(dirty.isEmpty)
    }

    @Test func recoverCommitsDirtyTrunkResidueOnLaunch() async throws {
        let (repo, trunk, trunkPath) = try await makeTrunk()
        defer { repo.cleanup() }

        // Simulate a crash mid-edit: a file written into the trunk but never committed.
        try repo.write("half.swift", "// written, never landed\n", in: trunkPath)
        let before = try await repo.revParse("refs/heads/\(trunkBranch)")

        await trunk.recover(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")

        // The residue is now committed (a recovery commit), so the trunk is clean.
        let status = try await repo.run(["status", "--porcelain"], in: trunkPath).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(status.isEmpty)
        let after = try await repo.revParse("refs/heads/\(trunkBranch)")
        #expect(after != before)
        let body = try await repo.run(["log", "-1", "--format=%B", "HEAD"], in: trunkPath).stdout
        #expect(body.contains("recovered uncommitted work"))
        #expect(body.contains("Nucleic-Recovery: 1"))
        #expect(body.contains(NvrsionTrunk.coauthorTrailer))

        // Idempotent: a second recovery on a clean trunk commits nothing.
        await trunk.recover(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        #expect(try await repo.revParse("refs/heads/\(trunkBranch)") == after)
    }

    // MARK: Trunk never left mid-merge (the "cannot do a partial commit during a merge" wedge)

    // MARK: promoteSessionToBranch (PR ship path)

}

// MARK: - The batched blob lookup (integration round 4a, performance)

@Suite("NvrsionTrunk: the batched blob lookup answers as the per-path one")
struct NvrsionBlobLookupBatchTests {
}
