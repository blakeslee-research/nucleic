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

    /// Runs `body` with a runner hook that plants `MERGE_HEAD` and `CHERRY_PICK_HEAD` naming `planted` into every git
    /// directory `gitDirectories` answers, right before the app spawns `commit-tree` or `commit`: after the plumbing
    /// commit's look, before the commit object is made (and, on code before round 6d, right before the porcelain
    /// `commit` read them). Idempotent, so it needs no state. Round 6e (review B2), changed on purpose: the squash and
    /// the promotions now write their tree BEFORE the commit's look (inside the checked-index wrapper, or on a scratch
    /// index), so planting at `write-tree` would plant before the look and test the refusal instead; `commit-tree` is the
    /// moment this test means.
    private func plantingBeforeTheCommit<T: Sendable>(
        _ planted: String, into gitDirectories: @escaping @Sendable () -> [String], _ body: () async throws -> T
    ) async rethrows -> T {
        try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue({ verb in
            guard verb == "commit-tree" || verb == "commit" else { return }
            for directory in gitDirectories() {
                for name in ["MERGE_HEAD", "CHERRY_PICK_HEAD"]
                where !FileManager.default.fileExists(atPath: directory + "/" + name) {
                    try? Data((planted + "\n").utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
                }
            }
        }) {
            try await body()
        }
    }

    /// The parents and the author name of `ref`.
    private func shape(_ ref: String, in repo: String) throws -> (parents: [String], author: String) {
        let line = try PlumbingGit.plain(["log", "-1", "--format=%P%x09%an", ref], in: repo)
        let halves = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        return (halves.first.map { $0.split(separator: " ").map(String.init) } ?? [], halves.count > 1 ? String(halves[1]) : "")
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

    /// Site 1, `finalize(.auto)` (turn end): the planted state is ignored; one parent, the app's author.
    @Test func finalizeIgnoresAPlantedMergeHead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-d-one")
        let before = try PlumbingGit.plain(["rev-parse", "HEAD"], in: wt.path)
        let mallory = try malloryCommit(in: repo.root)
        let admin = try adminDirectory(ofWorktree: wt.path)
        try repo.write("work.txt", "w\n", in: wt.path)
        try await plantingBeforeTheCommit(mallory, into: { [admin] }) {
            try await manager.finalize(wt, commit: .auto(message: "work"))
        }
        let after = try shape("HEAD", in: wt.path)
        #expect(after.parents == [before])
        #expect(after.author != "Mallory")
    }

    /// Site 2, `finalizeForShip`.
    @Test func finalizeForShipIgnoresAPlantedMergeHead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-d-two")
        let before = try PlumbingGit.plain(["rev-parse", "HEAD"], in: wt.path)
        let mallory = try malloryCommit(in: repo.root)
        let admin = try adminDirectory(ofWorktree: wt.path)
        try repo.write("ship.txt", "s\n", in: wt.path)
        try await plantingBeforeTheCommit(mallory, into: { [admin] }) {
            _ = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        }
        let after = try shape("HEAD", in: wt.path)
        #expect(after.parents == [before])
        #expect(after.author != "Mallory")
    }

    /// Site 3, `commitStaged` as the transfer and hand-off snapshots reach it (`finalize` under the `.snapshot`
    /// occasion): planted after the look it changes nothing; planted before, the snapshot refuses with M17's snapshot
    /// wording and the change stays uncommitted.
    @Test func snapshotCommitIgnoresOrRefusesAPlantedMergeHead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-d-three")
        let before = try PlumbingGit.plain(["rev-parse", "HEAD"], in: wt.path)
        let mallory = try malloryCommit(in: repo.root)
        let admin = try adminDirectory(ofWorktree: wt.path)
        try repo.write("snap.txt", "1\n", in: wt.path)
        try await GitWorktreeManager.$commitOccasion.withValue(.snapshot) {
            try await plantingBeforeTheCommit(mallory, into: { [admin] }) {
                try await manager.finalize(wt, commit: .auto(message: "nucleic: transfer snapshot"))
            }
        }
        let after = try shape("HEAD", in: wt.path)
        #expect(after.parents == [before])
        #expect(after.author != "Mallory")

        // Planted before the call: the refusal, with the snapshot's closing words, and nothing committed.
        let head = try PlumbingGit.plain(["rev-parse", "HEAD"], in: wt.path)
        try repo.write("snap.txt", "2\n", in: wt.path)
        do {
            try await GitWorktreeManager.$commitOccasion.withValue(.snapshot) {
                try await manager.finalize(wt, commit: .auto(message: "nucleic: transfer snapshot"))
            }
            Issue.record("expected the snapshot to refuse")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .operationInProgress(.merge, occasion: .snapshot, repositoryHash: refusal.hashForTest))
            #expect(refusal.description.contains("try again"))
        }
        #expect(try PlumbingGit.plain(["rev-parse", "HEAD"], in: wt.path) == head)
        #expect(repo.read("snap.txt", in: wt.path) == "2\n")
    }

    /// Site 4, `integrate(.squash)`'s commit in the target checkout; SQUASH_MSG is gone afterwards (porcelain removed it).
    @Test func squashIntegrationIgnoresAPlantedMergeHead() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-d-four")
        try repo.write("feature.txt", "f\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "feature"))
        let base = try PlumbingGit.plain(["rev-parse", "main"], in: repo.root)
        let mallory = try malloryCommit(in: repo.root)
        let gitDirectory = repo.root + "/.git"
        let result = try await plantingBeforeTheCommit(mallory, into: { [gitDirectory] }) {
            try await manager.integrate(wt, in: repo.project(), into: "main", strategy: .squash)
        }
        guard case .clean = result else {
            Issue.record("expected a clean squash, got \(result)")
            return
        }
        let after = try shape("main", in: repo.root)
        #expect(after.parents == [base])
        #expect(after.author != "Mallory")
        #expect(!FileManager.default.fileExists(atPath: gitDirectory + "/SQUASH_MSG"))
    }

    /// Sites 5 and 6, the promotion commits: `promote` (`trunkPromotionBody`) and `promoteSession` (`commitSessionFiles`),
    /// in the private worktree `<C>/worktrees/gop-…`, whose admin directory an agent writes.
    @Test(arguments: [false, true])
    func promotionCommitsIgnoreAPlantedMergeHead(perSession: Bool) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let session = SessionID.generate()
        try repo.write("a.txt", "a\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: session, paths: ["a.txt"], message: "A")
        let base = try PlumbingGit.plain(["rev-parse", "main"], in: repo.root)
        let mallory = try malloryCommit(in: repo.root)
        let registry = repo.root + "/.git/worktrees"
        // Integration round 5a (class T): since round 6e (E-fd; wiring item 8) git names the administrative entry `-`,
        // `-1`, …, no longer `gop-…`; the promotion's entry is the one whose back-link names a folder below
        // `<root>/.nucleic/promotions/` (the filter on `gop-` found nothing, and nothing was planted).
        let promotionAdmins: @Sendable () -> [String] = {
            ((try? FileManager.default.contentsOfDirectory(atPath: registry)) ?? []).filter { name in
                let back = (try? String(contentsOfFile: registry + "/" + name + "/gitdir", encoding: .utf8)) ?? ""
                return back.contains("/.nucleic/promotions/")
            }.map { registry + "/" + $0 }
        }
        let branch = trunkBranch
        let result = await plantingBeforeTheCommit(mallory, into: promotionAdmins) { () async -> NvrPromoteResult in
            if perSession {
                return await trunk.promoteSession(
                    root: repo.root, trunkPath: trunkPath, trunkBranch: branch, base: "main", session: session,
                    message: "promote A")
            }
            return await trunk.promote(
                root: repo.root, trunkPath: trunkPath, trunkBranch: branch, base: "main", message: "promote")
        }
        guard case .promoted = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        let after = try shape("main", in: repo.root)
        #expect(after.parents == [base])
        #expect(after.author != "Mallory")
    }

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

    /// A file whose path holds a tab or a line feed is judged by its real name: without `-z` git quoted it
    /// (`"tab\there/debug.log"`), so `ShipExclusion` never saw `.log` and the file shipped.
    @Test func finalizeForShipKeepsOutANameGitWouldQuote() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-d-names")
        try repo.write("tab\there/debug.log", "log\n", in: wt.path)
        try repo.write("new\nline.log", "log\n", in: wt.path)
        try repo.write("keep.txt", "k\n", in: wt.path)
        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == ["tab\there/debug.log", "new\nline.log"])
        let tracked = try PlumbingGit.plain(["ls-files", "-z"], in: wt.path)
        #expect(tracked.contains("keep.txt"))
        #expect(!tracked.contains("debug.log"))
        #expect(!tracked.contains("line.log"))
    }

    /// `unmergedFiles` lists a name with a tab and a non-ASCII name as themselves (before: C-quoted).
    @Test func unmergedFilesListsNamesAsThemselves() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "six-d-unmerged")
        try repo.write("a\tb.txt", "1\n", in: wt.path)
        try repo.write("caf\u{E9}.txt", "1\n", in: wt.path)
        let files = try await manager.unmergedFiles(of: wt, into: "main")
        #expect(files.contains("a\tb.txt"))
        #expect(files.contains { HostPathBytes.same($0, "caf\u{E9}.txt") })
    }

    /// F5: the batched ownership, divergence and presence answers equal the per-file ones for a mixed set (ASCII,
    /// NFC and NFD spellings of one name, a `*`, a space, brackets, a folder, a file changed before a merge into the trunk,
    /// a file only the base changed, a file no chat touched), and the per-file queries take names literally.
    @Test func batchedSelectionEqualsThePerFileAnswers() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let s1 = "s-one", s2 = "s-two"
        try PlumbingGit.plain(["checkout", "-q", "-b", trunkBranch], in: root)
        let names = ["a.txt", "caf\u{E9}.txt", "cafe\u{301}.txt", "*", "sp ace.txt", "glob[1].txt", "dir/x.txt",
                     "early.txt"]
        try repo.write("early.txt", "1\n")
        try PlumbingGit.plain(["add", "-A"], in: root)
        try PlumbingGit.plain(["commit", "-q", "-m", "early", "-m", "Nucleic-Session: \(s1)"], in: root)
        // A merge of the base into the trunk (the resync), with a base-only change.
        try PlumbingGit.plain(["checkout", "-q", "main"], in: root)
        try repo.write("base-only.txt", "b\n")
        try PlumbingGit.plain(["add", "-A"], in: root)
        try PlumbingGit.plain(["commit", "-q", "-m", "base"], in: root)
        try PlumbingGit.plain(["checkout", "-q", trunkBranch], in: root)
        try PlumbingGit.plain(["merge", "-q", "--no-edit", "main"], in: root)
        for (index, name) in names.dropLast().enumerated() {
            try repo.write(name, "\(index)\n")
            try PlumbingGit.plain(["add", "--", name], in: root, env: ["GIT_LITERAL_PATHSPECS": "1"])
            try PlumbingGit.plain(
                ["commit", "-q", "-m", "edit", "-m", "Nucleic-Session: \(index.isMultiple(of: 2) ? s1 : s2)"], in: root)
        }
        try PlumbingGit.plain(["checkout", "-q", "main"], in: root)
        let paths = names + ["base-only.txt", "untouched.txt", "README.md"]
        let trunk = NvrsionTrunk()

        let batchedOwners = await trunk.sessionFileOwners(trunkBranch: trunkBranch, paths: paths, in: root)
        for path in paths {
            let single = await trunk.sessionFileOwner(trunkBranch: trunkBranch, path: path, in: root)
            #expect(batchedOwners[HostPathBytes.PathKey(path)] == single, "owners of \(path)")
        }
        #expect(batchedOwners[HostPathBytes.PathKey("*")] == [s2])  // literal: `*` is that file only

        let mergeBase = try PlumbingGit.plain(["merge-base", "main", trunkBranch], in: root)
        let diverged = await trunk.divergedFiles(from: mergeBase, to: "main", paths: paths, in: root)
        for path in paths {
            let single = await trunk.divergedFile(from: mergeBase, to: "main", path: path, in: root)
            #expect(diverged.contains(HostPathBytes.PathKey(path)) == single, "divergence of \(path)")
        }
        let present = await trunk.presentFiles(in: trunkBranch, paths: paths + ["dir"], at: root)
        for path in paths + ["dir"] {
            let single = await trunk.presentFile(in: trunkBranch, path: path, at: root)
            #expect(present.contains(HostPathBytes.PathKey(path)) == single, "presence of \(path)")
        }
    }

    /// The `-z` parsers: a rename's counts go to the new path; a path holding a tab is kept whole.
    @Test func zParsersKeepNamesWhole() throws {
        let numstat = "1\t2\ta\tb.txt\0" + "3\t4\t\0old.txt\0new.txt\0" + "-\t-\tbin\0"
        let counts = try GitWorktreeManager.parseNumstatZ(numstat)
        #expect(counts[HostPathBytes.PathKey("a\tb.txt")]?.added == 1)
        #expect(counts[HostPathBytes.PathKey("new.txt")]?.removed == 4)
        #expect(counts[HostPathBytes.PathKey("bin")]?.added == 0)
        let status = try GitWorktreeManager.parseNameStatusZ("M\0a\tb.txt\0R100\0old\0new\0D\0gone\0")
        #expect(status.map(\.path) == ["a\tb.txt", "new", "gone"])
        #expect(status[1].oldPath == "old")
        // Round 6e (review B4), changed on purpose: a name holding U+FFFD is valid UTF-8 and an ordinary name; only bytes
        // that are not UTF-8 are refused (by the refusing form) or set aside.
        #expect(try GitNameList.split("a\u{FFFD}b\0", command: "x") == ["a\u{FFFD}b"])
        #expect(throws: GitNameList.NotUTF8.self) { try GitNameList.split(bytes: [0x61, 0xFF, 0x00], command: "x") }
    }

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

    /// Launch recovery meets a trunk mid-merge whose git directory holds an autostash. Round 6e (review B5), changed on
    /// purpose: the trunk is the app's own worktree, so recovery ENDS the merge with `reset --merge`: `MERGE_HEAD` is
    /// gone, nothing of the planted stash reached the work tree or the index, the stash is stored in the stash list (as
    /// `autostash`), not applied, and nothing is committed; a second run changes nothing more. Before: the merge was left
    /// and every landing stayed blocked across launches.
    @Test func recoveryLeavesAMergeWithAnAutostash() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        try repo.write("planted.txt", "planted\n", in: trunkPath)
        try PlumbingGit.plain(["add", "planted.txt"], in: trunkPath)
        let stash = try PlumbingGit.plain(["stash", "create"], in: trunkPath)
        try PlumbingGit.plain(["rm", "-q", "--cached", "planted.txt"], in: trunkPath)
        try FileManager.default.removeItem(atPath: trunkPath + "/planted.txt")
        try repo.write("f.txt", "trunk\n", in: trunkPath)
        try PlumbingGit.plain(["add", "f.txt"], in: trunkPath)
        try PlumbingGit.plain(["commit", "-q", "-m", "trunk"], in: trunkPath)
        try repo.write("f.txt", "main\n")
        try PlumbingGit.plain(["add", "f.txt"], in: repo.root)
        try PlumbingGit.plain(["commit", "-q", "-m", "main"], in: repo.root)
        #expect(PlumbingGit.status(["merge", "main"], in: trunkPath) == 1)
        let pointer = try String(contentsOfFile: trunkPath + "/.git", encoding: .utf8)
        let admin = String(pointer.split(separator: "\n")[0].dropFirst("gitdir: ".count))
        try Data((stash + "\n").utf8).write(to: URL(fileURLWithPath: admin + "/MERGE_AUTOSTASH"))
        let head = try PlumbingGit.plain(["rev-parse", "HEAD"], in: trunkPath)
        for _ in 0..<2 {
            await trunk.recover(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
            #expect(!FileManager.default.fileExists(atPath: admin + "/MERGE_HEAD"))
            #expect(!FileManager.default.fileExists(atPath: trunkPath + "/planted.txt"))
            #expect(try PlumbingGit.plain(["ls-files", "--", "planted.txt"], in: trunkPath).isEmpty)
            #expect(try PlumbingGit.plain(["rev-parse", "HEAD"], in: trunkPath) == head)
            #expect(try PlumbingGit.plain(["status", "--porcelain", "--untracked-files=no"], in: trunkPath).isEmpty)
        }
        // Stored, not applied: the stash list holds the planted commit once, as `autostash`.
        let stored = try PlumbingGit.plain(["log", "-g", "--format=%H %gs", "refs/stash"], in: trunkPath)
        #expect(stored == stash + " autostash")
    }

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

    /// An upstream URL from the local source's config that `validateURL` refuses is no upstream: the clone's `origin` is
    /// removed (before: `remote set-url origin -x` failed, and `origin` kept naming the local source).
    @Test func adoptUpstreamIgnoresAnUpstreamThatReadsAsAnOption() async throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6d-adopt-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        let scratch = PlumbingGit.canonical(raw)
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = scratch + "/source"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try PlumbingGit.plain(["init", "-q", "-b", "main"], in: source)
        try PlumbingGit.plain(["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q",
                               "--allow-empty", "-m", "x"], in: source)
        try PlumbingGit.plain(["config", "remote.origin.url", "-x"], in: source)
        try PlumbingGit.plain(["clone", "-q", source, scratch + "/clone"], in: scratch)
        await ProjectCloner().adoptUpstreamRemote(fromLocalSource: source, into: scratch + "/clone")
        #expect(PlumbingGit.status(["remote", "get-url", "origin"], in: scratch + "/clone") != 0)
    }

    // MARK: bytes (review 10)

    /// S5-5: a name whose first byte is `-` is refused, though its first `Character` is `-\u{301}`; N4: `~x` is not an
    /// absolute path.
    @Test func journalChecksAreByBytes() {
        #expect(!GitOperationRecordCheck.isBranchName("-\u{301}x"))
        #expect(!GitOperationRecordCheck.isBranchName("a/.\u{301}x"))
        #expect(GitOperationRecordCheck.isBranchName("feature/caf\u{E9}"))
        #expect(!GitOperationRecordCheck.isHeadsRef("refs/heads/-\u{301}x"))
        #expect(!GitOperationRecordCheck.isAbsolutePath("~/x"))
        #expect(!GitOperationRecordCheck.isAbsolutePath("/a\u{0}b"))
        #expect(GitOperationRecordCheck.isAbsolutePath("/\u{301}x"))
    }

    /// S2-1: a state file named `l/\u{301}x` (a ref name read from an agent-written `HEAD`) is two components; the link
    /// `l` is not followed. Before: one component, opened through the link.
    @Test func stateFileReadCutsAtTheSlashByte() throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6d-state-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw + "/dir", withIntermediateDirectories: true)
        let scratch = PlumbingGit.canonical(raw)
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        try FileManager.default.createDirectory(atPath: scratch + "/outside", withIntermediateDirectories: true)
        try Data("SECRET\n".utf8).write(to: URL(fileURLWithPath: scratch + "/outside/\u{301}x"))
        try FileManager.default.createSymbolicLink(atPath: scratch + "/dir/l", withDestinationPath: scratch + "/outside")
        let read = GitOperationSafety.readStateFile("l/\u{301}x", below: scratch + "/dir", limit: 100)
        if case .content = read { Issue.record("the link was followed") }
        #expect(GitOperationSafety.readStateFile("a//b", below: scratch + "/dir", limit: 100) == .unreadable(EINVAL))
    }

    /// S1-2's helpers in my files: a lane folder starting with a combining mark is below `.lanes`; a worktree below the
    /// moved root whose first folder starts with one moves with it.
    @Test func containmentIsByBytes() {
        #expect(GitWorktreeManager.isLaneWorktreePath(
            "/nonexistent-6d/base/.lanes/\u{301}x", worktreeBase: "/nonexistent-6d/base"))
        #expect(!GitWorktreeManager.isLaneWorktreePath(
            "/nonexistent-6d/base/.lanesx/y", worktreeBase: "/nonexistent-6d/base"))
        #expect(ProjectRelocator.rewrite(
            path: "/nonexistent-6d/old/\u{301}wt", oldRoot: "/nonexistent-6d/old", newRoot: "/nonexistent-6d/new")
            == "/nonexistent-6d/new/\u{301}wt")
        #expect(ProjectRelocator.rewrite(
            path: "/nonexistent-6d/older/wt", oldRoot: "/nonexistent-6d/old", newRoot: "/nonexistent-6d/new")
            == "/nonexistent-6d/older/wt")
    }

    /// S2-6: a landing of the spec `a` leaves out the submodule entry `a/\u{301}b` (its folder holds a newer commit); the
    /// other file below `a` lands. Before: the `Character` cut did not see `a` holding `a/\u{301}b`, and `add -A -- a`
    /// moved the entry (running git inside the submodule).
    @Test func landingLeavesOutASubmoduleBelowAMarkStartedFolder() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let sub = trunkPath + "/a/\u{301}b"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        try PlumbingGit.plain(["init", "-q", "-b", "main"], in: sub)
        try PlumbingGit.plain(["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q",
                               "--allow-empty", "-m", "one"], in: sub)
        let first = try PlumbingGit.plain(["rev-parse", "HEAD"], in: sub)
        try PlumbingGit.plain(["update-index", "--add", "--cacheinfo", "160000,\(first),a/\u{301}b"], in: trunkPath)
        try PlumbingGit.plain(["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m",
                               "gitlink"], in: trunkPath)
        try PlumbingGit.plain(["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q",
                               "--allow-empty", "-m", "two"], in: sub)
        try repo.write("a/file.txt", "f\n", in: trunkPath)
        // `a` holds the submodule entry and is left out; `a/file.txt` holds none and lands.
        let result = await trunk.land(
            trunkPath: trunkPath, session: .generate(), paths: ["a", "a/file.txt"], message: "a")
        guard case .landed = result else {
            Issue.record("expected a landing, got \(result)")
            return
        }
        let entry = try PlumbingGit.plain(["ls-tree", "HEAD", "--", "a/\u{301}b"], in: trunkPath)
        #expect(entry.contains(first))
        #expect(try PlumbingGit.plain(["ls-tree", "--name-only", "HEAD", "--", "a/file.txt"], in: trunkPath)
            == "a/file.txt")
    }
}

private extension HostGitRefusal {
    /// The repository hash a refusal carries (to compare the rest of the case).
    var hashForTest: String {
        if case .operationInProgress(_, _, let hash) = self { return hash }
        return ""
    }
}
#endif
