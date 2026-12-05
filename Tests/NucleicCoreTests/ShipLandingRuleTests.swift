import Foundation
import Testing

@testable import NucleicCore

/// What an autoship landing keeps out of a chat's branch (`ShipExclusion.landingKeptOut`, used by
/// `GitWorktreeManager.finalizeForShip`, `shippableFiles` and `hasUnpushedWork`): a file whose name the exclusion list
/// rejects still ships when the target has EVER tracked that path or a `.gitignore` that is part of the tree re-includes
/// it with a `!` rule (only a file listed for its NAME: never one in a generated-output folder or over the size limit),
/// and a key or credential name never does. Everything runs on throwaway repositories with made-up contents; no file
/// here holds anything that looks like a real key.
///
/// Every set-up step that must succeed goes through `repo.git.checked` (it throws on a non-zero exit), never `repo.run`
/// (which does not): a test whose set-up silently failed would pass its "still kept out" rows for the wrong reason.
@Suite("landing rule: what a landing keeps out", .localGitTransport, .timeLimit(.minutes(2)))
struct ShipLandingRuleTests {
    func manager() -> GitWorktreeManager {
        GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    // MARK: Helpers

    /// A set-up step that did not give the state a test depends on.
    private struct SetupFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// `main` tracks `paths` once and then loses them (two commits): a trunk whose history holds them, whose tip does not.
    /// Every git step throws on failure, and the result is checked: each path has a commit in `main`'s history and is
    /// absent from its tip. The paths are given to git as `:(literal)` pathspecs (a name may look like pathspec magic).
    private func trunkTracksThenLoses(_ paths: [String], in repo: GitTestRepo) async throws {
        let specs = paths.map { ":(literal)" + $0 }
        for path in paths { try repo.write(path, "v1\n") }
        try await repo.git.checked(["add", "-f", "--"] + specs, in: repo.root)
        try await repo.git.checked(["commit", "-m", "track"], in: repo.root)
        try await repo.git.checked(["rm", "-q", "--force", "--"] + specs, in: repo.root)
        try await repo.git.checked(["commit", "-m", "lose"], in: repo.root)
        let tip = try await tree("main", in: repo.root, repo)
        let added = try await repo.git.checked(
            ["log", "--format=", "--name-only", "-z", "--diff-filter=A", "main", "--"] + specs, in: repo.root)
        let everAdded = Set(added.split(separator: "\0").map(String.init))
        guard tip.isDisjoint(with: paths), everAdded.isSuperset(of: paths) else {
            throw SetupFailure(description: "the tip holds \(tip.intersection(paths)); the history added \(everAdded.sorted())")
        }
    }

    /// Commit `.gitignore` with `rules` on `main` (forced: a file that lists itself is refused by a plain `add`).
    private func trunkIgnores(_ rules: String, in repo: GitTestRepo) async throws {
        try repo.write(".gitignore", rules)
        try await repo.git.checked(["add", "-f", "--", ".gitignore"], in: repo.root)
        try await repo.git.checked(["commit", "-m", "ignore rules"], in: repo.root)
    }

    /// The agent ran `git add -A && git commit` itself.
    private func agentCommits(in worktree: String, _ repo: GitTestRepo) async throws {
        try await repo.git.checked(["add", "-A"], in: worktree)
        try await repo.git.checked(["commit", "-m", "agent work"], in: worktree)
    }

    /// A file of `bytes` bytes made of a hole (no disk is used): the size the exclusion rule reads, not its content.
    private func writeSparse(_ relative: String, bytes: UInt64, in base: String) throws {
        let path = (base as NSString).appendingPathComponent(relative)
        guard FileManager.default.createFile(atPath: path, contents: nil) else {
            throw SetupFailure(description: "cannot create \(path)")
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: bytes)
        try handle.close()
    }

    private func tree(_ ref: String, in cwd: String, _ repo: GitTestRepo) async throws -> Set<String> {
        let out = try await repo.git.checked(["ls-tree", "-r", "--name-only", ref], in: cwd)
        return Set(out.split(separator: "\n").map(String.init))
    }

    // MARK: The credential names

    /// Every spelling of a key or credential name is recognised (case, a suffix, a subfolder, a name that merely looks
    /// like a template), and a template or an ordinary name is not. These are the paths no signal ever relaxes.
    /// The names are compared by the Mac's own letter folding (`HostPathBytes.apfsFoldKey`), so the letter long s
    /// (U+017F, which a default volume takes for `s`) in `id_rsa` or `.env.local` does not hide a key; the names that use
    /// it are built from scalar values, never pasted. A template spelled with it is still a template.
    /// Fails with `isCredentialName`'s `let folded = HostPathBytes.apfsFoldKey(String(last)).bytes` replaced by
    /// `let folded = Array(String(last).utf8)` (no folding at all: the capital rows fail) or by
    /// `let folded = Array(String(last).lowercased().utf8)` (the long-s rows fail).
    @Test func credentialNamesAreRecognisedInEverySpelling() {
        let longS = "\u{17F}"
        for path in [
            ".env", ".ENV", ".env.local", ".Env.Production", "app/.env.staging", ".env.example.local", ".env.",
            ".netrc", ".NETRC", "id_rsa", "ID_RSA", "keys/id_ed25519", "x/id_dsa", "x/Id_Ecdsa",
            "server.pem", "SERVER.PEM", "deep/dir/k.p12", "k.PFX", ".pem",
            "id_r\(longS)a", "keys/ID_R\(longS)A", ".env.\(longS)taging",
        ] {
            #expect(ShipExclusion.isCredentialName(path), "\(path.debugDescription) is a credential name")
        }
        for path in [
            ".env.example", ".env.SAMPLE", "config/.env.template", ".env.dist", ".env.defaults", "run.log", "README.md",
            "id_rsa.pub", "environment.txt", "dir.env/notes.txt", "cert.pem.txt", "a.log",
            ".env.\(longS)ample", "id_r\(longS)a.pub",
        ] {
            #expect(!ShipExclusion.isCredentialName(path), "\(path.debugDescription) is not a credential name")
        }
    }

    // MARK: V1: the target once tracked the path

    /// The trunk lost a fixture named like a log; the chat restores it and COMMITS it with another edit. The landing
    /// keeps nothing out, the branch tip and, after the squash, `main` hold the file, and the gate counts it. (The 11-29
    /// drop: `.log` kept a committed fixture out of the branch.)
    /// Fails with `everTrackedByTarget`'s `if asked.contains(key) { tracked.insert(key) }` replaced by `_ = key` (no name
    /// the walk prints is ever counted).
    @Test func aFileTheTargetOnceTrackedShipsAgain() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        try await trunkTracksThenLoses(["fixtures/a.log"], in: repo)
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "restore")

