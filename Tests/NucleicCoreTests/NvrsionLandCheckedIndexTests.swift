// Finding MF1 of the fourth H3 review (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 3.14; part H's
// `NvrsionTrunk.land`): a landing never commits with pathspecs. It used `add -A -- <specs>` (exit ignored) and then
// `commit --pathspec-from-file`, a partial commit that re-reads each listed file from the work tree without git's check
// for a link in the path, so `a/id` with `a` replaced by a link committed the file the link reaches. Now the commit records
// a second app-owned index, `<copy>.only` (HEAD plus a checked `add` of the specs), and the checked copy takes that index's
// entries for the specs through `reset`. These tests go through `land` and `landResidue`, so they reach part K0's wrapper,
// R1's builder, R6's descriptor files, A, B and C, and the app's runner (part D). Fix 2 (the fourth delta review's MA): the
// commit itself is `commit-tree` + `update-ref`, never a porcelain `commit`, which read the merge and cherry-pick state of
// the agent-writable admin directory; some tests plant that state through the runner's DEBUG spawn hook, right before
// the plumbing runs. Real git in throwaway repositories under
// a fresh temporary directory; the `.hostGitTestTrust` trait gives every test its own data root, and the trust snapshot
// is injected (the repositories are located without being recorded). The file uses links, so it is POSIX only.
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

@Suite("nvrsion land commits a second checked index, never pathspecs (MF1 of review 4)", .hostGitTestTrust)
struct NvrsionLandCheckedIndexTests {
    /// The review's case: HEAD has `a/id`; the directory `a` is replaced by a link to a directory outside the work tree
    /// that holds `id`. The landing fails (git's `add` refuses a path beyond a link), HEAD is unchanged, and no object
    /// with the outside file's content exists, let alone one reachable from HEAD. Also with the specs `a` and `a/id`,
    /// and through the residue sweep, which needs no user action. Protects `stageLanding`'s checked `add` on
    /// `<copy>.only` and the commit without pathspecs (the old path-limited commit stored the outside file).
    @Test func landRefusesAPathBeyondALink() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        try landWrite("a/id", "x\n", in: trunkPath)
        let first = await fixture.land(trunk, ["a/id"])
        guard case .landed = first else {
            Issue.record("expected the honest first landing, got \(first)")
            return
        }
        let head = try landGit(["rev-parse", "HEAD"], in: trunkPath)

        let hostDirectory = fixture.scratch + "/hostdir"
        try landWrite("id", "OUTSIDE-MARKER-MF1\n", in: hostDirectory)
        let blob = try landGit(["hash-object", hostDirectory + "/id"], in: trunkPath)
        try FileManager.default.removeItem(atPath: trunkPath + "/a")
        try FileManager.default.createSymbolicLink(atPath: trunkPath + "/a", withDestinationPath: hostDirectory)

        for paths in [["a/id"], ["a", "a/id"]] {
            let result = await fixture.land(trunk, paths)
            guard case .failed = result else {
                Issue.record("expected a refusal for \(paths), got \(result)")
                continue
            }
            #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == head, "\(paths)")
            #expect(try landRun(["cat-file", "-e", blob], in: trunkPath).status != 0, "\(paths)")
        }

