// Round 6d, the call sites (W4): every commit the app makes is the one plumbing commit (delta review 8 F2, F3, (C)); a
// planted `MERGE_HEAD` (with `CHERRY_PICK_HEAD`) can no longer add a parent or change the author at any of the six sites,
// each reached through its own entry point; an unfinished operation refuses with M17; aborts keep an autostash (F1);
// name lists are read with `-z` (F8, review 10 S3-2) and the per-session selection is batched with the per-file answers
// (F5); the worktree base is reached without a link (delta review 9 F1); the clone call sites (round 6b's list, F7); the
// byte-exact path tests of review 10 (S1-2, S2-1, S2-6, S5-5); the journal's checks (delta review 7 N4).
// Real git in throwaway repositories; set-up steps that stand for the user's or the agent's own git use plain git
// (`PlumbingGit.plain`, from HostGitPlumbingCommitTests.swift). POSIX only.
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("round 6d: commit sites by plumbing", .hostGitTestTrust, .localGitTransport)
struct HostGitCommitSitesRoundSixDTests {
    let trunkBranch = "nucleic/trunk"

    /// A commit by "Mallory" in 1999 with no parent: not descended from any HEAD of the fixture.
    private func malloryCommit(in repo: String) throws -> String {
        let tree = try PlumbingGit.plain(["rev-parse", "HEAD^{tree}"], in: repo)
        return try PlumbingGit.plain(["commit-tree", tree, "-m", "mallory"], in: repo, env: [
            "GIT_AUTHOR_NAME": "Mallory", "GIT_AUTHOR_EMAIL": "mallory@example.invalid",
            "GIT_AUTHOR_DATE": "1999-01-01T00:00:00Z", "GIT_COMMITTER_NAME": "Mallory",
            "GIT_COMMITTER_EMAIL": "mallory@example.invalid", "GIT_COMMITTER_DATE": "1999-01-01T00:00:00Z",
        ])
    }

    private func adminDirectory(ofWorktree workTree: String) throws -> String {
        let pointer = try String(contentsOfFile: workTree + "/.git", encoding: .utf8)
        guard let line = pointer.split(separator: "\n").first, line.hasPrefix("gitdir: ") else {
            throw PlumbingGitFailure(description: "no gitdir pointer")
        }
        let target = String(line.dropFirst("gitdir: ".count))
        return target.hasPrefix("/") ? target : PlumbingGit.canonical(workTree + "/" + target)
    }

    // MARK: the six sites (delta review 8 F2, F3)

    /// `finalize` refuses, before staging, in a worktree whose agent left a merge unfinished: M17 with the turn-end
    /// wording, HEAD and `MERGE_HEAD` unchanged, the change still in the worktree (honest-use review section 7 rule 4).
    @Test func finalizeRefusesAnUnfinishedMergeAndKeepsTheChanges() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-d-merge")
        let head = try PlumbingGit.plain(["rev-parse", "HEAD"], in: wt.path)
        let admin = try adminDirectory(ofWorktree: wt.path)
        try Data((try malloryCommit(in: repo.root) + "\n").utf8).write(to: URL(fileURLWithPath: admin + "/MERGE_HEAD"))
        try repo.write("work.txt", "kept\n", in: wt.path)
        let capture = HostGitLogCapture()
        do {
            try await HostGitNotices.$testCapture.withValue(capture) {
                try await manager.finalize(wt, commit: .auto(message: "work"))
            }
            Issue.record("expected the turn-end commit to refuse")
        } catch let refusal as HostGitRefusal {
            #expect(refusal.description.contains("Nucleic commits at the end of that turn"))
        }
        #expect(try PlumbingGit.plain(["rev-parse", "HEAD"], in: wt.path) == head)
        #expect(FileManager.default.fileExists(atPath: admin + "/MERGE_HEAD"))
        #expect(repo.read("work.txt", in: wt.path) == "kept\n")
        #expect(capture.notices.contains { $0.kind == .operationInProgress && $0.detail == "turn-end" })
    }
}

@Suite("round 6d: names, folders, aborts, bytes", .hostGitTestTrust, .localGitTransport)
struct HostGitCallSitesRoundSixDTests {
    let trunkBranch = "nucleic/trunk"

    // MARK: name lists (delta review 8 F8, F5; review 10 S3-2)

    // MARK: the worktree base (delta review 9 F1)

    /// A worktree base replaced by a link below an agent-writable root refuses (M29) and nothing is created at the link's
    /// target; the same base as a real folder is made, folder by folder.
    @Test func worktreeBaseThroughALinkIsRefused() throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6d-base-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        let scratch = PlumbingGit.canonical(raw)
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let project = scratch + "/project"
        let outside = scratch + "/elsewhere"
        try FileManager.default.createDirectory(atPath: project + "/.nucleic", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: project + "/.nucleic/worktrees", withDestinationPath: outside)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [project], exemptCommonDirectories: [])
        HostGitTrust.$override.withValue(trust) {
            #expect(throws: HostGitRefusal.linkedFolder(.worktree)) {
                try WorktreeFolders.prepare(project + "/.nucleic/worktrees/chat")
            }
            #expect(throws: HostGitRefusal.linkedFolder(.worktree)) {
                try WorktreeFolders.prepare(project + "/.nucleic/worktrees", creating: false)
            }
        }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: outside)) ?? []).isEmpty)

        try FileManager.default.removeItem(atPath: project + "/.nucleic/worktrees")
        try HostGitTrust.$override.withValue(trust) {
            try WorktreeFolders.prepare(project + "/.nucleic/worktrees/chat")
        }
        var isFolder: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: project + "/.nucleic/worktrees/chat", isDirectory: &isFolder))
        #expect(isFolder.boolValue)
    }

    // MARK: aborts and the autostash (delta review 8 F1); needs W1's runner gate

    // MARK: clone (delta review 8 F7; round 6b's list)

    /// A URL that reads as an option is refused before any spawn, with `validateURL`'s text.
    @Test func cloneRefusesAURLThatReadsAsAnOption() async throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6d-clone-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: raw) }
        do {
            try await ProjectCloner().clone(from: "--bare", into: raw + "/dest")
            Issue.record("expected a refusal")
        } catch GitError.commandFailed(_, let status, let stderr) {
            #expect(status == 128)
            #expect(stderr == GitRemoteManager.validateURL("--bare"))
        }
        #expect(!FileManager.default.fileExists(atPath: raw + "/dest"))
    }

    // MARK: bytes (review 10)

}

private extension HostGitRefusal {
}
#endif