        try repo.write("fixtures/a.log", "v1\n", in: wt.path)
        try repo.write("b.swift", "let b = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        #expect(Set(try await manager.shippableFiles(of: wt, into: "main")) == ["b.swift", "fixtures/a.log"])
        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.isEmpty)
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "b.swift", "fixtures/a.log"])
        _ = try await manager.integrate(wt, in: project, into: "main", strategy: .squash, message: "land")
        #expect(try await tree("main", in: repo.root, repo) == ["README.md", "b.swift", "fixtures/a.log"])
    }

    /// The restored file is the ONLY change and not yet committed: it still counts as work to ship, as the landing would
    /// ship it (the 11-29 "nothing to ship" trap: the gate and the landing used one rule each).
    /// Fails with `shippableFiles` calling `ShipExclusion.unshippable` again instead of `landingKeptOut`.
    @Test func aRestoredFileAloneStillCountsAsWorkToShip() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkTracksThenLoses(["fixtures/a.log"], in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "alone")

        try repo.write("fixtures/a.log", "v1\n", in: wt.path)

        #expect(try await manager.shippableFiles(of: wt, into: "main") == ["fixtures/a.log"])
        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.isEmpty)
        #expect(try await tree("HEAD", in: wt.path, repo).contains("fixtures/a.log"))
    }

    /// A new file with an excluded name that the target never tracked is still taken out of the branch, though the agent
    /// committed it (today's behaviour), and stays on disk.
    /// Fails with `everTrackedByTarget` returning every path it is given (`return asked` inserted right after the
    /// `let asked = ...` line).
    @Test func aNewFileTheTargetNeverTrackedIsStillKeptOut() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "new-log")

        try repo.write("run.log", "noise\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["run.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "ok.swift"])
        #expect(repo.read("run.log", in: wt.path) == "noise\n")
        // Only the committed source still counts as work; the kept-out log does not.
        #expect(try await manager.shippableFiles(of: wt, into: "main") == ["ok.swift"])
    }

    /// The trunk once tracked a `.env` and deleted it; a new `.env` committed by the chat is a credential name and is
    /// still taken out of the branch (the history never relaxes a credential).
    /// Fails with `relaxableByName`'s `!isCredentialName(path), ` removed from its `guard` (the `.env` is relaxed by the
    /// history); the set-up throws if the history precondition is missing, so this cannot pass vacuously.
    @Test func aCredentialTheTargetOnceTrackedIsStillKeptOut() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkTracksThenLoses([".env"], in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "env")

        try repo.write(".env", "PLACEHOLDER=1\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == [".env"])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "ok.swift"])
        #expect(repo.read(".env", in: wt.path) == "PLACEHOLDER=1\n")
    }

    /// Replaces the retired cap test (the history used to be asked for the first eight candidates only). Twelve excluded
    /// files the trunk NEVER tracked come first in path order, and the one the trunk once tracked comes LAST: it still
    /// lands, the twelve are kept out, and the gate agrees (it counts only the restored file).
    /// Fails with `everTrackedByTarget` asking only the first chunk of a shortened list: `for chunk in historyChunks(paths)`
    /// replaced by `for chunk in [Array(paths.prefix(8))]` (the restored file is the thirteenth).
    @Test func theHistoryIsAskedForEveryCandidate() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkTracksThenLoses(["zz/restored.log"], in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "every")

        let neverTracked = (1...12).map { String(format: "a/f%02d.pyc", $0) }
        for name in neverTracked + ["zz/restored.log"] { try repo.write(name, "v1\n", in: wt.path) }
        try await agentCommits(in: wt.path, repo)

        #expect(try await manager.shippableFiles(of: wt, into: "main") == ["zz/restored.log"])
        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == Set(neverTracked))
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "zz/restored.log"])
    }

    /// More candidates than one `git log` carries (200): 450 files the trunk once tracked come back, all of them land,
    /// whichever chunk they are asked in.
    /// Fails with `everTrackedByTarget` asking one chunk only: `for chunk in historyChunks(paths)` replaced by
    /// `for chunk in historyChunks(paths).prefix(1)`.
    @Test func aLongCandidateListIsAskedInChunks() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let names = (0..<450).map { String(format: "logs/f%03d.log", $0) }
        try await trunkTracksThenLoses(names, in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "chunks")

        for name in names { try repo.write(name, "v1\n", in: wt.path) }
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.isEmpty)
        #expect(try await tree("HEAD", in: wt.path, repo) == Set(["README.md"] + names))
    }

    /// The history is asked about the path itself, never as a pattern or as pathspec magic: the trunk once tracked `gx.log`;
    /// a new file named `g*.log` is NOT that file and is kept out. A name with a leading dash, one with a space and one
    /// that git would read as pathspec magic (`:(bogus)x.log`), which the trunk did track, ship again: asked without the
    /// `:(literal)` prefix the last makes the whole `git log` fail and nothing in the chunk would be relaxed.
    /// Fails with `everTrackedByTarget`'s `":(literal)" + $0` replaced by `$0`.
    @Test func theHistoryQueryTakesThePathLiterally() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkTracksThenLoses(["gx.log", "-dash.log", "sp ace.log", ":(bogus)x.log"], in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "literal")

        for name in ["g*.log", "-dash.log", "sp ace.log", ":(bogus)x.log"] { try repo.write(name, "v1\n", in: wt.path) }
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["g*.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == [":(bogus)x.log", "-dash.log", "README.md", "sp ace.log"])
    }

    /// A DIRECTORY the trunk once tracked under a name does not make a FILE of that name tracked: the pathspec matches the
    /// files below the directory, which print as longer paths. `d.log` (a file now, a directory once) is kept out, while
    /// `e.log`, which the trunk tracked as a file in the same walk, lands.
    /// Fails with the name matching of `everTrackedByTarget` replaced by "any output counts": its `for name in ...` loop
    /// replaced by `if !result.stdout.isEmpty { tracked.formUnion(chunk.map { HostPathBytes.PathKey($0) }) }`.
    @Test func aDirectoryTheTrunkOnceTrackedDoesNotCountForAFile() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkTracksThenLoses(["d.log/inner.txt", "e.log"], in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "directory")

        for name in ["d.log", "e.log"] { try repo.write(name, "v1\n", in: wt.path) }
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["d.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "e.log"])
    }

    /// An agent can write `info/grafts` into the shared git folder, and plain git honours it whatever the environment says
    /// (`GIT_GRAFT_FILE` is not needed): a line that gives the trunk's first commit a parent that holds `x.log` would make
    /// the history say "the trunk tracked `x.log` once", with nothing in the diff to show why a name-listed file landed.
    /// The graft is built with plumbing: a commit with no parent whose tree holds `x.log` (a commit of a side worktree,
    /// re-committed without its parent), and the line `<first commit> <that commit>`. What this test proves, in order:
    /// (i) the premise, with PLAIN git (a bounded `Process` call with an empty global configuration and no system one,
    /// never the app's runner): the walk the landing asks prints nothing before the graft file exists and prints `x.log`
    /// after (the set-up throws otherwise: a test on a git that ignores grafts would prove nothing); (ii) the app's own
    /// runner is NOT fooled: the same walk through `repo.git` prints nothing although the graft file exists, because a
    /// profiled call of the runner gives git its own `info` folder and never reads the repository's `info/grafts`; (iii)
    /// the chat commits `x.log` and the landing keeps it out. `ShipExclusion.graftFileMayExist` is a second line of
    /// defence behind (ii): removing it cannot change this test's outcome through the runner (nothing can fool the walk
    /// there), so this test does not fail with that revert; it pins (ii), and fails if the runner's profile ever starts to
    /// expose the repository's `info/grafts` to the walk (assertion (ii) then fails first). The twin without a graft file,
    /// in which a file the trunk really tracked lands, is `aFileTheTargetOnceTrackedShipsAgain` (and the other history
    /// tests above).
    @Test func aGraftCannotFakeTheTrunksHistory() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try repo.write("trunk.txt", "second\n")
        try await repo.git.checked(["add", "--", "trunk.txt"], in: repo.root)
        try await repo.git.checked(["commit", "-m", "second"], in: repo.root)
        let first = try await repo.git.checked(["rev-list", "--max-parents=0", "main"], in: repo.root)
        let side = (repo.container as NSString).appendingPathComponent("fabricating")
        try await repo.git.checked(["worktree", "add", "-q", "-b", "fabricating", side, "main"], in: repo.root)
        try repo.write("x.log", "made up\n", in: side)
        try await repo.git.checked(["add", "-f", "--", "x.log"], in: side)
        try await repo.git.checked(["commit", "-m", "fabricated"], in: side)
        let fabricatedTree = try await repo.git.checked(["rev-parse", "fabricating^{tree}"], in: side)
        let fabricated = try await repo.git.checked(["commit-tree", "-m", "fabricated root", fabricatedTree], in: repo.root)
        let walk = [
            "log", "--no-renames", "--format=", "--name-only", "-z", "--first-parent", "--diff-merges=first-parent",
            "--end-of-options", "main", "--", ":(literal)x.log",
        ]
        let before = try await repo.git.checked(walk, in: repo.root)
        guard before.isEmpty else { throw SetupFailure(description: "the trunk's history already holds x.log: \(before.debugDescription)") }
        let plainBefore = try Self.plainGitOutput(walk, in: repo.root)
        guard plainBefore.isEmpty else {
            throw SetupFailure(description: "plain git already prints x.log before any graft file: \(plainBefore.debugDescription)")
        }
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "graft")

        try repo.write(".git/info/grafts", "\(first) \(fabricated)\n")
        let plainFooled = try Self.plainGitOutput(walk, in: repo.root)
        guard plainFooled.contains("x.log") else {
            throw SetupFailure(description: "plain git does not honour info/grafts: the walk printed \(plainFooled.debugDescription)")
        }
        let viaRunner = try await repo.git.checked(walk, in: repo.root)
        #expect(viaRunner.isEmpty, "the runner's walk was fooled by info/grafts: \(viaRunner.debugDescription)")

        try repo.write("x.log", "made up\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["x.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "ok.swift", "trunk.txt"])
        #expect(repo.read("x.log", in: wt.path) == "made up\n")
    }

    #if !os(Windows)
    /// `git <args>` in `cwd`, run directly (never through `GitRunner`), with the test process's own environment minus every
    /// `GIT_*` variable, an empty global configuration and no system one. Bounded: killed after 60 seconds. Returns standard
    /// output (a few bytes here); throws on a non-zero exit.
    private static func plainGitOutput(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var environment = ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where key.hasPrefix("GIT_") { environment[key] = nil }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        process.environment = environment
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let command = "git " + args.joined(separator: " ")
        try process.run()
        if exited.wait(timeout: .now() + 60) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 5)
            throw SetupFailure(description: "\(command) did not finish in 60 seconds")
        }
        guard process.terminationStatus == 0 else {
            throw SetupFailure(description: "\(command) exited with \(process.terminationStatus)")
        }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
    #endif

    // MARK: V2: a `.gitignore` re-includes the path

    /// `main`'s `.gitignore` ignores logs and re-includes `hooks.log` under `fixtures`; the chat commits such a file (the
    /// trunk never tracked it): nothing is kept out, the tip and, after the squash, `main` hold it, and the gate counts it.
    /// Fails with `reincludedByNegation`'s `pattern.first == 0x21` test replaced by `false`.
    @Test func aNegatedIgnoreRuleShipsTheFile() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        try await trunkIgnores("*.log\n!fixtures/**/hooks.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "negated")

        try repo.write("fixtures/x/hooks.log", "made up\n", in: wt.path)
        try repo.write("edit.swift", "let e = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        #expect(Set(try await manager.shippableFiles(of: wt, into: "main")) == ["edit.swift", "fixtures/x/hooks.log"])
        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.isEmpty)
        let expected: Set<String> = [".gitignore", "README.md", "edit.swift", "fixtures/x/hooks.log"]
        #expect(try await tree("HEAD", in: wt.path, repo) == expected)
        _ = try await manager.integrate(wt, in: project, into: "main", strategy: .squash, message: "land")
        #expect(try await tree("main", in: repo.root, repo) == expected)
    }

    /// No ignore rule names `debug.log` and the trunk never tracked it: the name alone decides, as before.
    /// Does NOT fail alone with the guard of `reincludedByNegation`'s record loop reduced to `asked.contains(path)`: a lone
    /// record with no rule makes the second query ask git about an empty name (git refuses it, status 128) and nothing is
    /// relaxed either way. `aFileNoRuleNamesDoesNotSpoilTheRuleOfAnother` (below) is the test that fails with that revert.
    @Test func noMatchingRuleKeepsTheFileOut() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "no-rule")

        try repo.write("debug.log", "noise\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["debug.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "ok.swift"])
    }

    /// One landing holds a file a tree `.gitignore` re-includes AND a file no ignore rule names (`debug.log`, neither
    /// ignored nor re-included): the second stays out on its name, the first still lands. A record with no matching rule
    /// is not a candidate; were it one, the second query would ask git about its empty source (a refusal, status 128), and
    /// the whole answer, the re-included file with it, would be dropped. The test first proves the two records through
    /// the same runner.
    /// Fails with the guard of `reincludedByNegation`'s record loop reduced to `asked.contains(path)`.
    @Test func aFileNoRuleNamesDoesNotSpoilTheRuleOfAnother() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        try await trunkIgnores("*.tmp\n!fixtures/**/hooks.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "unmatched-mix")

        let probe = try await repo.run(
            ["check-ignore", "-v", "-n", "--no-index", "--", "fixtures/x/hooks.log", "debug.log"], in: wt.path)
        #expect(probe.stdout.contains("!fixtures/**/hooks.log"), "\(probe.stdout)")
        #expect(probe.stdout.contains("::\tdebug.log"), "\(probe.stdout)")
        try repo.write("fixtures/x/hooks.log", "made up\n", in: wt.path)
        try repo.write("debug.log", "noise\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["debug.log"])
        let expected: Set<String> = [".gitignore", "README.md", "fixtures/x/hooks.log", "ok.swift"]
        #expect(try await tree("HEAD", in: wt.path, repo) == expected)
    }

    /// A `!` rule that lives in `.git/info/exclude` (not a `.gitignore` of the tree) does not count. The test first
    /// proves, through the same runner, that git does report that rule as the one that matches.
    /// Does NOT fail alone with the `Self.isTreeGitignore(source)` test removed from the guard of `reincludedByNegation`'s
    /// record loop: in a linked worktree git names the source by its absolute path in the main repository, so the second
    /// query is refused (status 128: outside the repository) and nothing is relaxed either way.
    /// `aRuleOutsideAGitignoreDoesNotSpoilTheRuleOfAnother` (below) is the test that fails with that revert.
    @Test func aNegationOutsideAGitignoreDoesNotCount() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try repo.write(".git/info/exclude", "*.log\n!keep.log\n")
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "info-exclude")

        let probe = try await repo.run(["check-ignore", "-v", "-n", "--no-index", "--", "keep.log"], in: wt.path)
        #expect(probe.stdout.contains("info/exclude") && probe.stdout.contains("!keep.log"), "\(probe.stdout)")
        try repo.write("keep.log", "noise\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["keep.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "ok.swift"])
    }

    /// A file a tree `.gitignore` re-includes lands even when another file of the same landing is re-included only by a
    /// rule in `.git/info/exclude` (which does not count). Only the second is a candidate whose source is not a tree
    /// `.gitignore`; were it asked about as one, the second query would be refused (git names that source by its absolute
    /// path in the main repository, outside this worktree: status 128) and the first file's re-inclusion would be dropped
    /// with it. The tree rule outranks `info/exclude`, so each file's matching rule is the one the test names; the test
    /// first proves both records through the same runner.
    /// Fails with the `Self.isTreeGitignore(source)` test removed from the guard of `reincludedByNegation`'s record loop.
    @Test func aRuleOutsideAGitignoreDoesNotSpoilTheRuleOfAnother() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        try await trunkIgnores("!fixtures/hooks.log\n", in: repo)
        try repo.write(".git/info/exclude", "*.log\n!keep.log\n")
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "info-exclude-mix")

        let probe = try await repo.run(
            ["check-ignore", "-v", "-n", "--no-index", "--", "keep.log", "fixtures/hooks.log"], in: wt.path)
        #expect(probe.stdout.contains("info/exclude") && probe.stdout.contains("!keep.log"), "\(probe.stdout)")
        #expect(probe.stdout.contains(".gitignore:1:!fixtures/hooks.log\tfixtures/hooks.log"), "\(probe.stdout)")
        try repo.write("keep.log", "noise\n", in: wt.path)
        try repo.write("fixtures/hooks.log", "made up\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["keep.log"])
        let expected: Set<String> = [".gitignore", "README.md", "fixtures/hooks.log", "ok.swift"]
        #expect(try await tree("HEAD", in: wt.path, repo) == expected)
    }

    /// A `.gitignore` that LISTS ITSELF is read by git for its `!*.o` rule but is never staged, so the opt-in would not show
    /// in the landed diff: it does not count. The chat's object file stays out of the branch and the note lists it, the
    /// gate agrees (only the source edit is work), and the files stay on disk.
    /// Fails with the source filter of `reincludedByNegation` dropped: its last line replaced by
    /// `return Set(candidates.map { $0.path })`.
    @Test func aSelfIgnoringGitignoreDoesNotCount() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "self-ignoring")

        try repo.write("sub/.gitignore", "!*.o\n.gitignore\n", in: wt.path)
        try repo.write("sub/x.o", "object\n", in: wt.path)
        try repo.write("edit.swift", "let e = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)
        // The set-up is what the test says it is: git does not stage the rule file, and it does read it.
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "edit.swift", "sub/x.o"])

        #expect(try await manager.shippableFiles(of: wt, into: "main") == ["edit.swift"])
        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["sub/x.o"])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "edit.swift"])
        #expect(repo.read("sub/x.o", in: wt.path) == "object\n")
        #expect(AppStore.keptOutNote(keptOut).contains("sub/x.o"))
    }

    /// The same, hidden another way: `.git/info/exclude` (which the agent can write) lists the nested `.gitignore`, so it
    /// is never staged either. The test first proves that git does read its rule.
    /// Fails with the source filter of `reincludedByNegation` dropped: its last line replaced by
    /// `return Set(candidates.map { $0.path })`.
    @Test func aGitignoreHiddenByInfoExcludeDoesNotCount() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try repo.write(".git/info/exclude", "sub/.gitignore\n")
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "hidden-rules")

        try repo.write("sub/.gitignore", "!*.o\n", in: wt.path)
        try repo.write("sub/x.o", "object\n", in: wt.path)
        try repo.write("edit.swift", "let e = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)
        let probe = try await repo.run(["check-ignore", "-v", "-n", "--no-index", "--", "sub/x.o"], in: wt.path)
        #expect(probe.stdout.contains("sub/.gitignore") && probe.stdout.contains("!*.o"), "\(probe.stdout)")
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "edit.swift", "sub/x.o"])

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["sub/x.o"])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "edit.swift"])
    }

    /// The positive twin: the same rule in a `.gitignore` that nothing ignores. It is untracked, and the landing's
    /// `add -A` stages it, so the opt-in shows in the diff: the object file lands with its rule file, the gate counts it.
    /// Fails with `reincludedByNegation` treating every source as ignored: its `guard let ignoredSources = ... else` replaced
    /// by `let ignoredSources = Set(candidates.map { $0.source })`.
    @Test func aGitignoreThatIsNotIgnoredCountsEvenWhenUntracked() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "visible-rules")

        try repo.write("sub/.gitignore", "!*.o\n", in: wt.path)
        try repo.write("sub/x.o", "object\n", in: wt.path)
        try repo.write("edit.swift", "let e = 1\n", in: wt.path)

        #expect(Set(try await manager.shippableFiles(of: wt, into: "main"))
            == ["edit.swift", "sub/.gitignore", "sub/x.o"])
        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.isEmpty)
        #expect(try await tree("HEAD", in: wt.path, repo)
            == ["README.md", "edit.swift", "sub/.gitignore", "sub/x.o"])
    }

    /// A TRACKED `.gitignore` always counts, even one that lists itself: git never reports a tracked path as ignored when
    /// it is asked without `--no-index`.
    /// Fails with `ignoredPaths` asked WITH `--no-index` (`["check-ignore", "-z", "--stdin"]` replaced by
    /// `["check-ignore", "-z", "--no-index", "--stdin"]`: the tracked rule file is then "ignored" by its own line).
    @Test func aTrackedGitignoreCountsEvenWhenItListsItself() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkIgnores("!*.o\n.gitignore\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "tracked-rules")

        try repo.write("sub/x.o", "object\n", in: wt.path)
        try repo.write("edit.swift", "let e = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.isEmpty)
        #expect(try await tree("HEAD", in: wt.path, repo) == [".gitignore", "README.md", "edit.swift", "sub/x.o"])
    }

    /// Key and credential names are never relaxed by a `!` rule, whatever the spelling: a `.gitignore` that re-includes
    /// `.env`, `.env.local`, a key file and a certificate does not let the chat's committed copies ship.
    /// Fails with `relaxableByName`'s `!isCredentialName(path), ` removed from its `guard` (the credentials are relaxed by
    /// the rule).
    @Test func aNegatedCredentialIsStillKeptOut() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkIgnores("!.env\n!.env.local\n!id_ed25519\n!*.pem\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "negated-secret")

        let secrets = [".env", ".env.local", "id_ed25519", "keys/server.pem", "keys/OTHER.PEM"]
        for name in secrets { try repo.write(name, "PLACEHOLDER=1\n", in: wt.path) }
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == Set(secrets))
        #expect(try await tree("HEAD", in: wt.path, repo) == [".gitignore", "README.md", "ok.swift"])
    }

    // MARK: Only a name rule can be relaxed

    /// A file kept out for lying in a GENERATED-OUTPUT folder is never relaxed, whatever a `!` rule or the trunk's history
    /// says: one the rule names (an ordinary name and a name the list rejects), one in a folder that git itself reads as
    /// build output, and one the trunk once tracked all stay out. The control: a `.log` outside any such folder, named by
    /// a `!` rule, still lands in the same landing.
    /// Fails with `relaxableByName`'s `, !underGeneratedFolder(path, in: root)` removed from its `guard` (the folder files
    /// are relaxed by the rule or the history).
    @Test func aNegatedFileInAGeneratedFolderDoesNotLand() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkTracksThenLoses(["node_modules/pkg/old.log"], in: repo)
        try await trunkIgnores(
            "!node_modules/pkg/index.js\n!node_modules/pkg/debug.log\n!.build/out.o\n!keep/debug.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "generated")

        let inFolders = ["node_modules/pkg/index.js", "node_modules/pkg/debug.log", "node_modules/pkg/old.log", ".build/out.o"]
        for name in inFolders + ["keep/debug.log"] { try repo.write(name, "made up\n", in: wt.path) }
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == Set(inFolders))
        #expect(try await tree("HEAD", in: wt.path, repo) == [".gitignore", "README.md", "keep/debug.log"])
        #expect(repo.read("node_modules/pkg/index.js", in: wt.path) == "made up\n")
    }

    /// A file kept out for its SIZE (over `ShipExclusion.maxFileBytes`, no LFS) is never relaxed either. `big.bin` is
    /// listed only because of its size (its name is an ordinary one); `big.log` is listed by name AND is too large, and a
    /// file GitHub would refuse must not slip through the name rule. Both are named by `!` rules and stay out. The files
    /// are holes one byte over the limit (no disk is used, as `ClaudeSessionHomeScrubTests` makes its oversize files);
    /// the test asserts that they really are over the limit.
    /// Fails with `relaxableByName`'s `if await isOversizedWithoutLFS(path, in: root, git: git) { continue }` line removed
    /// (`big.log` is relaxed). Removing `excludedByName(String(name))` from its `guard` does NOT fail it: a path whose last
    /// component no name rule rejects was listed for a generated-output folder above it or for its size, and the guard's
    /// other two conditions (`underGeneratedFolder`, `isOversizedWithoutLFS`) already keep it out, so that condition cannot
    /// be told apart by any test (an equivalent change; `big.bin` stays out through the size line).
    @Test func aNegatedFileOverTheSizeLimitDoesNotLand() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkIgnores("!big.bin\n!big.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "oversize")

        let size = ShipExclusion.maxFileBytes + 1
        for name in ["big.bin", "big.log"] { try writeSparse(name, bytes: size, in: wt.path) }
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        for name in ["big.bin", "big.log"] {
            let attributes = try FileManager.default.attributesOfItem(
                atPath: (wt.path as NSString).appendingPathComponent(name))
            #expect((attributes[.size] as? NSNumber)?.uint64Value == size)
        }
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == ["big.bin", "big.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == [".gitignore", "README.md", "ok.swift"])
    }

    /// The push gate agrees with the landing: an untracked file a `.gitignore` re-includes is work to push, so a chat
    /// whose only change is that file is not read as "nothing to push".
    /// Fails with `hasUnpushedWork` calling `ShipExclusion.unshippable` again instead of `landingKeptOut`.
    @Test func anUntrackedReincludedFileIsWorkToPush() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkIgnores("*.log\n!fixtures/**/hooks.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "push-gate")

        try repo.write("fixtures/x/hooks.log", "made up\n", in: wt.path)

        #expect(try await manager.hasUnpushedWork(wt, pin: nil))
    }

    /// The control of the push gate: an untracked file named like a log that no rule covers and no history holds is
    /// still not work to push.
    /// Fails with `landingKeptOut` returning `[]` for everything (its first line `return []`).
    @Test func anUntrackedLogNothingCoversIsNotWorkToPush() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "push-gate-log")

        try repo.write("debug.log", "noise\n", in: wt.path)

        #expect(try await manager.hasUnpushedWork(wt, pin: nil) == false)
    }

    /// Names git would quote (a tab, a line feed) are read whole from the NUL-separated records of `check-ignore`: both
    /// are re-included by a pattern and ship.
    /// Fails with `reincludedByNegation` splitting the first query's output at the byte 0x0A instead of NUL: its line
    /// `let fields = HostPathBytes.splitAtNUL(Array(result.stdout.utf8))` replaced by
    /// `let fields = Array(result.stdout.utf8).split(separator: 0x0A, omittingEmptySubsequences: false).map(Array.init)`.
    @Test func oddNamesAreParsedWhole() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkIgnores("*.log\n!tab*here/debug.log\n!new*line.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "odd-names")

        try repo.write("tab\there/debug.log", "log\n", in: wt.path)
        try repo.write("new\nline.log", "log\n", in: wt.path)
        try repo.write("keep.txt", "k\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.isEmpty)
        for path in ["tab\there/debug.log", "new\nline.log"] {
            let present = try await repo.run(["cat-file", "-e", "HEAD:\(path)"], in: wt.path)
            #expect(present.ok, "\(path.debugDescription) is in the branch tip")
        }
    }

    /// `git check-ignore --stdin` reads each name as a PATHSPEC and has no literal mode, so a name that begins with `:` is
    /// misread: `:(bogus)x.log` makes the whole call exit 128 (every other file of the batch would lose its re-inclusion),
    /// and `:/keep2.log` is read as the top-level `keep2.log` (a rule written for that file, `!/keep2.log`, anchored at
    /// the root so it cannot mean the file `:/keep2.log` in a folder named `:`, would relax it). One batch holds
    /// `keep.log` (re-included by `!keep.log`), `:(bogus)x.log` and `:/keep2.log`: `keep.log` lands, the two colon-named
    /// files are kept out (the trunk never tracked them, so no history covers them). The test first proves the premise
    /// through the app's runner (the same two misreadings, as arguments: git reads an argument as a pathspec too). The
    /// `.gitignore` has no ignoring rule, so the agent's `add -A` commits all three files.
    /// Fails with `reincludedByNegation`'s line `let paths = paths.filter { $0.utf8.first != UInt8(ascii: ":") }` removed
    /// (the batch's `check-ignore` then exits 128 because of `:(bogus)x.log`, nothing is relaxed, and `keep.log` is kept
    /// out too; the borrowed rule alone is shown by `aColonNamedFileDoesNotBorrowTheRuleOfAnother`).
    @Test func aColonNamedFileNeitherSpoilsNorBorrowsARule() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkIgnores("!keep.log\n!/keep2.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "colon-batch")

        let bogus = try await repo.run(["check-ignore", "-v", "-n", "--no-index", "--", ":(bogus)x.log"], in: wt.path)
        #expect(bogus.status == 128, "\(bogus.status) \(bogus.stderr)")
        let borrowed = try await repo.run(["check-ignore", "-v", "-n", "--no-index", "--", ":/keep2.log"], in: wt.path)
        #expect(borrowed.stdout.contains("!/keep2.log"), "\(borrowed.stdout)")
        for name in ["keep.log", ":(bogus)x.log", ":/keep2.log"] { try repo.write(name, "made up\n", in: wt.path) }
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)
        #expect(try await tree("HEAD", in: wt.path, repo)
            == [".gitignore", ":(bogus)x.log", ":/keep2.log", "README.md", "keep.log", "ok.swift"])

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == [":(bogus)x.log", ":/keep2.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == [".gitignore", "README.md", "keep.log", "ok.swift"])
        #expect(repo.read(":/keep2.log", in: wt.path) == "made up\n")
    }

    /// The borrowed rule on its own: no name in the batch makes git refuse the call, so the only way a colon-named file
    /// could land is by being read as another path. `:/keep2.log` (a file in a folder named `:`) would be read as the top
    /// level `keep2.log` and `:keep3.log` (a single colon) as `keep3.log`; the rules `!/keep2.log` and `!keep3.log` name
    /// those, not these. Both stay out, `keep.log` lands.
    /// Fails with `reincludedByNegation`'s line `let paths = paths.filter { $0.utf8.first != UInt8(ascii: ":") }` removed
    /// (both colon-named files are relaxed by the rules written for the other files).
    @Test func aColonNamedFileDoesNotBorrowTheRuleOfAnother() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkIgnores("!keep.log\n!/keep2.log\n!keep3.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "colon-borrow")

        for name in ["keep.log", ":/keep2.log", ":keep3.log"] { try repo.write(name, "made up\n", in: wt.path) }
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == [":/keep2.log", ":keep3.log"])
        #expect(try await tree("HEAD", in: wt.path, repo) == [".gitignore", "README.md", "keep.log", "ok.swift"])
    }

    // MARK: Both signals

    /// One file relaxed by the history only, one by the `!` rule only, one by both, one by neither: only the last is kept
    /// out.
    /// Fails with `everTrackedByTarget` returning `[]` (`return []` right after its `guard`: the history-only file is kept
    /// out), or with `reincludedByNegation` returning `[]` (`return []` right after its `guard !paths.isEmpty`: the
    /// rule-only file is kept out).
    @Test func eitherSignalShipsTheFile() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkTracksThenLoses(["fixtures/h/old.log", "fixtures/b/hooks.log"], in: repo)
        try await trunkIgnores("!fixtures/**/hooks.log\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "either")

        let files = ["fixtures/h/old.log", "fixtures/n/hooks.log", "fixtures/b/hooks.log", "neither.log"]
        for name in files { try repo.write(name, "made up\n", in: wt.path) }
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut == ["neither.log"])
        let expected: Set<String> = [
            ".gitignore", "README.md", "fixtures/h/old.log", "fixtures/n/hooks.log", "fixtures/b/hooks.log",
        ]
        #expect(try await tree("HEAD", in: wt.path, repo) == expected)
    }

    // MARK: Credential names in any letter case

    /// A committed `.ENV`, `ID_ED25519` and `keys/server.PEM` (made-up contents) are taken out of the landing commit and
    /// reported, though `excludedByName` is case-sensitive and lists only the last of them: `landingKeptOut` adds every
    /// credential name itself. The gate and the push gate agree: the files are no work to ship or to push.
    /// Fails with `landingKeptOut`'s `|| isCredentialName($0)` removed from the `candidates` filter.
    @Test func aCommittedCredentialInCapitalsIsKeptOut() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "caps-secret")

        let secrets = [".ENV", "ID_ED25519", "keys/server.PEM"]
        for name in secrets { try repo.write(name, "PLACEHOLDER=1\n", in: wt.path) }
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        #expect(try await manager.shippableFiles(of: wt, into: "main") == ["ok.swift"])
        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == Set(secrets))
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "ok.swift"])
        #expect(repo.read(".ENV", in: wt.path) == "PLACEHOLDER=1\n")
    }

    /// A key whose name is spelled with the letter long s (U+017F, built from its scalar value), which a default volume
    /// takes for `id_rsa`, is a credential: committed by the chat, it is taken out of the branch and reported.
    /// Fails with `isCredentialName`'s `let folded = HostPathBytes.apfsFoldKey(String(last)).bytes` replaced by
    /// `let folded = Array(String(last).lowercased().utf8)` (the old `lowercased()` comparison: the key ships).
    @Test func aKeyNamedWithTheLongSIsKeptOut() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "long-s")

        let key = "keys/id_r\u{17F}a"
        try repo.write(key, "PLACEHOLDER=1\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.map { Array($0.utf8) } == [Array(key.utf8)])
        #expect(try await tree("HEAD", in: wt.path, repo) == ["README.md", "ok.swift"])
    }

    /// An untracked `.ENV` alone is no work to push (the push gate asks `landingKeptOut` too).
    /// Fails with `landingKeptOut`'s `|| isCredentialName($0)` removed from the `candidates` filter.
    @Test func anUntrackedCredentialInCapitalsIsNotWorkToPush() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "caps-push")

        try repo.write(".ENV", "PLACEHOLDER=1\n", in: wt.path)

        #expect(try await manager.hasUnpushedWork(wt, pin: nil) == false)
    }

    /// A template in capitals (`.ENV.EXAMPLE`) is not a credential and still lands.
    /// Fails with `isCredentialName`'s `.env.` branch returning `true`: its line
    /// `return !envTemplateSuffixKeys.contains(...)` replaced by `return true` (the template exception dropped).
    @Test func aTemplateInCapitalsStillLands() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "caps-template")

        try repo.write(".ENV.EXAMPLE", "NAME=\n", in: wt.path)
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(keptOut.isEmpty)
        #expect(try await tree("HEAD", in: wt.path, repo) == [".ENV.EXAMPLE", "README.md", "ok.swift"])
    }

    /// A credential in capitals that a `!` rule re-includes and the trunk once tracked is still kept out: `.ENV` (not on the
    /// exclusion list) and `keys/SERVER.PEM` (on it, by its lowercased extension).
    /// Fails with `relaxableByName`'s `!isCredentialName(path), ` removed from its `guard` (the certificate is relaxed), or
    /// with `|| isCredentialName($0)` removed from the `candidates` filter (`.ENV` ships).
    @Test func aCredentialInCapitalsIsNotRelaxedByARuleOrTheHistory() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        try await trunkTracksThenLoses([".ENV", "keys/SERVER.PEM"], in: repo)
        try await trunkIgnores("!.ENV\n!keys/SERVER.PEM\n", in: repo)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "caps-relax")

        for name in [".ENV", "keys/SERVER.PEM"] { try repo.write(name, "PLACEHOLDER=1\n", in: wt.path) }
        try repo.write("ok.swift", "let ok = 1\n", in: wt.path)
        try await agentCommits(in: wt.path, repo)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == [".ENV", "keys/SERVER.PEM"])
        #expect(try await tree("HEAD", in: wt.path, repo) == [".gitignore", "README.md", "ok.swift"])
    }

    // MARK: What the user is told

    private static let opening = "Autoship: kept"
    private static let uncommittedSentence = "They stay in this chat's checkout, uncommitted."
    private static let optInSentence =
        " If this chat had committed one of them, it is taken out of the branch too. "
        + "A file kept out only for its name lands once a .gitignore re-include rule (a line starting with \"!\") names it; a rule cannot reach inside an ignored folder."
    private static let credentialSentence = " Key and credential files never land."

    /// No credential name in the list: the note says a committed file is taken out of the branch and names the one remedy
    /// there is, a `.gitignore` re-include rule; it does not mention a manual Integrate.
    /// Fails with `AppStore.keptOutNote` reverted to its old text (without the added sentence).
    @Test func theKeptOutNoteOffersTheGitignoreRuleForOrdinaryFiles() {
        let note = AppStore.keptOutNote(["a.log"])
        #expect(note == "\(Self.opening) 1 file out of the branch (build output or local-only files): a.log. "
            + Self.uncommittedSentence + Self.optInSentence, "\(note)")
        #expect(note.contains("taken out of the branch"))
        #expect(note.contains(".gitignore"))
        #expect(!note.contains("Integrate"))
    }

    /// Only credential names: no opt-in is offered (it would be a promise that is never kept), the note says they never land.
    /// Fails with the credential branch of `AppStore.keptOutNote` removed (`credentials` taken as empty).
    @Test func theKeptOutNoteSaysCredentialsNeverLand() {
        let note = AppStore.keptOutNote([".ENV", "keys/id_rsa"])
        #expect(note == "\(Self.opening) 2 files out of the branch (build output or local-only files): .ENV, keys/id_rsa. "
            + Self.uncommittedSentence + Self.credentialSentence, "\(note)")
        #expect(!note.contains(".gitignore"))
        #expect(!note.contains("Integrate"))
    }

    /// A mix: the opt-in sentence first, then the sentence that credentials never land.
    /// Fails with the credential branch of `AppStore.keptOutNote` removed (`credentials` taken as empty).
    @Test func theKeptOutNoteForAMixOffersTheRuleAndSaysCredentialsNeverLand() {
        let note = AppStore.keptOutNote(["a.log", ".env"])
        #expect(note == "\(Self.opening) 2 files out of the branch (build output or local-only files): a.log, .env. "
            + Self.uncommittedSentence + Self.optInSentence + Self.credentialSentence, "\(note)")
        #expect(!note.contains("Integrate"))
    }
}