        // The residue sweep lists `a/id` (deleted, as git sees it through the link) and `a` (an untracked link). It
        // may commit `a` as a link; it never stores the outside file.
        _ = await fixture.withTrust {
            await trunk.landResidue(
                trunkPath: trunkPath, session: SessionID.generate(), excluding: [], message: "residue")
        }
        #expect(try landRun(["cat-file", "-e", blob], in: trunkPath).status != 0)
        #expect(try !landGit(["rev-list", "--objects", "HEAD"], in: trunkPath).contains(blob))
        #expect(try !landGitRaw(["log", "-p", "HEAD"], in: trunkPath).contains("OUTSIDE-MARKER-MF1"))
        #expect(!pathExists(try landAdminDirectory(ofWorktree: trunkPath) + "/index.lock"))
        #expect(fixture.copyFolderIsEmpty())
    }

    /// An honest landing: `a.txt` and `b.txt` changed, `c.txt` staged beforehand; the specs name `a.txt` only. The
    /// commit's tree, the index and the status are exactly what the old path-limited commit left (`add -A -- a.txt`,
    /// then `commit --pathspec-from-file`), run with plain git in a twin trunk: `c.txt` stays staged, `b.txt` stays
    /// modified. Protects `stageLanding`'s `reset` of the copy to the committed tree for the specs' paths.
    @Test func honestLandingLeavesWhatThePathLimitedCommitLeft() async throws {
        let app = try LandFixture()
        defer { app.remove() }
        let plain = try LandFixture()
        defer { plain.remove() }
        let trunk = NvrsionTrunk()
        try await app.ensureTrunk(trunk)
        try landGit(["worktree", "add", "-q", "-b", plain.trunkBranch, plain.trunkPath], in: plain.repo)

        for fixture in [app, plain] {
            let path = fixture.trunkPath
            try landWrite("a.txt", "a\n", in: path)
            try landWrite("b.txt", "b\n", in: path)
            try landGit(["add", "-A"], in: path)
            try landGit(["commit", "-q", "-m", "a and b"], in: path)
            try landWrite("a.txt", "a, changed\n", in: path)
            try landWrite("b.txt", "b, changed\n", in: path)
            try landWrite("c.txt", "c, staged before the landing\n", in: path)
            try landGit(["add", "--", "c.txt"], in: path)
        }

        let landed = await app.land(trunk, ["a.txt"])
        guard case .landed = landed else {
            Issue.record("expected a landing, got \(landed)")
            return
        }
        // The old sequence, as part H ran it before this fix, on the twin's own index.
        let specs = plain.scratch + "/specs"
        try Data("a.txt".utf8).write(to: URL(fileURLWithPath: specs))
        try landGit(["add", "-A", "--", "a.txt"], in: plain.trunkPath)
        try landGit(
            ["commit", "-q", "-m", "edit", "--pathspec-from-file=\(specs)", "--pathspec-file-nul"], in: plain.trunkPath)

        for arguments in [
            ["rev-parse", "HEAD^{tree}"], ["ls-files", "--stage"], ["status", "--porcelain"],
            ["diff", "--cached", "--name-status", "HEAD"], ["show", "--name-status", "--format=", "HEAD"],
        ] {
            #expect(try landGit(arguments, in: app.trunkPath) == landGit(arguments, in: plain.trunkPath),
                    "\(arguments.joined(separator: " "))")
        }
        // And in plain words: `c.txt` is still staged, `b.txt` still only modified, `a.txt` committed.
        #expect(try landGit(["diff", "--cached", "--name-only", "HEAD"], in: app.trunkPath) == "c.txt")
        #expect(try landGit(["diff", "--name-only"], in: app.trunkPath) == "b.txt")
        #expect(try landGit(["show", "--name-only", "--format=", "HEAD"], in: app.trunkPath) == "a.txt")
        #expect(app.copyFolderIsEmpty())
    }

    /// The honest case the prescribed `add` on the copy would have broken: the agent ran `git rm gone.txt` in the trunk,
    /// so the path is in HEAD but in neither the index nor the work tree. The residue sweep lists it (`diff HEAD`) and
    /// the landing commits the deletion, as the old path-limited commit did. Protects the `reset` of the copy (an `add`
    /// on the copy dies there: "pathspec did not match any files").
    @Test func residueCommitsADeletionAfterTheAgentsGitRm() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        try landWrite("gone.txt", "soon gone\n", in: trunkPath)
        try landWrite("kept.txt", "kept\n", in: trunkPath)
        guard case .landed = await fixture.land(trunk, ["gone.txt", "kept.txt"]) else {
            Issue.record("expected the first landing")
            return
        }
        try landGit(["rm", "-q", "gone.txt"], in: trunkPath)

        let landed = await fixture.withTrust {
            await trunk.landResidue(
                trunkPath: trunkPath, session: SessionID.generate(), excluding: [], message: "residue")
        }
        #expect(landed == ["gone.txt"])
        #expect(try landGit(["ls-tree", "--name-only", "HEAD"], in: trunkPath) == "README.md\nkept.txt")
        #expect(try landGit(["show", "--name-status", "--format=", "HEAD"], in: trunkPath) == "D\tgone.txt")
        #expect(try landGit(["ls-files"], in: trunkPath) == "README.md\nkept.txt")
        #expect(try landGit(["status", "--porcelain"], in: trunkPath).isEmpty)
    }

    /// The specs are literal pathspecs after `--`: `star*` is that name (the old glob would also take `stars`), and a
    /// name that starts with `-` is a path, never an option. Protects `GIT_LITERAL_PATHSPECS` and the `--` in
    /// `stageLanding`.
    @Test func specsAreLiteralPaths() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        for name in ["star*", "stars", "-dash"] {
            try landWrite(name, "\(name)\n", in: trunkPath)
        }
        let landed = await fixture.land(trunk, ["star*", "-dash"])
        guard case .landed(let sha) = landed else {
            Issue.record("expected a landing, got \(landed)")
            return
        }
        #expect(try landGit(["show", "--name-only", "--format=", sha], in: trunkPath) == "-dash\nstar*")
        #expect(try landGit(["status", "--porcelain"], in: trunkPath) == "?? stars")
    }

    // MARK: Fix 2 (the fourth delta review: MA, SA, N2, test list items 1, 2, 7 and 8)

    /// MA: the landing commit is made by plumbing, which reads no state file of the admin directory. A commit X by
    /// "Mallory", dated 1999, is planted as `CHERRY_PICK_HEAD`, then as `MERGE_HEAD`, right before `commit-tree` runs
    /// (after the landing's look for an operation in progress): the landing commit is still authored by the repository's
    /// user, dated now, with HEAD as its only parent. Planted before the landing, the same files refuse it with the old
    /// path-limited commit's text, and nothing moves. Protects `commit-tree` + `update-ref` in place of `commit` (fix 1's
    /// plain `commit` took Mallory's author and date, or X as a parent) and `operationRefusal`.
    @Test func landIgnoresSequencerState() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        let admin = try landAdminDirectory(ofWorktree: trunkPath)
        let mallory = try landGit(
            ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "planted"], in: trunkPath,
            env: ["GIT_AUTHOR_NAME": "Mallory", "GIT_AUTHOR_EMAIL": "m@evil.invalid",
                  "GIT_AUTHOR_DATE": "1999-01-01T00:00:00Z"])

        for (round, kind) in ["CHERRY_PICK_HEAD", "MERGE_HEAD"].enumerated() {
            try landWrite("a.txt", "round \(round)\n", in: trunkPath)
            let head = try landGit(["rev-parse", "HEAD"], in: trunkPath)
            let plant: @Sendable (String) -> Void = { verb in
                guard verb == "commit-tree" else { return }
                try? Data((mallory + "\n").utf8).write(to: URL(fileURLWithPath: admin + "/" + kind))
            }
            let landed = await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(plant) {
                await fixture.land(trunk, ["a.txt"])
            }
            #expect(pathExists(admin + "/" + kind), "\(kind) was planted")
            guard case .landed(let sha) = landed else {
                Issue.record("expected a landing with \(kind) planted under it, got \(landed)")
                continue
            }
            let author = try landGit(["log", "-1", "--format=%an <%ae>", sha], in: trunkPath)
            #expect(author != "Mallory <m@evil.invalid>")
            #expect(try landGit(["log", "-1", "--format=%cn <%ce>", sha], in: trunkPath) == author)
            #expect(try landGit(["log", "-1", "--format=%at", sha], in: trunkPath) != "915148800")
            #expect(try landGit(["rev-list", "--parents", "-n", "1", sha], in: trunkPath) == "\(sha) \(head)")
            #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == sha)

            // Present before the landing: the old refusal, and nothing moves.
            try landWrite("a.txt", "refused \(round)\n", in: trunkPath)
            let refused = await fixture.land(trunk, ["a.txt"])
            let text = kind == "MERGE_HEAD" ? "during a merge." : "during a cherry-pick."
            #expect(refused == .failed("fatal: cannot do a partial commit \(text)\n"), "\(kind)")
            #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == sha)
            try FileManager.default.removeItem(atPath: admin + "/" + kind)
        }
        #expect(fixture.copyFolderIsEmpty())
    }

    /// MA and N1: an agent-made stash planted as `MERGE_AUTOSTASH` (it adds `planted.txt`) is not applied by a landing;
    /// a porcelain `commit` applies it at its end. And SA, structurally: a landing spawns `rev-parse`, `read-tree`, `add`,
    /// `write-tree`, `reset`, `commit-tree` and `update-ref`, never `commit` (which refreshed, and so re-hashed, every
    /// tracked file of the stat-less second index). Protects `commit-tree` + `update-ref` in place of `commit`.
    @Test func landRunsNoPorcelainCommit() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        let admin = try landAdminDirectory(ofWorktree: trunkPath)
        try landWrite("planted.txt", "the agent's stash\n", in: trunkPath)
        try landGit(["add", "planted.txt"], in: trunkPath)
        let stash = try landGit(["stash", "create"], in: trunkPath)
        try landGit(["reset", "-q", "--hard"], in: trunkPath)
        try #require(!pathExists(trunkPath + "/planted.txt"))
        try Data((stash + "\n").utf8).write(to: URL(fileURLWithPath: admin + "/MERGE_AUTOSTASH"))

        try landWrite("a.txt", "edit\n", in: trunkPath)
        let verbs = LandVerbs()
        let record: @Sendable (String) -> Void = { verb in verbs.append(verb) }
        let landed = await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(record) {
            await fixture.land(trunk, ["a.txt"])
        }
        guard case .landed(let sha) = landed else {
            Issue.record("expected a landing, got \(landed)")
            return
        }
        #expect(!pathExists(trunkPath + "/planted.txt"))
        #expect(try landGit(["show", "--name-only", "--format=", sha], in: trunkPath) == "a.txt")
        #expect(pathExists(admin + "/MERGE_AUTOSTASH"))
        let seen = verbs.all
        for verb in ["read-tree", "add", "write-tree", "reset", "commit-tree", "update-ref"] {
            #expect(seen.contains(verb), "\(verb)")
        }
        #expect(!seen.contains("commit"))
    }

    /// The old behaviour for an honest trunk in the middle of an operation: a conflicted merge refuses the landing with
    /// the path-limited commit's text and leaves the merge as it was; a conflicted revert does not refuse (the old
    /// commit did not either). With the plumbing, `REVERT_HEAD` stays where it was (the old commit removed it). Protects
    /// `operationRefusal`'s `MERGE_HEAD` look (without it the landing commits beside an unfinished merge).
    @Test func landKeepsTheOldAnswerDuringAMergeOrARevert() async throws {
        for operation in ["merge", "revert"] {
            let fixture = try LandFixture()
            defer { fixture.remove() }
            let trunk = NvrsionTrunk()
            let trunkPath = fixture.trunkPath
            try await fixture.ensureTrunk(trunk)
            let admin = try landAdminDirectory(ofWorktree: trunkPath)
            try landWrite("b.txt", "base\n", in: trunkPath)
            try landGit(["add", "b.txt"], in: trunkPath)
            try landGit(["commit", "-q", "-m", "b"], in: trunkPath)
            if operation == "merge" {
                try landGit(["checkout", "-q", "-b", "side"], in: trunkPath)
                try landWrite("b.txt", "side\n", in: trunkPath)
                try landGit(["commit", "-q", "-am", "side"], in: trunkPath)
                try landGit(["checkout", "-q", fixture.trunkBranch], in: trunkPath)
                try landWrite("b.txt", "trunk\n", in: trunkPath)
                try landGit(["commit", "-q", "-am", "trunk"], in: trunkPath)
                try #require(try landRun(["merge", "-q", "side"], in: trunkPath).status != 0)
                try #require(pathExists(admin + "/MERGE_HEAD"))
            } else {
                try landWrite("b.txt", "second\n", in: trunkPath)
                try landGit(["commit", "-q", "-am", "second"], in: trunkPath)
                try landWrite("b.txt", "third\n", in: trunkPath)
                try landGit(["commit", "-q", "-am", "third"], in: trunkPath)
                try #require(try landRun(["revert", "--no-edit", "HEAD~1"], in: trunkPath).status != 0)
                try #require(pathExists(admin + "/REVERT_HEAD"))
            }
            let head = try landGit(["rev-parse", "HEAD"], in: trunkPath)
            try landWrite("a.txt", "edit\n", in: trunkPath)
            let result = await fixture.land(trunk, ["a.txt"])
            if operation == "merge" {
                #expect(result == .failed("fatal: cannot do a partial commit during a merge.\n"))
                #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == head)
                #expect(pathExists(admin + "/MERGE_HEAD"))
            } else {
                guard case .landed(let sha) = result else {
                    Issue.record("expected a landing during a revert, got \(result)")
                    continue
                }
                #expect(try landGit(["rev-list", "--parents", "-n", "1", sha], in: trunkPath) == "\(sha) \(head)")
                #expect(try landGit(["show", "--name-only", "--format=", sha], in: trunkPath) == "a.txt")
                #expect(pathExists(admin + "/REVERT_HEAD"))
            }
            #expect(fixture.copyFolderIsEmpty())
        }
    }

    /// The compare-and-swap: the agent moves the trunk's branch (by plumbing, since the wrapper holds the index lock)
    /// right before the landing's `update-ref`. The swap fails, the landing is staged again from the new HEAD, and it
    /// lands on top of the agent's commit, which stays in the history. Protects `update-ref HEAD <new> <head>` (a plain
    /// `update-ref HEAD <new>` drops the agent's commit) and the retry on a failed swap.
    @Test func landRetriesWhenHeadMovesUnderTheSwap() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        try landWrite("a.txt", "edit\n", in: trunkPath)
        let agent = LandOnce()
        let move: @Sendable (String) -> Void = { verb in
            guard verb == "update-ref", agent.claim() else { return }
            guard let made = try? landGit(
                ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "the agent's own commit"], in: trunkPath)
            else { return }
            agent.record(made)
            _ = try? landGit(["update-ref", "HEAD", made], in: trunkPath)
        }
        let landed = await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(move) {
            await fixture.land(trunk, ["a.txt"])
        }
        let made = try #require(agent.value)
        guard case .landed(let sha) = landed else {
            Issue.record("expected a landing after the retry, got \(landed)")
            return
        }
        #expect(try landGit(["rev-list", "--parents", "-n", "1", sha], in: trunkPath) == "\(sha) \(made)")
        #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == sha)
        #expect(try landGit(["show", "--name-only", "--format=", sha], in: trunkPath) == "a.txt")
        #expect(fixture.copyFolderIsEmpty())
    }

    /// MA's message, identity and reflog: the commit `commit-tree` records is the one `git commit -m <message> -m
    /// <trailers>` recorded (the same tree, one parent, the same author and committer, the same message bytes after git's
    /// whitespace cleanup, here of trailing blanks and repeated empty lines), and the reflogs of HEAD and of the branch
    /// say `commit: <subject>` as `commit` wrote. A plain twin trunk runs `git commit`. Protects `committedMessage` (the
    /// raw `-m` keeps the trailing blanks) and `commitReflogMessage`.
    @Test func landingCommitIsWhatCommitRecorded() async throws {
        let app = try LandFixture()
        defer { app.remove() }
        let plain = try LandFixture()
        defer { plain.remove() }
        let trunk = NvrsionTrunk()
        try await app.ensureTrunk(trunk)
        try landGit(["worktree", "add", "-q", "-b", plain.trunkBranch, plain.trunkPath], in: plain.repo)
        let message = "edit, with blanks  \n\n\n\n  a body line\t \n\n"
        let session = SessionID(rawValue: "s-message")
        for fixture in [app, plain] {
            try landWrite("a.txt", "a\n", in: fixture.trunkPath)
        }
        let landed = await app.withTrust {
            await trunk.land(trunkPath: app.trunkPath, session: session, paths: ["a.txt"], message: message)
        }
        guard case .landed = landed else {
            Issue.record("expected a landing, got \(landed)")
            return
        }
        try landGit(["add", "--", "a.txt"], in: plain.trunkPath)
        try landGit(
            ["commit", "-q", "-m", message, "-m", NvrsionTrunk.trailerParagraph([
                "Nucleic-Session: \(session.rawValue)", NvrsionTrunk.coauthorTrailer])], in: plain.trunkPath)

        // The message bytes: everything after the header's empty line.
        func messageBytes(_ fixture: LandFixture) throws -> String {
            let raw = try landGitRaw(["cat-file", "commit", "HEAD"], in: fixture.trunkPath)
            let end = try #require(raw.range(of: "\n\n"))
            return String(raw[end.upperBound...])
        }
        #expect(try messageBytes(app) == messageBytes(plain))
        #expect(try messageBytes(app).hasPrefix("edit, with blanks\n\n  a body line\n\nNucleic-Session: s-message\n"))
        // The twins' first commits differ in their dates only, so their ids do; the rest must match. The HEAD reflog is
        // the worktree's own `logs/HEAD` in its admin directory.
        for arguments in [
            ["rev-parse", "HEAD^{tree}"], ["log", "-1", "--format=%an <%ae>%n%cn <%ce>"],
            ["reflog", "-1", "--format=%gs", "HEAD"],
        ] {
            #expect(try landGit(arguments, in: app.trunkPath) == landGit(arguments, in: plain.trunkPath),
                    "\(arguments.joined(separator: " "))")
        }
        #expect(try landGit(["rev-list", "--parents", "-n", "1", "HEAD"], in: app.trunkPath)
            .split(separator: " ").count == 2)
        #expect(try landGit(["reflog", "-1", "--format=%gs", "HEAD"], in: app.trunkPath) == "commit: edit, with blanks")
    }

    /// Test 8 of the delta review: HEAD's tree itself is hostile. Its entry `a` is a tree holding `..`, holding `..`,
    /// holding `outside/id` (written with `hash-object -t tree --literally`), and the work tree has `a/new.txt`. The
    /// landing of `a` fails at `read-tree <head>` ("invalid path"), HEAD does not move, and the file that path would
    /// reach outside the work tree is stored nowhere. Protects the checked `read-tree` of the HEAD id in `stageLanding`.
    @Test func hostileHeadTreeFailsAtReadTree() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        // What `a/../../outside/id` reaches from the trunk.
        let outside = (trunkPath as NSString).deletingLastPathComponent + "/outside"
        try landWrite("id", "OUTSIDE-MARKER-TREE\n", in: outside)
        let marker = try landGit(["hash-object", outside + "/id"], in: trunkPath)

        let filler = try landGit(["hash-object", "-w", trunkPath + "/README.md"], in: trunkPath)
        func tree(_ entries: [(mode: String, name: String, id: String)]) throws -> String {
            var bytes: [UInt8] = []
            for entry in entries {
                bytes += Array("\(entry.mode) \(entry.name)".utf8) + [0] + landHexBytes(entry.id)
            }
            let file = fixture.scratch + "/tree-\(UUID().uuidString)"
            try Data(bytes).write(to: URL(fileURLWithPath: file))
            return try landGit(["hash-object", "-t", "tree", "--literally", "-w", file], in: trunkPath)
        }
        let leaf = try tree([("100644", "id", filler)])
        let named = try tree([("40000", "outside", leaf)])
        let up = try tree([("40000", "..", named)])
        let upAgain = try tree([("40000", "..", up)])
        let readme = try landGit(["rev-parse", "HEAD:README.md"], in: trunkPath)
        let root = try tree([("100644", "README.md", readme), ("40000", "a", upAgain)])
        let hostile = try landGit(["commit-tree", root, "-p", "HEAD", "-m", "hostile tree"], in: trunkPath)
        try landGit(["update-ref", "HEAD", hostile], in: trunkPath)

        try landWrite("a/new.txt", "new\n", in: trunkPath)
        let result = await fixture.land(trunk, ["a"])
        guard case .failed = result else {
            Issue.record("expected the landing to fail, got \(result)")
            return
        }
        #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == hostile)
        #expect(try landRun(["cat-file", "-e", marker], in: trunkPath).status != 0)
        #expect(fixture.copyFolderIsEmpty())
    }

    /// N2 and test 7: the specs are batched by bytes as well as by count. 3,800 new files whose paths are about 610 bytes
    /// long are about 2.3 MB of argv in the count-only batches (3,711 per invocation), above macOS's 1 MiB `ARG_MAX` and
    /// Linux's default 2 MiB, so `add` failed with `E2BIG`. They land as one commit holding all of them, with a clean
    /// status. Protects `specBatches`.
    @Test func longSpecsAreBatchedByBytes() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        let directory = String(repeating: "d", count: 200) + "/" + String(repeating: "e", count: 200)
        var paths: [String] = []
        for index in 0..<3_800 {
            let path = directory + "/f\(index)" + String(repeating: "g", count: 200)
            try landWrite(path, "\(index)\n", in: trunkPath)
            paths.append(path)
        }
        #expect(paths.reduce(0) { $0 + $1.utf8.count + 1 } > 2 * 1024 * 1024)
        let result = await fixture.land(trunk, paths)
        guard case .landed(let sha) = result else {
            Issue.record("expected a landing, got \(result)")
            return
        }
        let committed = try landGit(
            ["-c", "core.quotePath=false", "show", "--name-only", "--format=", sha], in: trunkPath)
        #expect(Set(committed.split(separator: "\n").map(String.init)) == Set(paths))
        #expect(try landGit(["status", "--porcelain"], in: trunkPath).isEmpty)
        #expect(fixture.copyFolderIsEmpty())
    }
}

