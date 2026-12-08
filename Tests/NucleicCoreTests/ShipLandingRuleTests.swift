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
}