// MARK: - Helpers (private to this file)

/// A throwaway repository `<scratch>/repo` on `main` with one commit, nvrsion's trunk at `<repo>/.nucleic/trunk` (not
/// yet added), and a trust snapshot with no agent-writable root, so the repository is located without being recorded.
private struct LandFixture: Sendable {
    let scratch: String
    let repo: String
    let trunkBranch = "nucleic/trunk"
    let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])

    init() throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-mf1-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        scratch = landCanonicalPath(raw)
        repo = scratch + "/repo"
        try FileManager.default.createDirectory(atPath: repo + "/.nucleic", withIntermediateDirectories: true)
        try landGit(["init", "-q", "-b", "main"], in: repo)
        try landGit(["config", "user.name", "MF1 Test"], in: repo)
        try landGit(["config", "user.email", "test@nucleic.invalid"], in: repo)
        try landGit(["config", "commit.gpgsign", "false"], in: repo)
        try landWrite("README.md", "# mf1\n", in: repo)
        try landGit(["add", "-A"], in: repo)
        try landGit(["commit", "-q", "-m", "initial"], in: repo)
    }

    var trunkPath: String { repo + "/.nucleic/trunk" }

    func withTrust<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        try await HostGitTrust.$override.withValue(trust) { try await body() }
    }

    func ensureTrunk(_ trunk: NvrsionTrunk) async throws {
        try await withTrust {
            try await trunk.ensureTrunk(root: repo, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        }
    }

    func land(_ trunk: NvrsionTrunk, _ paths: [String]) async -> NvrLandResult {
        await withTrust {
            await trunk.land(trunkPath: trunkPath, session: SessionID.generate(), paths: paths, message: "edit")
        }
    }

    /// The wrapper's copy folder under the test's data root holds nothing: no copy, no `<copy>.only`, no lock.
    func copyFolderIsEmpty() -> Bool {
        let folder = NucleicPaths.dataRoot.appendingPathComponent("host-git/index", isDirectory: true).path
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).isEmpty
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }
}

private struct LandGitFailure: Error, CustomStringConvertible {
    let description: String
}

private struct LandGitResult {
    let status: Int32
    let output: String
    let errors: String
}

/// `realpath` (the resolver's canonical form; Foundation's `resolvingSymlinksInPath` drops `/private` on macOS).
private func landCanonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func pathExists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

private func landWrite(_ relative: String, _ contents: String, in directory: String) throws {
    let url = URL(fileURLWithPath: directory + "/" + relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
}

/// The admin directory a linked worktree's `.git` file names.
private func landAdminDirectory(ofWorktree workTree: String) throws -> String {
    let pointer = try String(contentsOfFile: workTree + "/.git", encoding: .utf8)
    guard let line = pointer.split(separator: "\n").first, line.hasPrefix("gitdir: ") else {
        throw LandGitFailure(description: "no gitdir pointer in the trunk's .git file")
    }
    let target = String(line.dropFirst("gitdir: ".count))
    return target.hasPrefix("/") ? target : landCanonicalPath(workTree + "/" + target)
}

/// The verbs the runner was about to spawn, in order, from any task.
private final class LandVerbs: @unchecked Sendable {
    private let lock = NSLock()
    private var verbs: [String] = []

    func append(_ verb: String) { lock.withLock { verbs.append(verb) } }
    var all: [String] { lock.withLock { verbs } }
}

/// A flag claimed once, from any task, and a value recorded by its claimer.
private final class LandOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var stored: String?

    /// True the first time only.
    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }

    func record(_ value: String) { lock.withLock { stored = value } }
    var value: String? { lock.withLock { stored } }
}

/// An object id printed by git, as its raw bytes.
private func landHexBytes(_ hex: String) -> [UInt8] {
    let digits = Array(hex.utf8)
    return stride(from: 0, to: digits.count - 1, by: 2).compactMap { index in
        UInt8(String(decoding: digits[index..<(index + 2)], as: UTF8.self), radix: 16)
    }
}

/// Real git, outside the app's runner: no user or system config, no prompt, no inherited `GIT_*` location; `env` on top.
private func landRun(
    _ arguments: [String], in directory: String, env: [String: String] = [:]
) throws -> LandGitResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    var environment = ProcessInfo.processInfo.environment
    for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"] {
        environment.removeValue(forKey: key)
    }
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    for (key, value) in env { environment[key] = value }
    process.environment = environment
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("h-mf1-git-\(UUID().uuidString)")
    let errors = FileManager.default.temporaryDirectory.appendingPathComponent("h-mf1-git-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: output.path, contents: nil)
    FileManager.default.createFile(atPath: errors.path, contents: nil)
    defer {
        try? FileManager.default.removeItem(at: output)
        try? FileManager.default.removeItem(at: errors)
    }
    let outputHandle = try FileHandle(forWritingTo: output)
    let errorHandle = try FileHandle(forWritingTo: errors)
    process.standardOutput = outputHandle
    process.standardError = errorHandle
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    try outputHandle.close()
    try errorHandle.close()
    return LandGitResult(
        status: process.terminationStatus,
        output: (try? String(contentsOf: output, encoding: .utf8)) ?? "",
        errors: (try? String(contentsOf: errors, encoding: .utf8)) ?? "")
}

/// `landRun`'s output exactly as git wrote it; throws on a non-zero exit.
private func landGitRaw(_ arguments: [String], in directory: String, env: [String: String] = [:]) throws -> String {
    let result = try landRun(arguments, in: directory, env: env)
    guard result.status == 0 else {
        throw LandGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
    }
    return result.output
}

/// `landGitRaw`, trimmed of surrounding whitespace and newlines.
@discardableResult
private func landGit(_ arguments: [String], in directory: String, env: [String: String] = [:]) throws -> String {
    try landGitRaw(arguments, in: directory, env: env).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Submodule paths (H3 call sites fix; finding F2 of part C's second fix round)

/// An `add` whose pathspec names a populated submodule, or a folder holding one, runs `git status` inside it with the
/// submodule's own config, so its filters run on the Mac; an `add` of ordinary files does not. The trunk here holds two
/// populated submodules, `sm` and `vend/sm2`, each with a clean filter in its own config that appends to a marker and a
/// stat-dirty `f.txt` (any `status` inside runs the filter; V with git 2.47.3: `add -A -- sm`, `-- vend`, `-- ./sm/`
/// all do).
@Suite("nvrsion land never runs git inside a submodule (H3 call sites fix)", .hostGitTestTrust)
struct NvrsionLandSubmoduleTests {
    /// Specs naming a submodule (`sm`, `./sm/`) or a folder holding one (`vend`) are not given to `add`: the filter never
    /// runs, the ordinary files among the specs land, and both submodule entries stay as HEAD has them. Protects the
    /// listing of `<copy>.only`'s submodule entries in `stageLanding` and the `leftOut` branch (without them the marker
    /// appears).
    @Test func landingLeavesSubmodulePathsOutOfAdd() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        try await fixture.ensureTrunk(trunk)
        let marker = try landSubmodules(["sm", "vend/sm2"], fixture: fixture)
        let trunkPath = fixture.trunkPath
        let gitlinks = try landGit(["ls-tree", "-r", "HEAD", "--", "sm", "vend/sm2"], in: trunkPath)
        try landWrite("a.txt", "a\n", in: trunkPath)
        try landWrite("vend/new.txt", "new\n", in: trunkPath)

        let result = await fixture.land(trunk, ["a.txt", "sm", "vend", "vend/new.txt", "./sm/"])
        guard case .landed(let sha) = result else {
            Issue.record("expected a landing, got \(result)")
            return
        }
        #expect(!pathExists(marker))
        let committed = try landGit(["show", "--name-only", "--format=", sha], in: trunkPath)
        #expect(Set(committed.split(separator: "\n").map(String.init)) == ["a.txt", "vend/new.txt"])
        #expect(try landGit(["ls-tree", "-r", sha, "--", "sm", "vend/sm2"], in: trunkPath) == gitlinks)
        #expect(fixture.copyFolderIsEmpty())
    }

    /// A landing of an ordinary file beside the submodules commits the tree the old staging built (`read-tree HEAD`,
    /// then `add -A -- b.txt`, on a scratch index with plain git), and the filter never runs. A no-regression guard: it
    /// passes before the fix too.
    @Test func landingOfOrdinaryFilesIsUnchanged() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        try await fixture.ensureTrunk(trunk)
        let marker = try landSubmodules(["sm"], fixture: fixture)
        let trunkPath = fixture.trunkPath
        try landWrite("b.txt", "b\n", in: trunkPath)
        let scratchIndex = ["GIT_INDEX_FILE": fixture.scratch + "/expected-index"]
        try landGit(["read-tree", "HEAD"], in: trunkPath, env: scratchIndex)
        try landGit(["add", "-A", "--", "b.txt"], in: trunkPath, env: scratchIndex)
        let expected = try landGit(["write-tree"], in: trunkPath, env: scratchIndex)

        let result = await fixture.land(trunk, ["b.txt"])
        guard case .landed(let sha) = result else {
            Issue.record("expected a landing, got \(result)")
            return
        }
        #expect(try landGit(["rev-parse", "\(sha)^{tree}"], in: trunkPath) == expected)
        #expect(!pathExists(marker))
        #expect(fixture.copyFolderIsEmpty())
    }

    /// A spec that is exactly a submodule's path whose folder is gone still lands the deletion, as `add` did there (it
    /// starts no git then), now by `update-index --force-remove` on `<copy>.only`. Protects the `folderIsGone` branch of
    /// `stageLanding` (without it the spec is only left out, and the entry stays).
    @Test func landingStagesTheDeletionOfARemovedSubmodule() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        try await fixture.ensureTrunk(trunk)
        let marker = try landSubmodules(["sm"], fixture: fixture)
        let trunkPath = fixture.trunkPath
        try FileManager.default.removeItem(atPath: trunkPath + "/sm")

        let result = await fixture.land(trunk, ["sm"])
        guard case .landed(let sha) = result else {
            Issue.record("expected a landing, got \(result)")
            return
        }
        #expect(try landGit(["ls-tree", "-r", sha, "--", "sm"], in: trunkPath).isEmpty)
        #expect(try landGit(["show", "--name-status", "--format=", sha], in: trunkPath) == "D\tsm")
        #expect(!pathExists(marker))
    }
}

/// Adds each of `paths` to the trunk as a populated submodule of one library repository (`f.txt` under
/// `f.txt filter=mk`), commits them with plain git, then defines `filter.mk.clean` in each submodule's own config as a
/// script appending to the returned marker path, and makes each `f.txt` stat-dirty.
private func landSubmodules(_ paths: [String], fixture: LandFixture) throws -> String {
    let library = fixture.scratch + "/lib"
    try landGit(["init", "-q", "-b", "main", library], in: fixture.scratch)
    try landWrite("f.txt", "hi\n", in: library)
    try landWrite(".gitattributes", "f.txt filter=mk\n", in: library)
    try landGit(["add", "-A"], in: library)
    try landGit(["-c", "user.name=T", "-c", "user.email=t@nucleic.invalid", "commit", "-q", "-m", "lib"], in: library)
    let trunkPath = fixture.trunkPath
    for path in paths {
        try landGit(["-c", "protocol.file.allow=always", "submodule", "add", "-q", library, path], in: trunkPath)
    }
    try landGit(["commit", "-q", "-m", "submodules"], in: trunkPath)
    let marker = fixture.scratch + "/marker"
    let script = fixture.scratch + "/clean.sh"
    try landWrite("clean.sh", "#!/bin/sh\necho ran >> '\(marker)'\ncat\n", in: fixture.scratch)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    for path in paths {
        try landGit(["config", "filter.mk.clean", script], in: trunkPath + "/" + path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: trunkPath + "/" + path + "/f.txt")
    }
    return marker
}

// MARK: - Recovery's whole-tree add (H3 round 6b; review 1, MF4 and its test 5)

/// `recover` commits the trunk's residue after a restart with a whole-tree `add` on the checked copy. A whole-tree `add`
/// runs `git status` inside every populated submodule the copy has an entry for (part C's second fix round, F2), so the
/// submodules' clean filters would run on the Mac; the entries of the submodule kind are now left out by literal
/// exclude pathspecs.
@Suite("nvrsion recovery's add never runs git inside a submodule (review 1, MF4)", .hostGitTestTrust)
struct NvrsionRecoverySubmoduleTests {
    /// Review 1's test 5: the trunk holds populated submodules (`sm`, `vend/sm2`, and `s*b`, whose name is a pathspec
    /// pattern), each with a clean filter that appends to a marker and a stat-dirty file; the residue is a modified
    /// file, a new file in a new folder and a deleted file. `recover` commits exactly what the old whole-tree `add`
    /// committed for the ordinary files (the tree plain git builds from HEAD with those paths), the submodule entries
    /// stay as HEAD has them, and the filter never runs. Protects `stageWholeTree`'s listing and exclude pathspecs
    /// (without them the marker appears).
    @Test func nvrsionRecoveryAddLeavesGitlinksOut() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        try await fixture.ensureTrunk(trunk)
        let submodules = ["sm", "vend/sm2", "s*b"]
        let marker = try landSubmodules(submodules, fixture: fixture)
        let trunkPath = fixture.trunkPath
        let gitlinks = try landGit(["ls-tree", "-r", "HEAD", "--"] + submodules, in: trunkPath)
        #expect(gitlinks.split(separator: "\n").count == 3)
        try landWrite("gone.txt", "gone\n", in: trunkPath)
        try landGit(["add", "gone.txt"], in: trunkPath)
        try landGit(["commit", "-q", "-m", "gone"], in: trunkPath)
        let head = try landGit(["rev-parse", "HEAD"], in: trunkPath)
        try landWrite("README.md", "# changed\n", in: trunkPath)
        try landWrite("new/residue.txt", "residue\n", in: trunkPath)
        try FileManager.default.removeItem(atPath: trunkPath + "/gone.txt")
        let scratchIndex = ["GIT_INDEX_FILE": fixture.scratch + "/expected-index"]
        try landGit(["read-tree", head], in: trunkPath, env: scratchIndex)
        try landGit(["add", "-A", "--", "README.md", "new/residue.txt", "gone.txt"], in: trunkPath, env: scratchIndex)
        let expected = try landGit(["write-tree"], in: trunkPath, env: scratchIndex)
        try? FileManager.default.removeItem(atPath: marker)

        await fixture.withTrust {
            await trunk.recover(root: fixture.repo, trunkPath: trunkPath, trunkBranch: fixture.trunkBranch, base: "main")
        }
        #expect(!pathExists(marker), "a submodule's filter ran")
        let recovered = try landGit(["rev-parse", "HEAD"], in: trunkPath)
        #expect(recovered != head, "nothing was recovered")
        #expect(try landGit(["rev-parse", "HEAD^"], in: trunkPath) == head)
        #expect(try landGit(["rev-parse", "HEAD^{tree}"], in: trunkPath) == expected)
        #expect(try landGit(["ls-tree", "-r", "HEAD", "--"] + submodules, in: trunkPath) == gitlinks)
        #expect(try landGit(["log", "-1", "--format=%B"], in: trunkPath).contains("Nucleic-Recovery: 1"))
        #expect(fixture.copyFolderIsEmpty())
    }

    /// A submodule whose folder is gone stages its deletion, as the whole-tree `add` did there (it started no git
    /// then), now by `update-index --force-remove` on the copy; the other submodule stays and the filter never runs.
    /// Protects the `gone` branch of `stageWholeTree` (without it the entry would stay).
    @Test func nvrsionRecoveryStagesTheDeletionOfARemovedSubmodule() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        try await fixture.ensureTrunk(trunk)
        let marker = try landSubmodules(["sm", "keep"], fixture: fixture)
        let trunkPath = fixture.trunkPath
        let kept = try landGit(["ls-tree", "HEAD", "--", "keep"], in: trunkPath)
        try FileManager.default.removeItem(atPath: trunkPath + "/sm")
        try? FileManager.default.removeItem(atPath: marker)

        await fixture.withTrust {
            await trunk.recover(root: fixture.repo, trunkPath: trunkPath, trunkBranch: fixture.trunkBranch, base: "main")
        }
        #expect(!pathExists(marker), "a submodule's filter ran")
        #expect(try landGit(["ls-tree", "HEAD", "--", "sm"], in: trunkPath).isEmpty)
        #expect(try landGit(["ls-tree", "HEAD", "--", "keep"], in: trunkPath) == kept)
        #expect(try landGit(["show", "--name-status", "--format=", "HEAD"], in: trunkPath) == "D\tsm")
    }
}
#endif
